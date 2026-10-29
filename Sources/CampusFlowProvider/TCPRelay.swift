import CampusNetwork
import Darwin
import Foundation
import Network
import NetworkExtension

/// Small I/O boundary so relay lifecycle and TCP half-closes can also be
/// exercised with a controlled local stream, without activating an extension.
protocol TCPFlowChannel: AnyObject {
    func prepareConnection(_ parameters: nw_parameters_t, interface: nw_interface_t)
    func open(withLocalEndpoint: NWHostEndpoint?, completionHandler: @escaping @Sendable (Error?) -> Void)
    func readData(completionHandler: @escaping (Data?, Error?) -> Void)
    func write(_ data: Data, withCompletionHandler: @escaping @Sendable (Error?) -> Void)
    func closeReadWithError(_ error: Error?)
    func closeWriteWithError(_ error: Error?)
}

extension NEAppProxyTCPFlow: TCPFlowChannel {
    func prepareConnection(_ parameters: nw_parameters_t, interface: nw_interface_t) {
        setMetadata(parameters)
        networkInterface = interface
    }
}

/// One TCP flow, permanently assigned to one local interface and source IP.
/// All state is confined to the provider's serial queue. Each direction reads
/// again only after its previous write completes, which bounds buffering.
final class TCPRelay: @unchecked Sendable {
    let id = UUID()
    let exit: FlowExit
    private let flow: TCPFlowChannel
    private let connection: nw_connection_t
    private let queue: DispatchQueue
    private let completion: (UUID, Error?) -> Void
    private let interfaceIndex: UInt32
    private let remoteAddressIsAllowed: (UInt32) -> Bool
    private var hasOpenedFlow = false
    private var hasStartedOpening = false
    private var localReadEnded = false
    private var localFINCompleted = false
    private var remoteReadEnded = false
    private var isClosed = false
    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private var lastActivity = DispatchTime.now().uptimeNanoseconds

    init(flow: TCPFlowChannel, destination: NWHostEndpoint, exit: FlowExit,
         interface: nw_interface_t, queue: DispatchQueue,
         remoteAddressIsAllowed: @escaping (UInt32) -> Bool = FlowPolicy.shouldAggregate(address:),
         completion: @escaping (UUID, Error?) -> Void) {
        self.flow = flow
        self.exit = exit
        self.queue = queue
        self.completion = completion
        interfaceIndex = nw_interface_get_index(interface)
        self.remoteAddressIsAllowed = remoteAddressIsAllowed

        // Configure plain TCP, preserving the application's bytes (including
        // TLS) without terminating TLS or adding any remote-proxy protocol.
        let parameters = nw_parameters_create()
        let stack = nw_parameters_copy_default_protocol_stack(parameters)
        let tcp = nw_tcp_create_options()
        nw_tcp_options_set_connection_timeout(tcp, 15)
        nw_protocol_stack_set_transport_protocol(stack, tcp)
        flow.prepareConnection(parameters, interface: interface)
        nw_parameters_require_interface(parameters, interface)
        nw_parameters_set_local_endpoint(parameters, nw_endpoint_create_host(exit.address, "0"))
        connection = nw_connection_create(nw_endpoint_create_host(destination.hostname, destination.port), parameters)
        nw_connection_set_queue(connection, queue)
    }

    func start() {
        guard !isClosed else { return }
        nw_connection_set_state_changed_handler(connection) { [weak self] state, error in
            guard let self, !self.isClosed else { return }
            switch state {
            case nw_connection_state_ready:
                self.openFlow()
            case nw_connection_state_failed:
                // A terminal state notification can precede delivery of
                // bytes already buffered by TCP (including after FIN).
                // Established flows drain through receive/send completions;
                // cancelling here would truncate a reply under backpressure.
                if !self.hasOpenedFlow {
                    self.close(error: Self.connectionError(error, fallback: "出口连接失败。"))
                }
            case nw_connection_state_cancelled:
                self.close(error: NetworkError("出口连接已取消。"))
            default:
                break // Waiting/preparing are bounded by the connect timeout.
            }
        }
        nw_connection_start(connection)
    }

    func checkTimeout(now: UInt64) {
        guard !isClosed else { return }
        let elapsed = now &- (hasOpenedFlow ? lastActivity : startedAt)
        let seconds: UInt64 = hasOpenedFlow ? 300 : 20
        if elapsed > seconds * 1_000_000_000 {
            close(error: NetworkError(hasOpenedFlow ? "连接空闲超时。" : "出口连接建立超时。"))
        }
    }

    func close(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        nw_connection_set_state_changed_handler(connection, nil)
        nw_connection_cancel(connection)
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
        completion(id, error)
    }

    private func openFlow() {
        guard !hasStartedOpening, !isClosed else { return }
        guard verifyConnectedPath() else {
            close(error: NetworkError("连接的实际接口、源 IPv4 或目标地址不符合出口配置。"))
            return
        }
        hasStartedOpening = true
        // The local flow keeps its original socket endpoint. Binding occurs
        // on our outbound connection, never on the application's socket.
        flow.open(withLocalEndpoint: nil) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.isClosed else { return }
                if let error { self.close(error: error); return }
                self.hasOpenedFlow = true
                self.touch()
                self.readFromApplication()
                self.readFromNetwork()
            }
        }
    }

    private func readFromApplication() {
        guard !isClosed, !localReadEnded else { return }
        flow.readData { [weak self] data, error in
            guard let self else { return }
            self.queue.async {
                guard !self.isClosed else { return }
                if let error { self.close(error: error); return }
                guard let data, !data.isEmpty else {
                    self.finishApplicationRead()
                    return
                }
                self.touch()
                // readData has no size argument. Reject anomalously large
                // chunks instead of retaining unbounded framework buffers.
                guard data.count <= 1_048_576 else {
                    self.close(error: NetworkError("单次流数据超过转发缓冲上限。"))
                    return
                }
                let content = data.withUnsafeBytes { DispatchData(bytes: $0) }
                nw_connection_send(self.connection, content as dispatch_data_t, _nw_content_context_default_message, true) { [weak self] error in
                    guard let self, !self.isClosed else { return }
                    if let error {
                        self.close(error: Self.connectionError(error, fallback: "出口发送失败。"))
                    } else {
                        self.touch()
                        self.readFromApplication()
                    }
                }
            }
        }
    }

    private func finishApplicationRead() {
        guard !localReadEnded, !isClosed else { return }
        localReadEnded = true
        flow.closeReadWithError(nil)
        // FIN the network write side, while continuing to deliver its reply.
        nw_connection_send(connection, nil, _nw_content_context_final_send, true) { [weak self] error in
            guard let self, !self.isClosed else { return }
            if let error {
                self.close(error: Self.connectionError(error, fallback: "出口半关闭失败。"))
            } else {
                self.localFINCompleted = true
                self.touch()
                self.finishIfBothDirectionsEnded()
            }
        }
    }

    private func readFromNetwork() {
        guard !isClosed, !remoteReadEnded else { return }
        nw_connection_receive(connection, 1, 32_768) { [weak self] content, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            let receiveError: Error? = error.map { Self.connectionError($0, fallback: "出口接收失败。") }
            let data = content.map { Data($0 as DispatchData) } ?? Data()
            if !data.isEmpty {
                self.touch()
                self.flow.write(data) { [weak self] writeError in
                    guard let self else { return }
                    self.queue.async {
                        guard !self.isClosed else { return }
                        if let writeError { self.close(error: writeError); return }
                        self.touch()
                        self.finishNetworkRead(isComplete: isComplete, error: receiveError)
                    }
                }
            } else {
                self.finishNetworkRead(isComplete: isComplete, error: receiveError)
            }
        }
    }

    private func finishNetworkRead(isComplete: Bool, error: Error?) {
        if let error {
            close(error: error)
        } else if isComplete {
            remoteReadEnded = true
            flow.closeWriteWithError(nil)
            finishIfBothDirectionsEnded()
        } else {
            readFromNetwork()
        }
    }

    private func finishIfBothDirectionsEnded() {
        if localFINCompleted && remoteReadEnded { close(error: nil) }
    }

    private func touch() { lastActivity = DispatchTime.now().uptimeNanoseconds }

    private func verifyConnectedPath() -> Bool {
        guard let path = nw_connection_copy_current_path(connection),
              let local = nw_path_copy_effective_local_endpoint(path),
              let remote = nw_path_copy_effective_remote_endpoint(path),
              String(cString: nw_endpoint_get_hostname(local)) == exit.address,
              let ip = try? NetworkValidation.ipv4(String(cString: nw_endpoint_get_hostname(remote))),
              remoteAddressIsAllowed(ip) else { return false }
        var matchesInterface = false
        nw_path_enumerate_interfaces(path) { interface in
            if nw_interface_get_index(interface) == self.interfaceIndex { matchesInterface = true }
            return true
        }
        return matchesInterface
    }

    private static func connectionError(_ error: nw_error_t?, fallback: String) -> Error {
        guard let error else { return NetworkError(fallback) }
        return NSError(domain: "CampusLink.Flow.Network", code: Int(nw_error_get_error_code(error)),
                       userInfo: [NSLocalizedDescriptionKey: fallback,
                                  NSUnderlyingErrorKey: nw_error_copy_cf_error(error).takeRetainedValue()])
    }
}
