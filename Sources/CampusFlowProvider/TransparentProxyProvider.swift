import CampusNetwork
import Foundation
import Network
import NetworkExtension
import OSLog

@objc(CampusTransparentProxyProvider)
final class TransparentProxyProvider: NETransparentProxyProvider {
    private let queue = DispatchQueue(label: "io.github.campuslink.flow.state")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let logger = Logger(subsystem: CampusConstants.providerBundleID, category: "Forwarding")
    private var configuration: ProviderConfiguration?
    private var pathMonitor: nw_path_monitor_t?
    private var observedInterfaces: [String: nw_interface_t] = [:]
    private var availableInterfaces: [String: nw_interface_t] = [:]
    private var heartbeat: DispatchSourceTimer?
    private var startupDeadline: DispatchWorkItem?
    private var startCompletion: ((Error?) -> Void)?
    private var generation = UUID()
    private var isRunning = false
    private var isInstallingSettings = false
    private var isStopping = false
    private var sessions: [UUID: TCPRelay] = [:]
    private var nextExit = 0
    private var acceptedFlows: UInt64 = 0
    private var rejectedFlows: UInt64 = 0
    private var lastError: String?
    private let maximumFlows = 256

    override init() {
        super.init()
        queue.setSpecific(key: queueKey, value: true)
    }

    override func startProxy(options: [String: Any]? = nil, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            guard self.configuration == nil, !self.isRunning else {
                completionHandler(NetworkError("系统分流已经启动。"))
                return
            }
            do {
                self.configuration = try ProviderConfiguration(protocolConfiguration: self.protocolConfiguration)
            } catch {
                completionHandler(error)
                return
            }
            self.isStopping = false
            self.generation = UUID()
            let generation = self.generation
            self.startCompletion = completionHandler
            self.lastError = nil
            self.acceptedFlows = 0
            self.rejectedFlows = 0
            self.nextExit = 0
            let monitor = nw_path_monitor_create()
            self.pathMonitor = monitor
            nw_path_monitor_set_queue(monitor, self.queue)
            nw_path_monitor_set_update_handler(monitor) { [weak self] path in
                guard let self, self.generation == generation, !self.isStopping else { return }
                var interfaces: [String: nw_interface_t] = [:]
                nw_path_enumerate_interfaces(path) { interface in
                    interfaces[String(cString: nw_interface_get_name(interface))] = interface
                    return true
                }
                self.observedInterfaces = interfaces
                self.refreshAvailableInterfaces()
                self.installSettingsIfReady()
            }
            nw_path_monitor_start(monitor)
            self.startHeartbeat()
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, self.generation == generation, self.startCompletion != nil else { return }
                self.fail(NetworkError("系统未发现可绑定的 feth 出口。请检查虚拟接口和 IPv4 地址；未回退到默认网卡。"))
            }
            self.startupDeadline = deadline
            self.queue.asyncAfter(deadline: .now() + 8, execute: deadline)
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.shutdown(error: nil)
            self.setTunnelNetworkSettings(nil) { _ in completionHandler() }
        }
    }

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        // UDP, DNS, IPv6, loopback, link-local, multicast and explicitly bound
        // sockets retain normal system behaviour in this phase.
        guard let destination = FlowPolicy.destination(for: flow), let tcp = flow as? NEAppProxyTCPFlow else {
            return false
        }
        return onQueue {
            guard isRunning, !isStopping else { return false }
            guard let configuration, configuration.processesAreAlive else {
                fail(NetworkError("界面或网络工作进程已退出，系统分流已停止。"))
                return false
            }
            refreshAvailableInterfaces()
            guard sessions.count < maximumFlows else {
                reject(tcp, message: "系统分流已达到 256 个并发连接上限。")
                return true
            }
            let exits = configuration.exits.filter { availableInterfaces[$0.interfaceName] != nil }
            guard !exits.isEmpty else {
                reject(tcp, message: "没有可绑定的出口，已拒绝该连接；未使用默认网卡。")
                return true
            }
            let selected = exits[nextExit % exits.count]
            nextExit = (nextExit + 1) % exits.count
            guard let interface = availableInterfaces[selected.interfaceName] else {
                reject(tcp, message: "选中的出口已失效。")
                return true
            }
            let relay = TCPRelay(flow: tcp, destination: destination, exit: selected,
                                 interface: interface, queue: queue) { [weak self] id, error in
                guard let self else { return }
                self.sessions.removeValue(forKey: id)
                if let error {
                    self.lastError = error.localizedDescription
                    self.logger.error("TCP 转发结束：\(error.localizedDescription, privacy: .public)")
                }
            }
            sessions[relay.id] = relay
            acceptedFlows &+= 1
            relay.start()
            return true
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        queue.async {
            guard messageData == Data("status".utf8) else {
                completionHandler?(nil)
                return
            }
            let exits = self.configuration?.exits.map(\.interfaceName) ?? []
            let status = ProviderStatus(
                activeFlows: self.sessions.count,
                availableExits: exits.filter { self.availableInterfaces[$0] != nil },
                missingExits: exits.filter { self.availableInterfaces[$0] == nil },
                acceptedFlows: self.acceptedFlows,
                rejectedFlows: self.rejectedFlows,
                lastError: self.lastError
            )
            completionHandler?(try? JSONEncoder().encode(status))
        }
    }

    private func installSettingsIfReady() {
        guard let configuration, configuration.processesAreAlive, !availableInterfaces.isEmpty,
              !isInstallingSettings, !isRunning, !isStopping, startCompletion != nil else { return }
        isInstallingSettings = true
        let generation = generation
        // This is a required display value, not a server connection. All
        // relay sockets connect directly to their original destinations.
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = [NENetworkRule(remoteNetwork: nil, remotePrefix: 0,
                                                       localNetwork: nil, localPrefix: 0,
                                                       protocol: .TCP, direction: .outbound)]
        settings.excludedNetworkRules = []
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.generation == generation, !self.isStopping else { return }
                self.isInstallingSettings = false
                if let error { self.fail(error); return }
                guard self.configuration?.processesAreAlive == true else {
                    self.fail(NetworkError("启动期间界面或工作进程已退出。"))
                    return
                }
                self.refreshAvailableInterfaces()
                guard !self.availableInterfaces.isEmpty else {
                    self.fail(NetworkError("启动期间全部虚拟出口已失效。"))
                    return
                }
                self.isRunning = true
                self.startupDeadline?.cancel()
                self.startupDeadline = nil
                let completion = self.startCompletion
                self.startCompletion = nil
                self.logger.notice("TCP 系统分流已启动；UDP 与 DNS 保留系统路径。")
                completion?(nil)
            }
        }
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        heartbeat = timer
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopping, let configuration = self.configuration else { return }
            guard configuration.processesAreAlive else {
                self.fail(NetworkError("界面或网络工作进程已退出，已释放系统分流。"))
                return
            }
            self.refreshAvailableInterfaces()
            self.installSettingsIfReady()
            let now = DispatchTime.now().uptimeNanoseconds
            for relay in Array(self.sessions.values) {
                if self.availableInterfaces[relay.exit.interfaceName] == nil {
                    relay.close(error: NetworkError("连接所用的出口或源地址已失效。"))
                } else {
                    relay.checkTimeout(now: now)
                }
            }
            if self.isRunning && self.availableInterfaces.isEmpty {
                self.fail(NetworkError("全部虚拟出口已失效，已释放系统分流。"))
            }
        }
        timer.resume()
    }

    private func refreshAvailableInterfaces() {
        guard let configuration else { availableInterfaces = [:]; return }
        var available: [String: nw_interface_t] = [:]
        for exit in configuration.exits {
            guard let interface = observedInterfaces[exit.interfaceName],
                  let snapshot = InterfaceReader.read(name: exit.interfaceName),
                  snapshot.isUp, snapshot.address == exit.address,
                  if_nametoindex(exit.interfaceName) == nw_interface_get_index(interface) else { continue }
            available[exit.interfaceName] = interface
        }
        availableInterfaces = available
    }

    private func reject(_ flow: NEAppProxyTCPFlow, message: String) {
        rejectedFlows &+= 1
        lastError = message
        let error = NetworkError(message)
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
    }

    private func fail(_ error: Error) {
        guard !isStopping else { return }
        lastError = error.localizedDescription
        logger.error("系统分流停止：\(error.localizedDescription, privacy: .public)")
        shutdown(error: error)
        cancelProxyWithError(error)
    }

    private func shutdown(error: Error?) {
        isStopping = true
        isRunning = false
        isInstallingSettings = false
        generation = UUID()
        startupDeadline?.cancel()
        startupDeadline = nil
        heartbeat?.setEventHandler {}
        heartbeat?.cancel()
        heartbeat = nil
        if let pathMonitor {
            nw_path_monitor_set_update_handler(pathMonitor) { _ in }
            nw_path_monitor_cancel(pathMonitor)
        }
        pathMonitor = nil
        for relay in Array(sessions.values) { relay.close(error: error) }
        sessions.removeAll()
        observedInterfaces.removeAll()
        availableInterfaces.removeAll()
        configuration = nil
        let completion = startCompletion
        startCompletion = nil
        completion?(error ?? NetworkError("系统分流已取消。"))
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return body() }
        return queue.sync(execute: body)
    }
}
