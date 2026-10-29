// Controlled local TCP tests. This executable never activates a Network
// Extension, creates a virtual interface, or sends traffic outside 127.0.0.1.
import CampusNetwork
import Darwin
import Foundation
import Network
import NetworkExtension

setbuf(stdout, nil)

func trace(_ message: String) {
    if ProcessInfo.processInfo.environment["CAMPUSLINK_TEST_TRACE"] == "1" { print(message) }
}
func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

func listener() -> (Int32, UInt16) {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    require(descriptor >= 0, "Cannot create local test socket")
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let addressLength = socklen_t(address.sin_len)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, addressLength) }
    }
    require(result == 0 && listen(descriptor, 4) == 0, "Cannot listen on loopback")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
    }
    return (descriptor, UInt16(bigEndian: address.sin_port))
}

func loopbackInterface() -> nw_interface_t {
    let (descriptor, port) = listener()
    defer { Darwin.close(descriptor) }
    DispatchQueue.global().async {
        let client = accept(descriptor, nil, nil)
        if client >= 0 {
            var byte: UInt8 = 0
            _ = recv(client, &byte, 1, 0)
            Darwin.close(client)
        }
    }
    let ready = DispatchSemaphore(value: 0)
    var result: nw_interface_t?
    let parameters = nw_parameters_create()
    nw_protocol_stack_set_transport_protocol(nw_parameters_copy_default_protocol_stack(parameters), nw_tcp_create_options())
    let connection = nw_connection_create(nw_endpoint_create_host("127.0.0.1", String(port)), parameters)
    nw_connection_set_queue(connection, DispatchQueue(label: "campuslink.test.probe"))
    nw_connection_set_state_changed_handler(connection) { state, _ in
        if state == nw_connection_state_ready {
            if let path = nw_connection_copy_current_path(connection) {
                nw_path_enumerate_interfaces(path) { interface in
                    if String(cString: nw_interface_get_name(interface)) == "lo0" { result = interface }
                    return true
                }
            }
            ready.signal()
        } else if state == nw_connection_state_failed {
            ready.signal()
        }
    }
    nw_connection_start(connection)
    require(ready.wait(timeout: .now() + 5) == .success, "Loopback interface discovery timed out")
    nw_connection_set_state_changed_handler(connection, nil)
    nw_connection_cancel(connection)
    guard let result else { fatalError("No loopback interface in local connection path") }
    return result
}

/// A fake application stream driving the real TCPRelay and its real, bound
/// Network.framework TCP connection. Delayed writes exercise relay backpressure.
final class ApplicationFlow: TCPFlowChannel, @unchecked Sendable {
    let queue: DispatchQueue
    let payload: Data
    let waitsForRemoteFIN: Bool
    private var suppliedPayload = false
    private var pendingRead: ((Data?, Error?) -> Void)?
    private(set) var received = Data()
    private(set) var didOpen = false
    private(set) var readClosed = false
    private(set) var writeClosed = false
    private(set) var error: Error?
    private(set) var outstandingWrites = 0
    private(set) var maximumOutstandingWrites = 0

    init(queue: DispatchQueue, payload: Data, waitsForRemoteFIN: Bool) {
        self.queue = queue; self.payload = payload; self.waitsForRemoteFIN = waitsForRemoteFIN
    }
    func prepareConnection(_ parameters: nw_parameters_t, interface: nw_interface_t) {}
    func open(withLocalEndpoint: NWHostEndpoint?, completionHandler: @escaping @Sendable (Error?) -> Void) {
        trace("flow open")
        didOpen = true
        queue.async { completionHandler(nil) }
    }
    func readData(completionHandler: @escaping (Data?, Error?) -> Void) {
        trace("flow read")
        require(pendingRead == nil, "Application has more than one pending read")
        if !suppliedPayload {
            suppliedPayload = true
            queue.async { completionHandler(self.payload, nil) }
        } else if waitsForRemoteFIN && !writeClosed {
            pendingRead = completionHandler
        } else {
            queue.async { completionHandler(Data(), nil) }
        }
    }
    func write(_ data: Data, withCompletionHandler: @escaping @Sendable (Error?) -> Void) {
        trace("flow write \(data.count)")
        outstandingWrites += 1
        maximumOutstandingWrites = max(maximumOutstandingWrites, outstandingWrites)
        queue.asyncAfter(deadline: .now() + .milliseconds(2)) {
            self.received.append(data)
            self.outstandingWrites -= 1
            withCompletionHandler(nil)
        }
    }
    func closeReadWithError(_ error: Error?) {
        trace("flow close read \(String(describing: error))")
        readClosed = true
        self.error = self.error ?? error
    }
    func closeWriteWithError(_ error: Error?) {
        trace("flow close write \(String(describing: error))")
        writeClosed = true
        self.error = self.error ?? error
        if let pendingRead {
            self.pendingRead = nil
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { pendingRead(Data(), nil) }
        }
    }
}

func sendAll(_ descriptor: Int32, _ data: Data) {
    data.withUnsafeBytes { buffer in
        var sent = 0
        while sent < buffer.count {
            let result = send(descriptor, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
            require(result > 0, "Local server send failed")
            sent += result
        }
    }
}

func runRelay(interface: nw_interface_t, serverFINFirst: Bool) {
    let (descriptor, port) = listener()
    defer { Darwin.close(descriptor) }
    let request = Data((0..<131_071).map { UInt8($0 % 251) })
    let reply = Data((0..<262_147).map { UInt8($0 % 239) })
    let serverDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let client = accept(descriptor, nil, nil)
        trace("server accept")
        require(client >= 0, "Local server accept failed")
        defer { Darwin.close(client); serverDone.signal() }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        if serverFINFirst { sendAll(client, reply); shutdown(client, SHUT_WR) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &buffer, buffer.count, 0)
            trace("server receive \(count)")
            require(count >= 0, "Local server receive failed or timed out")
            if count == 0 { break }
            received.append(contentsOf: buffer.prefix(count))
        }
        require(received == request, "Relay lost request bytes before FIN")
        if !serverFINFirst { sendAll(client, reply); shutdown(client, SHUT_WR) }
    }
    let queue = DispatchQueue(label: "campuslink.test.relay")
    let flow = ApplicationFlow(queue: queue, payload: request, waitsForRemoteFIN: serverFINFirst)
    let relayDone = DispatchSemaphore(value: 0)
    var completionCount = 0
    var relay: TCPRelay?
    queue.sync {
        relay = TCPRelay(flow: flow, destination: NWHostEndpoint(hostname: "127.0.0.1", port: String(port)),
                         exit: FlowExit(interfaceName: "lo0", address: "127.0.0.1"), interface: interface,
                         queue: queue, remoteAddressIsAllowed: { $0 == 0x7F000001 }) { _, error in
            require(error == nil, "Relay unexpectedly failed: \(String(describing: error))")
            completionCount += 1
            relayDone.signal()
        }
        relay!.start()
    }
    require(relayDone.wait(timeout: .now() + 10) == .success, "TCP relay half-close timed out")
    require(serverDone.wait(timeout: .now() + 5) == .success, "Local server did not finish")
    queue.sync {
        require(flow.received == reply, "Relay lost reply bytes before FIN")
        require(flow.readClosed && flow.writeClosed && flow.error == nil, "Flow did not close cleanly")
        require(flow.maximumOutstandingWrites == 1, "Relay did not apply inbound backpressure")
        relay?.close(error: nil)
        require(completionCount == 1, "Relay completed more than once")
        relay = nil
    }
    print("PASS: TCP relay \(serverFINFirst ? "server" : "application") FIN first, exact bytes, backpressure, idempotent close")
}

func runConnectFailure(interface: nw_interface_t) {
    let (descriptor, port) = listener()
    Darwin.close(descriptor) // A deliberate, local connection refusal.
    let queue = DispatchQueue(label: "campuslink.test.failure")
    let flow = ApplicationFlow(queue: queue, payload: Data(), waitsForRemoteFIN: false)
    let done = DispatchSemaphore(value: 0)
    var completionCount = 0
    var relay: TCPRelay?
    queue.sync {
        relay = TCPRelay(flow: flow, destination: NWHostEndpoint(hostname: "127.0.0.1", port: String(port)),
                         exit: FlowExit(interfaceName: "lo0", address: "127.0.0.1"), interface: interface,
                         queue: queue, remoteAddressIsAllowed: { $0 == 0x7F000001 }) { _, error in
            require(error != nil, "Connection refusal must report failure")
            completionCount += 1
            done.signal()
        }
        relay?.start()
        // A waiting route must also be bounded if the OS delays refusal.
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) {
            relay?.checkTimeout(now: DispatchTime.now().uptimeNanoseconds + 21_000_000_000)
        }
    }
    require(done.wait(timeout: .now() + 3) == .success, "Failed connection did not finish")
    queue.sync {
        require(!flow.didOpen && flow.readClosed && flow.writeClosed, "A failed connection opened the app flow")
        relay?.close(error: nil)
        require(completionCount == 1, "Failed connection completed twice")
        relay = nil
    }
    print("PASS: connection refusal/timeout closes unopened flow exactly once")
}

func runIdleTimeout(interface: nw_interface_t) {
    let (descriptor, port) = listener()
    defer { Darwin.close(descriptor) }
    let serverWaiting = DispatchSemaphore(value: 0)
    let releaseServer = DispatchSemaphore(value: 0)
    let serverDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let client = accept(descriptor, nil, nil)
        require(client >= 0, "Idle server accept failed")
        defer { Darwin.close(client); serverDone.signal() }
        var byte: UInt8 = 0
        require(recv(client, &byte, 1, 0) == 0, "Idle client must half-close")
        serverWaiting.signal()
        _ = releaseServer.wait(timeout: .now() + 5)
    }
    let queue = DispatchQueue(label: "campuslink.test.idle")
    let flow = ApplicationFlow(queue: queue, payload: Data(), waitsForRemoteFIN: false)
    let done = DispatchSemaphore(value: 0)
    var relay: TCPRelay?
    queue.sync {
        relay = TCPRelay(flow: flow, destination: NWHostEndpoint(hostname: "127.0.0.1", port: String(port)),
                         exit: FlowExit(interfaceName: "lo0", address: "127.0.0.1"), interface: interface,
                         queue: queue, remoteAddressIsAllowed: { $0 == 0x7F000001 }) { _, error in
            require(error != nil, "Idle timeout must report failure")
            done.signal()
        }
        relay?.start()
    }
    require(serverWaiting.wait(timeout: .now() + 3) == .success, "Idle connection was not established")
    queue.sync { relay?.checkTimeout(now: DispatchTime.now().uptimeNanoseconds + 301_000_000_000) }
    require(done.wait(timeout: .now() + 3) == .success, "Idle timeout did not cancel connection")
    releaseServer.signal()
    require(serverDone.wait(timeout: .now() + 3) == .success, "Idle server did not finish")
    queue.sync {
        require(flow.didOpen && flow.readClosed && flow.writeClosed, "Idle flow was not fully closed")
        relay = nil
    }
    print("PASS: established idle flow releases both directions on timeout")
}

for host in ["example.com", "a.b.example.com", "EXAMPLE.COM.", "xn--fiqs8s.example", "10.0.0.2"] {
    require(FlowPolicy.shouldAggregate(host: host), "Expected ordinary destination: \(host)")
}
for host in ["localhost", "LOCALHOST.", "router", "host.local", "x.localhost", "home.arpa", "127.0.0.1", "169.254.1.2", "224.0.0.1", "255.255.255.255", "0.0.0.0", "::1", "bad..example", "bad_name.example", "-bad.example", "999.1.1.1"] {
    require(!FlowPolicy.shouldAggregate(host: host), "Expected system-path destination: \(host)")
}
print("PASS: DNS-name browser destinations and local/special-address policy")
let interface = loopbackInterface()
runRelay(interface: interface, serverFINFirst: false)
runRelay(interface: interface, serverFINFirst: true)
runConnectFailure(interface: interface)
runIdleTimeout(interface: interface)
print("Controlled TCP relay validation passed; no Network Extension was activated.")
