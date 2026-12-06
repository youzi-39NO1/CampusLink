import CampusNetwork
import CryptoKit
import Darwin
import Foundation
import Security

/// Owns one direct-only core, either for system aggregation or LAN proxying.
/// All executable/configuration paths come from this class, never from IPC.
/// Call stop before removing an exit; a failed withdrawal deliberately keeps
/// hasResources true so the worker preserves the network needed for recovery.
final class TUNLifecycle {
    private struct RouteRow {
        let destination: String
        let flags: String
        let interface: String
        var scoped: Bool { flags.contains("I") }
    }

    private let run: (String, [String], Bool) throws -> String
    private let log: (String) -> Void
    private let shouldStop: () -> Bool
    private let progress: () -> Void
    private let makeDirectory: () throws -> PrivateRuntimeDirectory
    private(set) var snapshot = TunSnapshot()
    private(set) var lanProxySnapshot = LANProxySnapshot()
    private var lanProxySettings: LANProxySettings?
    private var lanProxyBinding: LANProxyBinding?
    private var activeExitIndices: [String: UInt32] = [:]
    private var directory: PrivateRuntimeDirectory?
    private var core: CoreProcess?
    private var lockFD: Int32 = -1
    private var interfaceIndex: UInt32?
    private var physicalIndex: UInt32?
    private var physicalName: String?
    private var address: String?
    private var activeExits: [FlowExit] = []
    private var aggregationMode: AggregationMode = .standard
    private var lastRouteInspection: TimeInterval = 0
    private var lastHealthCheck: TimeInterval = 0
    private var lastProgress: TimeInterval = 0
    private var health = TunHealthState()
    // Journal intent before invoking route; an interrupted add can succeed.
    private var routes: [String] = []
    private var originalRoutes = ""
    private var originalDefault = ""
    private var controllerPath = ""
    private var secret = ""
    private let splitRoutes = ["0.0.0.0/1", "128.0.0.0/1"]

    private var routeOwnership: TUNRouteOwnership {
        TUNRouteOwnership(run: run, interfaceIndex: { if_nametoindex($0) })
    }

    var hasResources: Bool { hasNetworkResources || directory != nil }

    /// A failed file removal must not claim the forwarding core is still live.
    /// Keep hasResources conservative so recovery files are not overwritten.
    var hasNetworkResources: Bool {
        !routes.isEmpty || core != nil || hasPendingTUNInterface
    }

    private var hasPendingTUNInterface: Bool {
        guard let name = snapshot.interfaceName else { return false }
        let currentIndex = if_nametoindex(name)
        guard currentIndex != 0 else { return false }
        // Startup may fail before readiness records the index. Once recorded,
        // a different index belongs to another interface, even at the same name.
        return interfaceIndex.map { $0 == currentIndex } ?? true
    }

    var cleanupBlockingMessage: String {
        if hasNetworkResources {
            return "系统接管路由、TUN 接口或代理核心尚未确认停止；保留虚拟出口和恢复记录，未继续删除其依赖接口。"
        }
        return "本次接管路由、TUN 接口和代理核心均已确认停止，但私有恢复文件尚未清理；保留虚拟出口和恢复记录，未报告全部清理完成。"
    }

    init(run: @escaping (String, [String], Bool) throws -> String,
         log: @escaping (String) -> Void, shouldStop: @escaping () -> Bool,
         progress: @escaping () -> Void = {},
         makeDirectory: @escaping () throws -> PrivateRuntimeDirectory = {
             try PrivateRuntimeDirectory.create(parent: URL(fileURLWithPath: "/private/var/run", isDirectory: true),
                                                prefix: "campuslink-tun.")
         }) {
        self.run = run; self.log = log; self.shouldStop = shouldStop; self.progress = progress
        self.makeDirectory = makeDirectory
    }

    deinit { releaseLock() }

    /// Read-only network checks, plus a root-owned lock against two workers
    /// entering startup together. No core, interface, route or DNS is changed.
    func preflight(physicalInterface: String, lanProxy: LANProxySettings? = nil) throws {
        guard !hasResources else { throw NetworkError("上一轮系统接管尚未清理。") }
        lanProxySettings = lanProxy
        lanProxyBinding = nil
        snapshot = TunSnapshot()
        lanProxySnapshot = LANProxySnapshot()
        do {
            try checkStop()
            try acquireLock()
            guard geteuid() == 0 else { throw NetworkError("系统接管需要管理员授权。") }
            guard physicalInterface.range(of: "^en[0-9]+$", options: .regularExpression) != nil,
                  let observation = InterfaceReader.read(names: [physicalInterface], includeStatistics: false)[physicalInterface], observation.isUp,
                  if_nametoindex(physicalInterface) != 0 else {
                throw NetworkError("系统接管需要一张已经启用的有线物理网卡。")
            }
            _ = try bundledCore()
            if let lanProxy {
                try lanProxy.validate()
                lanProxyBinding = try lanProxy.validateBinding()
                try checkProxyPort(address: lanProxy.listenAddress, port: lanProxy.port)
                originalRoutes = ""; originalDefault = ""
            } else {
                let table = try run("/usr/sbin/netstat", ["-rn", "-f", "inet"], false)
                try rejectCompetingRoutes(table)
                let defaultRoute = try run("/sbin/route", ["-n", "get", "default"], false)
                guard let originalInterface = field("interface", in: defaultRoute), !originalInterface.hasPrefix("utun") else {
                    throw NetworkError("当前 IPv4 默认路由由 VPN/TUN 接管，请先关闭它再启动聚合。")
                }
                originalRoutes = table; originalDefault = defaultRoute
            }
            _ = try systemDNSServers()
            try checkProxyPort()
            physicalName = physicalInterface
            physicalIndex = if_nametoindex(physicalInterface)
        } catch {
            releaseLock()
            if lanProxy != nil {
                lanProxySnapshot.phase = .failed
                lanProxySnapshot.detail = error.localizedDescription
            } else {
                snapshot.phase = .failed
                snapshot.detail = error.localizedDescription
            }
            throw error
        }
    }

    func start(exits: [FlowExit], physicalInterface: String, netmask: String, gateway: String,
               aggregationMode: AggregationMode = .standard, lanProxy: LANProxySettings? = nil) throws {
        if let lanProxy {
            try startLANProxy(exits: exits, physicalInterface: physicalInterface,
                              aggregationMode: aggregationMode, settings: lanProxy)
            return
        }
        guard lanProxySettings == nil, !hasResources, lockFD >= 0, physicalName == physicalInterface,
              physicalIndex == if_nametoindex(physicalInterface) else {
            throw NetworkError("系统接管预检查已失效，请重新启动。")
        }
        snapshot = TunSnapshot(phase: .starting, exitCount: 0,
                               detail: "正在准备逐出口 HTTPS 探测；系统路由尚未接管。")
        health = TunHealthState()
        self.aggregationMode = aggregationMode
        lastRouteInspection = 0; lastHealthCheck = 0
        do {
            try checkStop()
            try FlowExit.validate(exits)
            log("聚合模式：\(aggregationMode.title)，TUN 协议栈：\(aggregationMode.tunStack)，本轮候选出口：\(exits.count)。")
            let gatewayIP = try NetworkValidation.unicast(gateway)
            let mask = try NetworkValidation.ipv4(netmask)
            let bypassNetwork = NetworkValidation.text(gatewayIP & mask)
            let prefix = mask.nonzeroBitCount
            guard prefix > 0, prefix <= 32, mask == UInt32.max << (32 - prefix) else {
                throw NetworkError("出口掩码不连续，无法确定本地绕行网段。")
            }
            let table = try run("/usr/sbin/netstat", ["-rn", "-f", "inet"], false)
            try rejectCompetingRoutes(table)
            let tunName = try vacantTUNName()
            let tunAddress = try vacantTUNAddress(table: table, exits: exits)
            try prepareDirectory()
            guard let directory else { throw NetworkError("无法创建核心私有目录。") }
            address = tunAddress
            secret = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            controllerPath = try directory.fileURL("control.sock").path
            let binary = try bundledCore()
            let executable = try directory.fileURL("mihomo")
            try binary.write(to: executable, options: .withoutOverwriting)
            try setMode(executable, 0o700)
            // Verify the immutable, root-owned execution copy as well.
            try verifySignature(executable, nested: false)
            let dnsServers = try systemDNSServers()
            let configuration = try TunConfiguration.build(
                exits: exits, physicalInterface: physicalInterface, tunInterface: tunName,
                tunAddress: tunAddress, bypassCIDRs: ["\(bypassNetwork)/\(prefix)"],
                dnsServers: dnsServers, controllerPath: controllerPath, secret: secret, tunEnabled: false,
                aggregationMode: aggregationMode)
            let configurationPath = try directory.fileURL("config.json")
            try configuration.write(to: directory.fileURL("config.json"), options: .withoutOverwriting)
            try setMode(configurationPath, 0o600)
            try journal()
            try checkStop()
            // This checks syntax only. The dry run uses the same private files
            // as the real process and cannot accept a user-selected config.
            core = try launchCore(executable: executable, configurationPath: configurationPath, dryRun: true)
            try journal()
            try waitForDryRun()
            core = nil
            try journal()
            try checkStop()
            guard if_nametoindex(tunName) == 0 else {
                throw NetworkError("预留的 TUN 名称已被其他程序占用，未接管该接口。")
            }
            core = try launchCore(executable: executable, configurationPath: configurationPath)
            try journal()
            // Probe with no utun and no /1 routes. A failed check cannot opt
            // the computer into an unverified outbound pool. With TUN disabled
            // this confirms configuration and exits, not the selected TCP stack.
            try waitForReadiness(tunName: tunName, tunAddress: tunAddress, tunEnabled: false)
            let passingExits = try probeExits(exits, starting: true)
            guard !passingExits.isEmpty else {
                throw NetworkError("所有出口均未通过 \(TunHealthProbe.url) 的 HTTPS 探测；未接管系统路由。请检查出口地址、网关、上游授权及经虚拟出口访问 DNS 的能力；单个探测目标不可达也会导致本次检查失败。")
            }
            guard let probeCore = core else { throw NetworkError("出口探测核心已退出。") }
            if let warning = probeCore.stop(progress: progress) { throw NetworkError(warning) }
            core = nil
            try checkStop()
            guard if_nametoindex(tunName) == 0 else {
                throw NetworkError("预留的 TUN 名称已被其他程序占用，未接管该接口。")
            }
            // The old process has exited; its private Unix socket is ours.
            if unlink(try directory.fileURL("control.sock").path) != 0, errno != ENOENT {
                throw NetworkError("无法清理探测核心的私有控制套接字。")
            }
            let finalConfiguration = try TunConfiguration.build(
                exits: passingExits, physicalInterface: physicalInterface, tunInterface: tunName,
                tunAddress: tunAddress, bypassCIDRs: ["\(bypassNetwork)/\(prefix)"],
                dnsServers: dnsServers, controllerPath: controllerPath, secret: secret,
                aggregationMode: aggregationMode)
            try finalConfiguration.write(to: directory.fileURL("config.json"), options: .atomic)
            try setMode(configurationPath, 0o600)
            activeExits = passingExits
            snapshot.exitCount = passingExits.count
            snapshot.interfaceName = tunName
            snapshot.detail = "\(passingExits.count) / \(exits.count) 个出口通过 HTTPS 探测，正在准备 TUN；系统路由尚未接管。"
            try journal()
            core = try launchCore(executable: executable, configurationPath: configurationPath)
            try journal()
            try waitForReadiness(tunName: tunName, tunAddress: tunAddress)
            guard let index = interfaceIndex, index != 0 else { throw NetworkError("无法确认 TUN 接口归属。") }
            try checkStop()
            // Recheck immediately before the first mutation; existing /1
            // routes are never replaced, even if an add could overwrite one.
            try rejectCompetingRoutes(try run("/usr/sbin/netstat", ["-rn", "-f", "inet"], false))
            for cidr in splitRoutes {
                try checkStop()
                guard if_nametoindex(tunName) == index, core?.poll() == nil else {
                    throw NetworkError("TUN 在接管路由前退出或被替换。")
                }
                routes.append(cidr)
                try journal()
                _ = try run("/sbin/route", ["-n", "add", "-net", cidr, "-interface", tunName], false)
                try verifyOwnedRoute(cidr, tunName: tunName)
            }
            try checkStop()
            snapshot.phase = .running
            snapshot.isActive = true
            snapshot.proxyPort = TunConfiguration.proxyPort
            snapshot.detail = "IPv4 TCP/UDP 已接管，\(passingExits.count) / \(exits.count) 个出口通过 HTTPS 探测并按新连接轮询；IPv6 保持原系统路径。每 30 秒复查，连续两轮全部未通过则撤销接管。"
            lastHealthCheck = ProcessInfo.processInfo.systemUptime
            lastRouteInspection = lastHealthCheck
            try journal()
            log("系统 IPv4 接管已启用：\(tunName)，\(passingExits.count) / \(exits.count) 个出口通过 \(TunHealthProbe.url) 探测；系统 DNS 设置未修改，核心 DNS 绑定通过探测的虚拟出口。")
        } catch {
            let reason = error.localizedDescription
            _ = stop()
            snapshot.phase = .failed
            snapshot.isActive = hasNetworkResources
            snapshot.detail = "系统接管启动失败：\(reason)" + (hasResources ? "；\(cleanupBlockingMessage)" : "；本次接管资源已撤销。")
            throw error
        }
    }

    private func startLANProxy(exits: [FlowExit], physicalInterface: String,
                               aggregationMode: AggregationMode, settings: LANProxySettings) throws {
        guard !hasResources, lockFD >= 0, lanProxySettings == settings,
              physicalName == physicalInterface, physicalIndex == if_nametoindex(physicalInterface),
              let binding = lanProxyBinding else {
            throw NetworkError("局域网代理预检查已失效，请重新启动。")
        }
        lanProxySnapshot = LANProxySnapshot(phase: .starting, listenAddress: settings.listenAddress,
                                            port: settings.port, detail: "正在准备逐出口 HTTPS 探测；局域网端口尚未开放。")
        health = TunHealthState()
        self.aggregationMode = aggregationMode
        lastRouteInspection = 0; lastHealthCheck = 0
        do {
            try checkStop()
            try FlowExit.validate(exits)
            activeExits = exits
            for exit in exits {
                let index = if_nametoindex(exit.interfaceName)
                guard index != 0 else { throw NetworkError("候选虚拟出口已移除，未启动局域网代理。") }
                activeExitIndices[exit.interfaceName] = index
            }
            try inspectLANNetwork()
            try checkProxyPort(address: settings.listenAddress, port: settings.port)
            try prepareDirectory()
            guard let directory else { throw NetworkError("无法创建局域网代理私有目录。") }
            secret = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            controllerPath = try directory.fileURL("control.sock").path
            let executable = try directory.fileURL("mihomo")
            try bundledCore().write(to: executable, options: .withoutOverwriting)
            try setMode(executable, 0o700)
            try verifySignature(executable, nested: false)
            let dnsServers = try systemDNSServers()
            let configurationPath = try directory.fileURL("config.json")
            let probeConfiguration = try TunConfiguration.buildLANProxy(
                exits: exits, physicalInterface: physicalInterface, dnsServers: dnsServers,
                controllerPath: controllerPath, secret: secret, settings: settings,
                bindingCIDR: binding.cidr, exposeLAN: false, aggregationMode: aggregationMode)
            try probeConfiguration.write(to: directory.fileURL("config.json"), options: .withoutOverwriting)
            try setMode(configurationPath, 0o600)
            try journal()
            core = try launchCore(executable: executable, configurationPath: configurationPath, dryRun: true)
            try journal()
            try waitForDryRun()
            core = nil
            try journal()
            try checkStop()
            core = try launchCore(executable: executable, configurationPath: configurationPath)
            try journal()
            try waitForLANReadiness(exposed: false)
            let passingExits = try probeExits(exits, starting: true)
            guard !passingExits.isEmpty else {
                throw NetworkError("所有出口均未通过 \(TunHealthProbe.url) 的 HTTPS 探测；局域网代理未开放。请检查出口地址、网关及上游网络；探测目标不可达也可能导致失败。")
            }
            guard let probeCore = core else { throw NetworkError("出口探测核心已退出。") }
            if let warning = probeCore.stop(progress: progress) { throw NetworkError(warning) }
            core = nil
            try journal()
            try checkStop()
            try inspectLANNetwork()
            try checkProxyPort(address: settings.listenAddress, port: settings.port)
            if unlink(try directory.fileURL("control.sock").path) != 0, errno != ENOENT {
                throw NetworkError("无法清理局域网探测核心的私有控制套接字。")
            }
            let finalConfiguration = try TunConfiguration.buildLANProxy(
                exits: passingExits, physicalInterface: physicalInterface, dnsServers: dnsServers,
                controllerPath: controllerPath, secret: secret, settings: settings,
                bindingCIDR: binding.cidr, exposeLAN: true, aggregationMode: aggregationMode)
            try finalConfiguration.write(to: directory.fileURL("config.json"), options: .atomic)
            try setMode(configurationPath, 0o600)
            activeExits = passingExits
            activeExitIndices = activeExitIndices.filter { name, _ in passingExits.contains { $0.interfaceName == name } }
            lanProxySnapshot.exitCount = passingExits.count
            lanProxySnapshot.detail = "\(passingExits.count) / \(exits.count) 个出口通过 HTTPS 探测，正在开放局域网端口。"
            try journal()
            core = try launchCore(executable: executable, configurationPath: configurationPath)
            try journal()
            try waitForLANReadiness(exposed: true)
            try inspectLANNetwork()
            try checkStop()
            lanProxySnapshot.phase = .running
            lanProxySnapshot.isActive = true
            lanProxySnapshot.detail = "HTTP / SOCKS5 TCP 共用 \(settings.listenAddress):\(settings.port)，仅允许 \(binding.cidr) 接入；\(passingExits.count) / \(exits.count) 个出口按新连接轮询。"
            lastHealthCheck = ProcessInfo.processInfo.systemUptime
            lastRouteInspection = lastHealthCheck
            try journal()
            log("局域网分流代理已启动：\(settings.listenAddress):\(settings.port)，来源网段 \(binding.cidr)，\(passingExits.count) / \(exits.count) 个出口入池；未接管本机系统流量。")
        } catch {
            let reason = error.localizedDescription
            _ = stop()
            lanProxySnapshot.phase = .failed
            lanProxySnapshot.isActive = hasNetworkResources
            lanProxySnapshot.detail = "局域网代理启动失败：\(reason)" + (hasResources ? "；\(cleanupBlockingMessage)" : "；本次核心已停止。")
            throw error
        }
    }

    private func launchCore(executable: URL, configurationPath: URL, dryRun: Bool = false) throws -> CoreProcess {
        guard let directory else { throw NetworkError("核心私有目录尚未建立。") }
        _ = try directory.validatedURL()
        guard executable == (try directory.fileURL("mihomo")),
              configurationPath == (try directory.fileURL("config.json")) else {
            throw NetworkError("核心执行文件或配置不属于本轮私有目录。")
        }
        let arguments = (dryRun ? ["-t"] : []) + ["-d", directory.path, "-f", configurationPath.path]
        var redactions = [secret]
        if let settings = lanProxySettings {
            let credentials = "\(settings.username):\(settings.password)"
            redactions += [settings.password, settings.username, credentials,
                           Data(credentials.utf8).base64EncodedString()]
            // Parse errors can quote JSON strings rather than their literal
            // contents. Hide both encodings before forwarding core output.
            for value in [settings.username, settings.password, credentials] where !value.isEmpty {
                if let encoded = try? JSONEncoder().encode(value),
                   let quoted = String(data: encoded, encoding: .utf8), quoted.count >= 2 {
                    redactions.append(String(quoted.dropFirst().dropLast()))
                }
            }
        }
        return try CoreProcess(executable: executable.path, arguments: arguments,
                               redactions: redactions, log: log)
    }

    private func pollLANProxy(exits: [ExitSnapshot]) throws {
        guard lanProxySnapshot.phase == .running else { return }
        do {
            try checkStop()
            guard let core, core.poll() == nil else { throw NetworkError("局域网直连核心意外退出。") }
            try inspectLANNetwork()
            let ready = exits.compactMap { exit -> FlowExit? in
                guard exit.status == .ready, exit.isUp == true, let address = exit.address else { return nil }
                return FlowExit(interfaceName: exit.interfaceName, address: address)
            }
            guard activeExits.allSatisfy({ ready.contains($0) }) else {
                throw NetworkError("局域网代理的入池出口状态或地址已变化，正在停止本轮代理。")
            }
            if ProcessInfo.processInfo.systemUptime - lastHealthCheck >= TunHealthProbe.interval {
                let passing = try probeExits(activeExits, starting: false)
                lastHealthCheck = ProcessInfo.processInfo.systemUptime
                if health.record(passingExitCount: passing.count) {
                    throw NetworkError("全部入池出口连续两轮未通过 \(TunHealthProbe.url) 的 HTTPS 探测，正在停止局域网代理；该结果不等同于所有网站均不可达。")
                }
                if passing.isEmpty {
                    lanProxySnapshot.detail = "全部入池出口本轮 HTTPS 探测未通过（1 / 2）；下一轮仍全部未通过将停止局域网代理。"
                    log(lanProxySnapshot.detail)
                } else {
                    lanProxySnapshot.detail = "局域网 HTTP / SOCKS5 TCP 代理运行中，\(activeExits.count) 个出口入池；本轮 \(passing.count) 个出口通过 HTTPS 目标探测。"
                }
                progress()
            }
        } catch {
            let reason = error.localizedDescription
            _ = stop()
            lanProxySnapshot.phase = .failed
            lanProxySnapshot.isActive = hasNetworkResources
            lanProxySnapshot.detail = "局域网代理已中止：\(reason)" + (hasResources ? " \(cleanupBlockingMessage)" : " 本次代理核心已停止。")
            throw error
        }
    }

    private func inspectLANNetwork() throws {
        guard let settings = lanProxySettings, let binding = lanProxyBinding,
              let physicalName, physicalIndex == if_nametoindex(physicalName) else {
            throw NetworkError("局域网代理的物理接口身份已变化。")
        }
        let currentBinding = try settings.validateBinding()
        guard currentBinding.index == binding.index, currentBinding.address == binding.address,
              currentBinding.netmask == binding.netmask, currentBinding.cidr == binding.cidr else {
            throw NetworkError("局域网监听接口、IPv4 或子网已变化，请停止后重新选择监听地址。")
        }
        let observations = InterfaceReader.read(
            names: Set(activeExits.map(\.interfaceName)).union([physicalName]), includeStatistics: false)
        guard observations[physicalName]?.isUp == true,
              activeExits.allSatisfy({ exit in
                  guard let expectedIndex = activeExitIndices[exit.interfaceName], expectedIndex != 0,
                        if_nametoindex(exit.interfaceName) == expectedIndex,
                        let observation = observations[exit.interfaceName] else { return false }
                  return observation.isUp && observation.address == exit.address
              }) else {
            throw NetworkError("局域网代理的物理网卡或入池出口已移除、停用、替换或地址发生变化。")
        }
    }

    private func waitForLANReadiness(exposed: Bool) throws {
        guard let settings = lanProxySettings, let binding = lanProxyBinding else {
            throw NetworkError("局域网监听配置尚未建立。")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while ProcessInfo.processInfo.systemUptime < deadline {
            try checkStop()
            reportProgress()
            try inspectLANNetwork()
            guard let core, core.poll() == nil else { throw NetworkError("局域网核心在就绪前退出。") }
            if let config = try? controllerConfiguration(timeout: 0.5),
               LANProxyReadiness.configurationMatches(config, settings: settings,
                                                       bindingCIDR: binding.cidr, exposed: exposed) {
                if !exposed { return }
                // /configs does not enumerate custom listeners in the pinned
                // core. Confirm the listening socket belongs to our live child.
                if let output = try? run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(core.pid),
                    "-iTCP@\(settings.listenAddress):\(settings.port)", "-sTCP:LISTEN", "-Fpn"], true),
                   LANProxyReadiness.ownsListener(output: output, pid: core.pid,
                                                  address: settings.listenAddress, port: settings.port),
                   core.poll() == nil {
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NetworkError("未确认局域网代理配置和监听端口就绪。")
    }

    func poll(exits: [ExitSnapshot]) throws {
        if lanProxySettings != nil {
            try pollLANProxy(exits: exits)
            return
        }
        guard snapshot.phase == .running else { return }
        do {
            try checkStop()
            guard let core, core.poll() == nil else { throw NetworkError("直连核心意外退出。") }
            let observations = InterfaceReader.read(
                names: Set([snapshot.interfaceName, physicalName].compactMap { $0 }), includeStatistics: false)
            guard let name = snapshot.interfaceName, let index = interfaceIndex,
                  if_nametoindex(name) == index,
                  let observation = observations[name], observation.isUp,
                  observation.address == address,
                  let physicalName, physicalIndex == if_nametoindex(physicalName),
                  observations[physicalName]?.isUp == true else {
                throw NetworkError("TUN 或物理网卡状态、地址或接口身份已变化。")
            }
            let ready = exits.compactMap { exit -> FlowExit? in
                guard exit.status == .ready, exit.isUp == true, let ip = exit.address else { return nil }
                return FlowExit(interfaceName: exit.interfaceName, address: ip)
            }
            guard activeExits.allSatisfy({ ready.contains($0) }) else {
                throw NetworkError("已入池的出口状态或地址已变化；先撤销接管并停止本轮，避免静默切换或形成回环。")
            }
            let now = ProcessInfo.processInfo.systemUptime
            try inspectRunningRoutesIfDue()
            if now - lastHealthCheck >= TunHealthProbe.interval {
                let passing = try probeExits(activeExits, starting: false)
                lastHealthCheck = ProcessInfo.processInfo.systemUptime
                if health.record(passingExitCount: passing.count) {
                    throw NetworkError("全部入池出口连续两轮未通过 \(TunHealthProbe.url) 的 HTTPS 探测，正在撤销系统接管；该结果不等同于所有网站均不可达。")
                }
                if passing.isEmpty {
                    snapshot.detail = "全部入池出口本轮 HTTPS 探测未通过（1 / 2）；下一轮仍全部未通过将撤销接管。探测目标不可达也可能导致失败。"
                    log(snapshot.detail)
                } else {
                    snapshot.detail = "IPv4 TCP/UDP 已接管，\(activeExits.count) 个出口入池；本轮 \(passing.count) 个出口通过 HTTPS 目标探测，IPv6 保持原系统路径。"
                }
                progress()
            }
        } catch {
            let reason = error.localizedDescription
            _ = stop()
            snapshot.phase = .failed
            snapshot.isActive = hasNetworkResources
            snapshot.detail = "系统接管已中止：\(reason)" + (hasResources ? " \(cleanupBlockingMessage)" : " 已撤销本次接管路由。")
            throw error
        }
    }

    /// Withdrawal order matters: remove our routes while the core and exits
    /// still work, then terminate the core. Never signal a PID from a user file.
    func stop() -> [String] {
        var warnings: [String] = []
        let isLANProxy = lanProxySettings != nil
        if isLANProxy {
            lanProxySnapshot.phase = .stopping
            lanProxySnapshot.isActive = hasNetworkResources
        } else {
            snapshot.phase = .stopping
            snapshot.isActive = hasNetworkResources
        }
        for cidr in routes.reversed() {
            do {
                try routeOwnership.withdraw(cidr, tunName: snapshot.interfaceName, index: interfaceIndex)
                routes.removeAll { $0 == cidr }
                do { try journal() }
                catch { warnings.append("接管路由已撤销，但恢复记录更新失败：\(error.localizedDescription)") }
            } catch { warnings.append(error.localizedDescription) }
        }
        // With an unconfirmed route, keep the healthy core alive. Removing
        // its utun here would turn a recoverable withdrawal into a black hole.
        if routes.isEmpty {
            if let core {
                if let warning = core.stop(progress: progress) { warnings.append(warning) }
                else { self.core = nil }
            }
            if core == nil, let directory {
                if hasPendingTUNInterface {
                    warnings.append("核心已停止，但本轮 utun 仍存在；保留恢复目录和出口，未报告清理完成。")
                } else {
                    // Do not let a later VPN reusing this name turn a file-only
                    // retry into a claim that our old interface is still live.
                    snapshot.interfaceName = nil; interfaceIndex = nil
                    do { try directory.remove(); self.directory = nil }
                    catch { warnings.append("核心已停止，但私有恢复目录清理失败：\(error.localizedDescription)") }
                }
            }
        }
        if hasResources {
            let record = directory.map { "\($0.path)/recovery.json" } ?? "未建立"
            let detail = "\(cleanupBlockingMessage) 恢复记录：\(record)。"
            if isLANProxy {
                lanProxySnapshot.phase = .failed; lanProxySnapshot.isActive = hasNetworkResources
                lanProxySnapshot.detail = detail
            } else {
                snapshot.phase = .failed; snapshot.isActive = hasNetworkResources
                if !hasNetworkResources { snapshot.proxyPort = nil }
                snapshot.detail = detail
            }
            do { try journal() } catch { warnings.append("恢复记录更新失败：\(error.localizedDescription)") }
        } else {
            if isLANProxy {
                lanProxySnapshot.phase = .stopped; lanProxySnapshot.isActive = false
                lanProxySnapshot.detail = "本次局域网代理核心和监听端口已停止；未接管本机系统流量。"
            } else {
                snapshot.phase = .stopped; snapshot.isActive = false
                snapshot.proxyPort = nil
                snapshot.detail = "本次系统接管路由和核心已停止；原默认路由、DNS 和其他软件的配置未改写。"
            }
            snapshot.interfaceName = nil; interfaceIndex = nil
            address = nil; activeExits = []
            activeExitIndices = [:]
            health = TunHealthState()
            lastHealthCheck = 0; lastRouteInspection = 0
            secret = ""; controllerPath = ""
            releaseLock()
        }
        warnings.forEach(log)
        return warnings
    }

    private func checkStop() throws {
        if shouldStop() { throw NetworkError(lanProxySettings == nil ? "已取消系统接管。" : "已取消局域网代理。") }
    }

    private func acquireLock() throws {
        guard geteuid() == 0 else { throw NetworkError("系统接管需要管理员授权。") }
        if lockFD >= 0 { return }
        let descriptor = open("/private/var/run/campuslink-tun.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NetworkError("无法打开系统接管锁。") }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_uid == 0,
              information.st_mode & S_IFMT == S_IFREG, information.st_nlink == 1,
              information.st_mode & 0o077 == 0,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw NetworkError("另一个 CampusLink 正在使用系统接管，或接管锁的归属不安全。")
        }
        lockFD = descriptor
    }

    private func releaseLock() {
        if lockFD >= 0 { _ = flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    func prepareDirectory() throws {
        guard directory == nil else { throw NetworkError("上一轮核心私有目录尚未清理。") }
        directory = try makeDirectory()
        _ = try directory?.validatedURL()
    }

    private func setMode(_ path: URL, _ mode: Int) throws {
        guard let directory, path == (try directory.fileURL(path.lastPathComponent)) else {
            throw NetworkError("拒绝更改本轮私有目录之外的文件权限。")
        }
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path.path)
    }

    private func bundledCore() throws -> Data {
        // PROC_PIDPATHINFO_MAXSIZE expands to 4 * MAXPATHLEN in proc_info.h;
        // Swift cannot import that expression on the current macOS SDK.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else {
            throw NetworkError("无法定位当前 worker 所属的应用。")
        }
        let executable = URL(fileURLWithPath: String(cString: buffer)).standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard executable.lastPathComponent == "CampusWorker", macOS.lastPathComponent == "MacOS",
              contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else {
            throw NetworkError("系统接管只能从完整签名的 CampusLink.app 启动。")
        }
        try verifySignature(bundle, nested: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let manifestData = try readRegularFile(resources.appendingPathComponent("mihomo-manifest.json"), maximum: 65_536)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              manifest["project"] as? String == "mihomo", manifest["version"] as? String == "v1.19.33",
              let expected = manifest["bundled_binary_sha256"] as? String,
              expected.count == 64, expected.allSatisfy({ $0.isHexDigit }) else {
            throw NetworkError("内置核心清单缺少固定版本或签名后的 SHA-256，拒绝以管理员身份执行。")
        }
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unsupported"
        #endif
        guard manifest["architecture"] as? String == architecture else {
            throw NetworkError("内置核心架构与当前 worker 不一致。")
        }
        let coreURL = resources.appendingPathComponent("mihomo")
        let bytes = try readRegularFile(coreURL, maximum: 128 * 1_024 * 1_024)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == expected.lowercased() else { throw NetworkError("内置核心 SHA-256 校验失败。") }
        try verifySignature(coreURL, nested: false)
        // Recheck the resource seal after reading to reject concurrent bundle
        // edits. Only the bytes just hashed are copied into the root directory.
        try verifySignature(bundle, nested: true)
        return bytes
    }

    private func verifySignature(_ url: URL, nested: Bool) throws {
        var code: SecStaticCode?
        let create = SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(rawValue: 0), &code)
        guard create == errSecSuccess, let code else { throw NetworkError("无法读取应用或核心的代码签名。") }
        var flags = kSecCSStrictValidate | kSecCSCheckAllArchitectures
        if nested { flags |= kSecCSCheckNestedCode }
        guard SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), nil) == errSecSuccess else {
            throw NetworkError("应用或内置核心签名校验失败，请使用完整构建的应用。")
        }
    }

    private func readRegularFile(_ url: URL, maximum: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NetworkError("无法读取内置核心文件：\(url.lastPathComponent)。") }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
              information.st_size > 0, information.st_size <= maximum else {
            throw NetworkError("内置核心文件类型或大小不符合预期。")
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw NetworkError("读取内置核心文件失败。") }
            if count == 0 { break }
            guard result.count + count <= maximum else { throw NetworkError("内置核心文件超过检查上限。") }
            result.append(contentsOf: buffer.prefix(count))
        }
        guard result.count == information.st_size else { throw NetworkError("内置核心文件在读取期间发生变化。") }
        return result
    }

    private func routeRows(_ table: String) -> [RouteRow] {
        table.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 4, fields[0] != "Destination", fields[2].contains("U") else { return nil }
            // netstat -rn -f inet: Destination Gateway Flags Netif [Expire].
            return RouteRow(destination: fields[0], flags: fields[2], interface: fields[3])
        }
    }

    private func rejectCompetingRoutes(_ table: String) throws {
        let rows = routeRows(table).filter { !$0.scoped }
        guard !rows.contains(where: { row in
            let cidr = canonicalCIDR(row.destination)
            return splitRoutes.contains(cidr ?? "")
                || (row.destination == "default" && row.interface.hasPrefix("utun"))
                || (row.interface.hasPrefix("utun") && (cidr?.split(separator: "/").last.flatMap { Int($0) } ?? 32) <= 1)
        }) else {
            throw NetworkError("已有 VPN/TUN 默认或 IPv4 分半接管路由，未覆盖其他软件的系统接管。")
        }
    }

    /// netstat abbreviates network destinations (e.g. 198.18/15). Normalize
    /// those strings without resolving names or trusting arbitrary IPC text.
    private func canonicalCIDR(_ value: String) -> String? {
        if value == "default" { return "0.0.0.0/0" }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count), octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        let prefix = parts.count == 2 ? Int(parts[1]) : octets.count * 8
        guard let prefix, (0...32).contains(prefix) else { return nil }
        let padded = (octets.map(String.init) + Array(repeating: "0", count: 4 - octets.count)).joined(separator: ".")
        guard let ip = try? NetworkValidation.ipv4(padded) else { return nil }
        let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << (32 - prefix)
        return "\(NetworkValidation.text(ip & mask))/\(prefix)"
    }

    private func vacantTUNName() throws -> String {
        for index in 0..<1_024 {
            let name = "utun\(index)"
            if if_nametoindex(name) == 0 { return name }
        }
        throw NetworkError("未找到空闲的 utun 接口名。")
    }

    private func vacantTUNAddress(table: String, exits: [FlowExit]) throws -> String {
        let existingAddresses = try InterfaceReader.ipv4Addresses()
            .compactMap { try? NetworkValidation.ipv4($0) }
            + exits.compactMap { try? NetworkValidation.ipv4($0.address) }
        let existingNetworks: [(UInt32, UInt32)] = routeRows(table).compactMap { row in
            guard let cidr = canonicalCIDR(row.destination) else { return nil }
            let pieces = cidr.split(separator: "/")
            guard let prefix = Int(pieces[1]), prefix > 0,
                  let network = try? NetworkValidation.ipv4(String(pieces[0])) else { return nil }
            return (network, UInt32.max << (32 - prefix))
        }
        let base: UInt32 = 0xC612_0000 // 198.18.0.0/15, reserved for benchmarking.
        for offset in stride(from: UInt32(0), to: UInt32(131_072), by: 4) {
            let candidate = base + offset
            guard !existingAddresses.contains(where: { $0 & 0xFFFF_FFFC == candidate }),
                  !existingNetworks.contains(where: { network, mask in
                      candidate & min(mask, 0xFFFF_FFFC) == network & min(mask, 0xFFFF_FFFC)
                  }) else { continue }
            return NetworkValidation.text(candidate + 1)
        }
        throw NetworkError("198.18.0.0/15 中没有与当前网络路由隔离的 /30 TUN 子网。")
    }

    private func systemDNSServers() throws -> [String] {
        let output = try run("/usr/sbin/scutil", ["--dns"], false)
        var servers: [String] = []
        for line in output.split(whereSeparator: \.isNewline) where line.trimmingCharacters(in: .whitespaces).hasPrefix("nameserver[") {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard let ip = try? NetworkValidation.unicast(value), ip >> 24 != 127,
                  ip & 0xFFFF_0000 != 0xA9FE_0000, !servers.contains(value) else { continue }
            servers.append(value)
        }
        guard !servers.isEmpty else {
            throw NetworkError("未找到可用的原系统 IPv4 DNS。请先为物理网络配置 DNS；未把网关假定为 DNS。")
        }
        return Array(servers.prefix(8))
    }

    private func checkProxyPort(address: String = "127.0.0.1", port: Int = TunConfiguration.proxyPort) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NetworkError("无法检查本地接入端口。") }
        defer { close(descriptor) }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = in_port_t(port).bigEndian
        local.sin_addr = in_addr(s_addr: inet_addr(address))
        let result = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw NetworkError("本地端口 \(address):\(port) 已被占用或无法使用。") }
    }

    private func verifyOwnedRoute(_ cidr: String, tunName: String, quiet: Bool = false) throws {
        guard let index = interfaceIndex else {
            throw NetworkError("TUN 接口已移除或同名接口被替换。")
        }
        try routeOwnership.verify(cidr, tunName: tunName, index: index, quiet: quiet)
    }

    private func field(_ name: String, in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let pieces = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pieces.count == 2, pieces[0] == name { return pieces[1] }
        }
        return nil
    }

    private func waitForDryRun() throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while let process = core, process.poll() == nil {
            try checkStop()
            reportProgress()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NetworkError("核心配置检查超时。") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard core?.exitCode == 0 else { throw NetworkError("内置核心拒绝本地生成的直连配置，请检查核心日志。") }
    }

    private func waitForReadiness(tunName: String, tunAddress: String, tunEnabled: Bool = true) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while ProcessInfo.processInfo.systemUptime < deadline {
            try checkStop()
            reportProgress()
            guard let core, core.poll() == nil else { throw NetworkError("核心在系统接管就绪前退出。") }
            if let config = try? controllerConfiguration(timeout: 0.5),
               let tun = config["tun"] as? [String: Any],
               tun["enable"] as? Bool == tunEnabled, tun["device"] as? String == tunName,
               (tun["stack"] as? String)?.lowercased() == aggregationMode.tunStack,
               tun["auto-route"] as? Bool == false,
               config["mixed-port"] as? Int == TunConfiguration.proxyPort {
                if !tunEnabled { return }
                if let observation = InterfaceReader.read(names: [tunName], includeStatistics: false)[tunName], observation.isUp,
                   observation.address == tunAddress, if_nametoindex(tunName) != 0 {
                    interfaceIndex = if_nametoindex(tunName)
                    try journal()
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NetworkError("未从私有控制接口确认指定核心配置\(tunEnabled ? "、TUN 和 IPv4" : "")就绪，未接管系统路由。")
    }

    private func probeExits(_ exits: [FlowExit], starting: Bool) throws -> [FlowExit] {
        var passing: [FlowExit] = []
        for (index, exit) in exits.enumerated() {
            try serviceControllerProgress()
            try inspectRunningRoutesIfDue()
            if starting {
                if lanProxySettings != nil {
                    lanProxySnapshot.detail = "正在探测出口 \(index + 1) / \(exits.count)：\(exit.interfaceName)；局域网端口尚未开放。"
                } else {
                    snapshot.detail = "正在探测出口 \(index + 1) / \(exits.count)：\(exit.interfaceName)；系统路由尚未接管。"
                }
                progress()
            }
            let name = "Exit-\(exit.interfaceName)"
            var components = URLComponents()
            components.path = "/proxies/\(name)/delay"
            components.queryItems = [URLQueryItem(name: "url", value: TunHealthProbe.url),
                                     URLQueryItem(name: "timeout", value: String(TunHealthProbe.timeoutMilliseconds)),
                                     URLQueryItem(name: "expected", value: TunHealthProbe.expectedStatus)]
            guard let path = components.string else { throw NetworkError("无法生成固定 HTTPS 探测请求。") }
            do {
                let delay = try controllerRequest(path: path, timeout: 3.5)
                // Never inspect a cached alive state after a failed /delay.
                guard delay.status == 200 else { throw NetworkError("核心探测返回 HTTP \(delay.status)。") }
                let proxy = try controllerRequest(path: "/proxies/\(name)", timeout: 1)
                guard proxy.status == 200,
                      TunHealthProbe.passed(delay: delay.object, proxy: proxy.object, name: name) else {
                    throw NetworkError("核心未确认本次 HTTPS 目标探测通过，或目标返回了非预期状态。")
                }
                try inspectRunningRoutesIfDue()
                passing.append(exit)
                if starting { log("出口 \(exit.interfaceName)（\(exit.address)）通过 \(TunHealthProbe.url) 的 HTTPS 探测。") }
            } catch {
                try checkStop()
                guard let core, core.poll() == nil else { throw NetworkError("直连核心在出口 HTTPS 探测期间退出。") }
                try inspectRunningRoutesIfDue()
                log("出口 \(exit.interfaceName)（\(exit.address)）未通过 \(TunHealthProbe.url) 的 HTTPS 探测：\(error.localizedDescription)\(starting ? " 本次不加入分流池。" : "")")
            }
        }
        return passing
    }

    private func reportProgress() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProgress >= 0.2 { lastProgress = now; progress() }
    }

    private func serviceControllerProgress() throws {
        try checkStop()
        guard let core, core.poll() == nil else { throw NetworkError("直连核心在控制请求期间退出。") }
        reportProgress()
    }

    private func inspectRunningRoutesIfDue() throws {
        if lanProxySettings != nil {
            guard [.starting, .running].contains(lanProxySnapshot.phase),
                  ProcessInfo.processInfo.systemUptime - lastRouteInspection >= 3 else { return }
            try inspectLANNetwork()
            lastRouteInspection = ProcessInfo.processInfo.systemUptime
            return
        }
        guard snapshot.phase == .running,
              ProcessInfo.processInfo.systemUptime - lastRouteInspection >= 3 else { return }
        let names = Set(activeExits.map(\.interfaceName))
            .union([snapshot.interfaceName, physicalName].compactMap { $0 })
        let observations = InterfaceReader.read(names: names, includeStatistics: false)
        guard let name = snapshot.interfaceName, let index = interfaceIndex,
              if_nametoindex(name) == index,
              let tun = observations[name], tun.isUp, tun.address == address,
              let physicalName, physicalIndex == if_nametoindex(physicalName),
              observations[physicalName]?.isUp == true,
              activeExits.allSatisfy({ exit in
                  guard let state = observations[exit.interfaceName] else { return false }
                  return state.isUp && state.address == exit.address
              }) else { throw NetworkError("HTTPS 探测期间 TUN、物理网卡或已入池出口的状态已变化。") }
        for cidr in routes { try verifyOwnedRoute(cidr, tunName: name, quiet: true) }
        lastRouteInspection = ProcessInfo.processInfo.systemUptime
    }

    /// The pinned core's Unix controller does not apply HTTP authentication.
    /// Its parent is root:wheel 0700; the secret is never put in argv or logs.
    private func controllerConfiguration(timeout: TimeInterval) throws -> [String: Any] {
        let response = try controllerRequest(path: "/configs", timeout: timeout)
        guard response.status == 200 else { throw NetworkError("核心控制接口未返回成功状态。") }
        return response.object
    }

    private struct ControllerResponse {
        let status: Int
        let object: [String: Any]
    }

    /// Nonblocking I/O uses one monotonic deadline for connect, write and read.
    /// While waiting, keep draining the core and observe stop/owner death at
    /// least every 50 ms. The root-owned socket directory is the access check.
    private func controllerRequest(path: String, timeout: TimeInterval) throws -> ControllerResponse {
        guard path.hasPrefix("/"), !path.contains("\r"), !path.contains("\n") else {
            throw NetworkError("核心控制请求路径无效。")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NetworkError("无法读取核心就绪状态。") }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw NetworkError("无法设置核心控制套接字。") }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var local = sockaddr_un()
        local.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(controllerPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: local.sun_path) else { throw NetworkError("核心控制套接字路径过长。") }
        withUnsafeMutableBytes(of: &local.sun_path) { target in
            bytes.withUnsafeBytes { source in target.copyMemory(from: source) }
        }
        local.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EWOULDBLOCK else { throw NetworkError("核心控制套接字尚未就绪。") }
            try waitForSocket(descriptor, events: Int16(POLLOUT), deadline: deadline)
            var socketError: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0, socketError == 0 else {
                throw NetworkError("无法连接核心控制套接字。")
            }
        }
        let request = Data("GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        var offset = 0
        while offset < request.count {
            try serviceControllerProgress()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NetworkError("核心控制请求超时。") }
            let count = request.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), $0.count - offset) }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                try waitForSocket(descriptor, events: Int16(POLLOUT), deadline: deadline); continue
            }
            guard count > 0 else { throw NetworkError("无法向核心查询就绪状态。") }
            offset += count
        }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            try serviceControllerProgress()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NetworkError("核心控制响应超时。") }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                try waitForSocket(descriptor, events: Int16(POLLIN), deadline: deadline); continue
            }
            guard count >= 0 else { throw NetworkError("读取核心状态响应失败。") }
            if count == 0 { break }
            guard response.count + count <= 256 * 1_024 else { throw NetworkError("核心状态响应超过上限。") }
            response.append(contentsOf: buffer.prefix(count))
        }
        guard let boundary = response.range(of: Data("\r\n\r\n".utf8)),
              let headers = String(data: response[..<boundary.lowerBound], encoding: .utf8),
              let firstLine = headers.components(separatedBy: "\r\n").first else {
            throw NetworkError("核心控制接口未返回 HTTP 响应。")
        }
        let statusLine = firstLine.split(separator: " ")
        guard statusLine.count >= 2, ["HTTP/1.1", "HTTP/1.0"].contains(String(statusLine[0])),
              let status = Int(statusLine[1]), (100...599).contains(status) else {
            throw NetworkError("核心控制接口返回了无效的 HTTP 状态。")
        }
        var body = Data(response[boundary.upperBound...])
        if headers.lowercased().contains("transfer-encoding: chunked") { body = try decodeChunks(body) }
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw NetworkError("核心控制接口未返回配置对象。")
        }
        return ControllerResponse(status: status, object: object)
    }

    private func waitForSocket(_ descriptor: Int32, events: Int16, deadline: TimeInterval) throws {
        while true {
            try serviceControllerProgress()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw NetworkError("核心控制请求超时。") }
            var item = pollfd(fd: descriptor, events: events, revents: 0)
            let ready = Darwin.poll(&item, 1, Int32(min(50, max(1, remaining * 1_000))))
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0, item.revents & Int16(POLLNVAL) == 0 else { throw NetworkError("核心控制套接字失效。") }
            if ready > 0 { return }
        }
    }

    private func decodeChunks(_ data: Data) throws -> Data {
        let bytes = Array(data)
        var result = Data()
        var index = 0
        while index < bytes.count {
            let start = index
            while index + 1 < bytes.count, !(bytes[index] == 13 && bytes[index + 1] == 10) { index += 1 }
            guard index + 1 < bytes.count,
                  let lengthText = String(decoding: bytes[start..<index], as: UTF8.self).split(separator: ";").first,
                  let length = Int(lengthText, radix: 16),
                  length >= 0 else { throw NetworkError("核心返回了无效的分块响应。") }
            index += 2
            if length == 0 { return result }
            guard length <= bytes.count - index - 2, bytes[index + length] == 13, bytes[index + length + 1] == 10 else {
                throw NetworkError("核心返回的分块响应不完整。")
            }
            result.append(contentsOf: bytes[index..<(index + length)])
            index += length + 2
        }
        throw NetworkError("核心分块响应缺少结束标记。")
    }

    private func journal() throws {
        guard let directory else { return }
        let record: [String: Any] = [
            "schema": 1, "workerPID": Int(getpid()), "corePID": core.map { Int($0.pid) } ?? 0,
            "serviceMode": lanProxySettings == nil ? "systemAggregation" : "lanProxy",
            "coreProcessGroup": core.map { Int($0.pid) } ?? 0,
            "coreStamp": core?.stamp.map { ["pid": Int($0.pid), "userID": Int($0.userID),
                "startedSeconds": $0.startedSeconds, "startedMicroseconds": $0.startedMicroseconds] as [String: Any] } ?? [:],
            "utun": snapshot.interfaceName ?? "", "ifindex": interfaceIndex ?? 0,
            "tunAddress": address ?? "", "physicalInterface": physicalName ?? "", "physicalIfindex": physicalIndex ?? 0,
            "routesPendingOrOwned": routes, "originalIPv4Routes": originalRoutes,
            "originalDefaultRoute": originalDefault,
            "exits": activeExits.map { ["interface": $0.interfaceName, "address": $0.address] },
            "lanListenAddress": lanProxySettings?.listenAddress ?? "", "lanPort": lanProxySettings?.port ?? 0,
            "lanInterface": lanProxyBinding?.interfaceName ?? "", "lanIfindex": lanProxyBinding?.index ?? 0,
            "lanAllowedCIDR": lanProxyBinding?.cidr ?? "",
            "recoveryOrder": lanProxySettings == nil
                ? "Verify interface index and exact route ownership; withdraw only recorded /1 routes, then stop the stamped core process group, then release virtual exits. Never restore the entire old routing table."
                : "Stop only the stamped core process group and confirm it exits, then release this session's virtual exits. No system takeover routes were installed.",
            "phase": lanProxySettings == nil ? snapshot.phase.rawValue : lanProxySnapshot.phase.rawValue
        ]
        let path = try directory.fileURL("recovery.json")
        try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]).write(to: path, options: .atomic)
        try setMode(path, 0o600)
    }

    /// posix_spawn establishes the process group atomically, before exec.
    /// Foundation Process + setpgid has a race with exec on macOS. The core
    /// gets a fixed environment and bounded, continuously drained output.
    private final class CoreProcess {
        let pid: pid_t
        let stamp: ProcessStamp?
        private let outputFD: Int32
        private let redactions: [String]
        private let log: (String) -> Void
        private var pending = Data()
        private(set) var exitCode: Int32?

        init(executable: String, arguments: [String], redact: String = "", redactions: [String] = [],
             log: @escaping (String) -> Void) throws {
            var descriptors: [Int32] = [0, 0]
            guard pipe(&descriptors) == 0 else { throw NetworkError("无法创建核心输出管道。") }
            var actions: posix_spawn_file_actions_t?
            var attributes: posix_spawnattr_t?
            posix_spawn_file_actions_init(&actions)
            posix_spawnattr_init(&attributes)
            defer {
                posix_spawn_file_actions_destroy(&actions)
                posix_spawnattr_destroy(&attributes)
                close(descriptors[1])
            }
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDERR_FILENO)
            posix_spawn_file_actions_addclose(&actions, descriptors[0])
            posix_spawn_file_actions_addclose(&actions, descriptors[1])
            posix_spawnattr_setpgroup(&attributes, 0)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
            let argvStorage = ([executable] + arguments).map { strdup($0) }
            let environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "HOME=/var/root"]
            let envStorage = environment.map { strdup($0) }
            defer { argvStorage.forEach { free($0) }; envStorage.forEach { free($0) } }
            var argv = argvStorage + [nil]
            var env = envStorage + [nil]
            var child: pid_t = 0
            let status = posix_spawn(&child, executable, &actions, &attributes, &argv, &env)
            guard status == 0 else {
                close(descriptors[0])
                throw NetworkError("无法启动内置直连核心：\(String(cString: strerror(status)))")
            }
            _ = fcntl(descriptors[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(descriptors[0], F_SETFD, FD_CLOEXEC)
            pid = child; outputFD = descriptors[0]
            stamp = ProcessStamp(pid: child)
            self.redactions = ([redact] + redactions).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            self.log = log
        }

        deinit { close(outputFD) }

        @discardableResult func poll() -> Int32? {
            drain()
            guard exitCode == nil else { return exitCode }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                let signal = status & 0x7f
                exitCode = signal == 0 ? (status >> 8) & 0xff : 128 + signal
                drain()
                if !pending.isEmpty { emit(pending); pending.removeAll() }
            } else if result < 0, errno == ECHILD { exitCode = 255 }
            return exitCode
        }

        func stop(progress: () -> Void = {}) -> String? {
            guard poll() == nil else { return nil }
            // Until waitpid reaps this direct child its PID cannot be reused.
            // Group signals are sent only while that child still leads it.
            if getpgid(pid) == pid { _ = kill(-pid, SIGTERM) }
            _ = kill(pid, SIGTERM)
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            while poll() == nil, ProcessInfo.processInfo.systemUptime < deadline {
                progress(); Thread.sleep(forTimeInterval: 0.05)
            }
            if poll() == nil {
                if getpgid(pid) == pid { _ = kill(-pid, SIGKILL) }
                _ = kill(pid, SIGKILL)
                let killDeadline = ProcessInfo.processInfo.systemUptime + 2
                while poll() == nil, ProcessInfo.processInfo.systemUptime < killDeadline {
                    progress(); Thread.sleep(forTimeInterval: 0.05)
                }
            }
            return poll() == nil ? "未确认直连核心退出（PID \(pid)），保留出口和恢复记录。" : nil
        }

        private func drain() {
            var buffer = [UInt8](repeating: 0, count: 8_192)
            for _ in 0..<64 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(outputFD, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                pending.append(contentsOf: buffer.prefix(count))
                while let newline = pending.firstIndex(of: 10) {
                    emit(Data(pending[..<newline])); pending.removeSubrange(...newline)
                }
                if pending.count > 65_536 { emit(Data(pending.prefix(65_536))); pending.removeAll(keepingCapacity: true) }
            }
        }

        private func emit(_ bytes: Data) {
            let message = redactions.reduce(String(decoding: bytes, as: UTF8.self)) {
                $0.replacingOccurrences(of: $1, with: "[凭据已隐藏]")
            }
            log("核心：\(message)")
        }
    }
}
