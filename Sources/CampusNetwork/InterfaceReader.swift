import Darwin
import Foundation

public struct InterfaceObservation: Sendable {
    public let name: String
    public var mac: String?
    public var address: String?
    public var netmask: String?
    public var flags: UInt32
    public var receivedBytes: UInt64?
    public var sentBytes: UInt64?
    public var isUp: Bool { flags & UInt32(IFF_UP) != 0 }
}

/// Read-only snapshots of kernel interface data. Missing data stays nil; no
/// configuration or discovery packets are sent by this reader.
public enum InterfaceReader {
    /// Includes IPv4 aliases and real bridge addresses, but never CampusLink's
    /// feth exits, loopback, or a tunnel interface.
    public static func lanAddresses() throws -> [LANProxyAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw NetworkError("无法读取本机局域网地址。") }
        defer { freeifaddrs(list) }
        var addresses: [LANProxyAddress] = []
        var seen = Set<String>()
        var cursor = list
        while let current = cursor {
            let item = current.pointee
            cursor = item.ifa_next
            let name = String(cString: item.ifa_name)
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  LANProxySettings.isLANInterfaceName(name),
                  let ip = item.ifa_addr.flatMap(ipv4String),
                  let netmask = item.ifa_netmask.flatMap(ipv4String) else { continue }
            let address = LANProxyAddress(interfaceName: name, address: ip, netmask: netmask)
            guard address.cidr != nil, seen.insert(address.id).inserted else { continue }
            addresses.append(address)
        }
        return addresses.sorted {
            if $0.interfaceName.hasPrefix("en") != $1.interfaceName.hasPrefix("en") { return $0.interfaceName.hasPrefix("en") }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }

    public static func ipv4Addresses() throws -> Set<String> {
        try ipv4Addresses(on: nil)
    }

    /// Return all IPv4 addresses currently assigned to one interface. The
    /// optional name keeps the shared read-only enumeration in one place and
    /// lets the PF prototype reject ambiguous source-address selection.
    public static func ipv4Addresses(on interface: String?) throws -> Set<String> {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw NetworkError("无法读取本机 IPv4 地址，未开始分配地址。") }
        defer { freeifaddrs(list) }
        var addresses = Set<String>()
        var cursor = list
        while let current = cursor {
            let item = current.pointee
            cursor = item.ifa_next
            if let interface, String(cString: item.ifa_name) != interface { continue }
            if let address = item.ifa_addr.flatMap(ipv4String) { addresses.insert(address) }
        }
        return addresses
    }

    public static func read(name: String) -> InterfaceObservation? {
        read(names: [name])[name]
    }

    /// Read all requested interfaces from one enumeration and one 64-bit
    /// counter table, rather than repeating both operations for every exit.
    public static func read(names: Set<String>, includeStatistics: Bool = true) -> [String: InterfaceObservation] {
        guard !names.isEmpty else { return [:] }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [:] }
        defer { freeifaddrs(list) }
        var observations: [String: InterfaceObservation] = [:]
        var cursor = list
        while let current = cursor {
            let item = current.pointee
            cursor = item.ifa_next
            let name = String(cString: item.ifa_name)
            guard names.contains(name) else { continue }
            var observation = observations[name] ?? InterfaceObservation(name: name, flags: item.ifa_flags)
            observation.flags = item.ifa_flags
            defer { observations[name] = observation }
            guard let address = item.ifa_addr else { continue }
            if Int32(address.pointee.sa_family) == AF_LINK {
                let link = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_dl.self).pointee
                let offset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + Int(link.sdl_nlen)
                // sockaddr_dl is variable length; feth100 + six MAC bytes is
                // longer than the fixed sdl_data tuple imported by Swift.
                if link.sdl_alen == 6, Int(link.sdl_len) >= offset + 6 {
                    let bytes = UnsafeRawPointer(address).advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                    observation.mac = (0..<6).map { String(format: "%02x", bytes[$0]) }.joined(separator: ":")
                }
            } else if Int32(address.pointee.sa_family) == AF_INET, observation.address == nil {
                observation.address = ipv4String(address)
                observation.netmask = item.ifa_netmask.flatMap(ipv4String)
            }
        }
        if includeStatistics {
            for (name, counters) in byteCounters(names: names) where observations[name] != nil {
                observations[name]?.receivedBytes = counters.received
                observations[name]?.sentBytes = counters.sent
            }
        }
        return observations
    }

    /// getifaddrs exposes if_data's 32-bit byte counters on macOS. Read the
    /// NET_RT_IFLIST2 messages instead: if_msghdr2 contains if_data64, so a
    /// busy interface crossing 4 GiB does not appear to reset its counters.
    /// The sysctl has no new-value buffer and cannot change network settings.
    private static func byteCounters(names: Set<String>) -> [String: (received: UInt64, sent: UInt64)] {
        var namesByIndex: [UInt16: String] = [:]
        for name in names {
            let index = if_nametoindex(name)
            if index != 0, index <= UInt32(UInt16.max) { namesByIndex[UInt16(index)] = name }
        }
        guard !namesByIndex.isEmpty else { return [:] }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        let mibCount = u_int(mib.count)
        // Interface creation between the size query and the read can grow
        // the list. Retry only that race, and bound the allocation.
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, mibCount, nil, &size, nil, 0) == 0,
                  size > 0, size <= 4 * 1_024 * 1_024 else { return [:] }
            var bytes = [UInt8](repeating: 0, count: size)
            let result = bytes.withUnsafeMutableBytes { buffer in
                sysctl(&mib, mibCount, buffer.baseAddress, &size, nil, 0)
            }
            if result != 0 {
                if errno == ENOMEM { continue }
                return [:]
            }
            guard size <= bytes.count else { return [:] }
            return bytes.withUnsafeBytes { buffer in
                var counters: [String: (received: UInt64, sent: UInt64)] = [:]
                var offset = 0
                while offset < size {
                    // Every routing message starts with length, version,
                    // and type. Never load a full header before checking it.
                    guard size - offset >= 4 else { return [:] }
                    let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                    guard length >= 4, length <= size - offset else { return [:] }
                    if buffer[offset + 2] == UInt8(RTM_VERSION),
                       buffer[offset + 3] == UInt8(RTM_IFINFO2) {
                        guard length >= MemoryLayout<if_msghdr2>.size else { return [:] }
                        let header = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                        if let name = namesByIndex[header.ifm_index], if_nametoindex(name) == UInt32(header.ifm_index) {
                            counters[name] = (header.ifm_data.ifi_ibytes, header.ifm_data.ifi_obytes)
                        }
                    }
                    offset += length
                }
                return counters
            }
        }
        return [:]
    }

    private static func ipv4String(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        guard Int32(address.pointee.sa_family) == AF_INET else { return nil }
        var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &value, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }
}
