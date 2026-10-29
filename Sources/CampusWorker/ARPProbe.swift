import CampusNetwork
import Darwin
import Foundation

struct ARPConflict {
    let address: String
    let sourceMAC: String
    let competingProbe: Bool
}

struct ARPProbeResult {
    let conflicts: [ARPConflict]
    let statistics: ARPProbeStatistics

    var probesSent: Int { statistics.probesSent }
}

/// Loads the system libpcap at runtime, without a third-party C package.
/// Function signatures and packet-header layout match the macOS SDK pcap.h.
private final class PacketCapture {
    typealias OpenLive = @convention(c) (UnsafePointer<CChar>?, Int32, Int32, Int32, UnsafeMutablePointer<CChar>?) -> OpaquePointer?
    typealias Close = @convention(c) (OpaquePointer?) -> Void
    typealias Datalink = @convention(c) (OpaquePointer?) -> Int32
    typealias GetError = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    typealias Compile = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int32, UInt32) -> Int32
    typealias SetFilter = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32
    typealias FreeCode = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias SetNonblock = @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<CChar>?) -> Int32
    typealias SendPacket = @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int32) -> Int32
    typealias NextPacket = @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafeRawPointer?>?, UnsafeMutablePointer<UnsafePointer<UInt8>?>?) -> Int32

    private let library: UnsafeMutableRawPointer
    let openLive: OpenLive
    let close: Close
    let datalink: Datalink
    let getError: GetError
    let compile: Compile
    let setFilter: SetFilter
    let freeCode: FreeCode
    let setNonblock: SetNonblock
    let sendPacket: SendPacket
    let nextPacket: NextPacket

    init() throws {
        guard let library = dlopen("/usr/lib/libpcap.A.dylib", RTLD_NOW | RTLD_LOCAL) else {
            throw ARPProbeError.message("无法加载 macOS 系统 libpcap。")
        }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else {
                throw ARPProbeError.message("系统 libpcap 缺少必要接口：\(name)。")
            }
            return unsafeBitCast(address, to: type)
        }
        do {
            openLive = try symbol("pcap_open_live", as: OpenLive.self)
            close = try symbol("pcap_close", as: Close.self)
            datalink = try symbol("pcap_datalink", as: Datalink.self)
            getError = try symbol("pcap_geterr", as: GetError.self)
            compile = try symbol("pcap_compile", as: Compile.self)
            setFilter = try symbol("pcap_setfilter", as: SetFilter.self)
            freeCode = try symbol("pcap_freecode", as: FreeCode.self)
            setNonblock = try symbol("pcap_setnonblock", as: SetNonblock.self)
            sendPacket = try symbol("pcap_sendpacket", as: SendPacket.self)
            nextPacket = try symbol("pcap_next_ex", as: NextPacket.self)
            self.library = library
        } catch {
            dlclose(library)
            throw error
        }
    }

    deinit { dlclose(library) }

    func error(_ handle: OpaquePointer) -> ARPProbeError {
        let detail = getError(handle).map { String(cString: $0) } ?? "未知错误"
        return .message("ARP 探测失败：\(detail)")
    }
}

enum ARPProbe {
    static func run(interface: String, targets: [String], shouldStop: () -> Bool) throws -> ARPProbeResult {
        try run(interface: interface, targets: targets, repetitions: 3, shouldStop: shouldStop)
    }

    /// Discovery sends one request per candidate. Both passes are capped at
    /// 50 packets/second; chosen addresses then receive a three-pass recheck.
    static func runFast(interface: String, targets: [String], shouldStop: () -> Bool) throws -> ARPProbeResult {
        try run(interface: interface, targets: targets, repetitions: 1, shouldStop: shouldStop)
    }

    private static func run(interface: String, targets: [String], repetitions: Int,
                            shouldStop: () -> Bool) throws -> ARPProbeResult {
        guard !targets.isEmpty else { throw ARPProbeError.message("没有需要探测的 IPv4 地址。") }
        let targetSet = Set(targets)
        let sourceMAC = try interfaceMAC(interface)
        let capture = try PacketCapture()
        var errorBuffer = [CChar](repeating: 0, count: 256)
        let handle = interface.withCString { name in
            errorBuffer.withUnsafeMutableBufferPointer {
                capture.openLive(name, 2_048, 1, 50, $0.baseAddress)
            }
        }
        guard let handle else {
            let message = errorBuffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw ARPProbeError.message("无法开始 ARP 抓包：\(message)")
        }
        defer { capture.close(handle) }
        guard capture.datalink(handle) == 1 else {
            throw ARPProbeError.message("ARP 探测要求以太网接口（DLT_EN10MB）。")
        }

        // struct bpf_program is a u_int followed by an aligned pointer.
        let program = UnsafeMutableRawPointer.allocate(byteCount: 2 * MemoryLayout<UInt>.size, alignment: MemoryLayout<UInt>.alignment)
        program.initializeMemory(as: UInt8.self, repeating: 0, count: 2 * MemoryLayout<UInt>.size)
        defer { program.deallocate() }
        guard "arp".withCString({ capture.compile(handle, program, $0, 1, UInt32.max) }) == 0 else {
            throw capture.error(handle)
        }
        defer { capture.freeCode(program) }
        guard capture.setFilter(handle, program) == 0 else { throw capture.error(handle) }
        guard errorBuffer.withUnsafeMutableBufferPointer({ capture.setNonblock(handle, 1, $0.baseAddress) }) == 0 else {
            throw capture.error(handle)
        }

        let started = ProcessInfo.processInfo.systemUptime
        let minimumSendInterval = ARPProbeLoop.minimumSendInterval
        var schedule: [(time: TimeInterval, address: String)] = []
        for (targetIndex, target) in targets.enumerated() {
            var sendAt = repetitions == 1
                ? started + Double(targetIndex) * minimumSendInterval
                : started + Double.random(in: 0...1)
            for index in 0..<repetitions {
                if index > 0 { sendAt += Double.random(in: 1...2) }
                schedule.append((sendAt, target))
            }
        }
        schedule.sort { $0.time < $1.time }
        for index in 1..<schedule.count {
            schedule[index].time = max(schedule[index].time, schedule[index - 1].time + minimumSendInterval)
        }
        var conflicts: [ARPConflict] = []
        var seen = Set<String>()
        let statistics = try ARPProbeLoop.run(schedule: schedule.map(\.time), started: started,
                                              shouldStop: shouldStop, sendProbe: { index in
            let frame = try probeFrame(sourceMAC: sourceMAC, target: schedule[index].address)
            guard frame.withUnsafeBufferPointer({ capture.sendPacket(handle, $0.baseAddress, Int32($0.count)) }) == 0 else {
                throw capture.error(handle)
            }
        }, receivePackets: {
            // A busy network must not starve transmission or cancellation.
            let captureDeadline = ProcessInfo.processInfo.systemUptime + 0.005
            for _ in 0..<256 {
                if ProcessInfo.processInfo.systemUptime >= captureDeadline { break }
                var header: UnsafeRawPointer?
                var bytes: UnsafePointer<UInt8>?
                let result = capture.nextPacket(handle, &header, &bytes)
                if result == 0 { break }
                guard result > 0, let header, let bytes else { throw capture.error(handle) }
                // pcap_pkthdr begins with timeval, then the 32-bit captured length.
                let length = header.load(fromByteOffset: MemoryLayout<timeval>.size, as: UInt32.self)
                guard length <= 2_048 else { throw ARPProbeError.message("ARP 抓包返回了无效数据长度。") }
                let packet = Array(UnsafeBufferPointer(start: bytes, count: Int(length)))
                if let conflict = parseClaim(packet, targets: targetSet, sourceMAC: sourceMAC) {
                    let key = "\(conflict.address)/\(conflict.sourceMAC)/\(conflict.competingProbe)"
                    if seen.insert(key).inserted { conflicts.append(conflict) }
                }
            }
        })
        return ARPProbeResult(conflicts: conflicts, statistics: statistics)
    }

    private static func interfaceMAC(_ interface: String) throws -> [UInt8] {
        guard let mac = InterfaceReader.read(name: interface)?.mac else {
            throw ARPProbeError.message("接口 \(interface) 没有可用于 ARP 探测的以太网硬件地址。")
        }
        let bytes = mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6, bytes.contains(where: { $0 != 0 }), bytes[0] & 1 == 0 else {
            throw ARPProbeError.message("接口硬件地址无效。")
        }
        return bytes
    }

    private static func probeFrame(sourceMAC: [UInt8], target: String) throws -> [UInt8] {
        var address = in_addr()
        guard target.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            throw ARPProbeError.message("无效的 ARP 目标 IPv4 地址。")
        }
        let targetBytes = withUnsafeBytes(of: address.s_addr) { Array($0) }
        var frame = [UInt8](repeating: 255, count: 6) + sourceMAC + [0x08, 0x06]
        frame += [0, 1, 0x08, 0, 6, 4, 0, 1]
        frame += sourceMAC + [UInt8](repeating: 0, count: 4)
        frame += [UInt8](repeating: 0, count: 6) + targetBytes
        frame += [UInt8](repeating: 0, count: 60 - frame.count)
        return frame
    }

    private static func parseClaim(_ bytes: [UInt8], targets: Set<String>, sourceMAC: [UInt8]) -> ARPConflict? {
        guard bytes.count >= 42, Array(bytes[12..<14]) == [0x08, 0x06],
              Array(bytes[14..<20]) == [0, 1, 0x08, 0, 6, 4],
              bytes[20] == 0, bytes[21] == 1 || bytes[21] == 2 else { return nil }
        let senderMAC = Array(bytes[22..<28])
        guard senderMAC != sourceMAC else { return nil }
        let senderIP = bytes[28..<32].map(String.init).joined(separator: ".")
        let targetIP = bytes[38..<42].map(String.init).joined(separator: ".")
        let competing = bytes[21] == 1 && senderIP == "0.0.0.0" && targets.contains(targetIP)
        guard targets.contains(senderIP) || competing else { return nil }
        return ARPConflict(address: competing ? targetIP : senderIP,
                           sourceMAC: senderMAC.map { String(format: "%02x", $0) }.joined(separator: ":"),
                           competingProbe: competing)
    }
}
