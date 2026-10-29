import Darwin
import Foundation

/// An address observed on an active local interface, never a saved subnet.
public struct LANProxyAddress: Equatable, Identifiable, Sendable {
    public let interfaceName: String
    public let address: String
    public let netmask: String
    public var id: String { "\(interfaceName):\(address)" }
    public var label: String { "\(address) · \(interfaceName)" }
    public var cidr: String? { try? Self.subnet(address: address, netmask: netmask) }

    public init(interfaceName: String, address: String, netmask: String) {
        self.interfaceName = interfaceName; self.address = address; self.netmask = netmask
    }

    /// Restrict clients to the actual private subnet of the selected address.
    /// A malformed or unusually broad mask must not expose a public subnet.
    public static func subnet(address: String, netmask: String) throws -> String {
        let ip = try NetworkValidation.ipv4(address)
        let mask = try NetworkValidation.ipv4(netmask)
        let inverse = ~mask
        guard mask != 0, inverse >= 3, inverse & (inverse &+ 1) == 0 else {
            throw NetworkError("局域网监听地址需要连续的 /1 至 /30 子网掩码。")
        }
        let privateNetwork: UInt32
        let privateMask: UInt32
        switch ip {
        case 0x0A00_0000...0x0AFF_FFFF: (privateNetwork, privateMask) = (0x0A00_0000, 0xFF00_0000)
        case 0xAC10_0000...0xAC1F_FFFF: (privateNetwork, privateMask) = (0xAC10_0000, 0xFFF0_0000)
        case 0xC0A8_0000...0xC0A8_FFFF: (privateNetwork, privateMask) = (0xC0A8_0000, 0xFFFF_0000)
        default: throw NetworkError("局域网代理仅允许监听本机的 10、172.16–31 或 192.168 私有 IPv4 地址。")
        }
        let network = ip & mask
        guard mask & privateMask == privateMask, network & privateMask == privateNetwork else {
            throw NetworkError("所选局域网的子网掩码超出了私有地址范围。")
        }
        if ip == network || ip == network | inverse {
            throw NetworkError("局域网监听地址不能是网络地址或广播地址。")
        }
        return "\(NetworkValidation.text(network))/\(mask.nonzeroBitCount)"
    }

    static func isPrivateAddress(_ address: String) -> Bool {
        guard let ip = try? NetworkValidation.ipv4(address) else { return false }
        return (0x0A00_0000...0x0AFF_FFFF).contains(ip)
            || (0xAC10_0000...0xAC1F_FFFF).contains(ip)
            || (0xC0A8_0000...0xC0A8_FFFF).contains(ip)
    }
}

/// Validated against the current kernel interface inventory by the worker.
public struct LANProxyBinding: Equatable, Sendable {
    public let interfaceName: String
    public let address: String
    public let netmask: String
    public let cidr: String
    public let index: UInt32
}

public struct LANProxySettings: Codable, Equatable, Sendable {
    public var interfaceName: String
    public var listenAddress: String
    public var port: Int
    public var authenticationEnabled: Bool
    public var username: String
    public var password: String

    public init(interfaceName: String = "", listenAddress: String = "", port: Int = 18_798,
                authenticationEnabled: Bool = true, username: String = "campuslink",
                password: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) {
        self.interfaceName = interfaceName; self.listenAddress = listenAddress; self.port = port
        self.authenticationEnabled = authenticationEnabled; self.username = username; self.password = password
    }

    /// Display-only convenience. The worker obtains a fresh binding rather
    /// than trusting a CIDR supplied through settings or IPC.
    public var allowedCIDR: String? { try? validateBinding().cidr }

    public func validate() throws {
        guard Self.isLANInterfaceName(interfaceName) else {
            throw NetworkError("请选择本机有效的局域网接口。")
        }
        guard LANProxyAddress.isPrivateAddress(listenAddress) else {
            throw NetworkError("局域网代理仅允许监听本机的 10、172.16–31 或 192.168 私有 IPv4 地址。")
        }
        guard (1_024...65_535).contains(port), port != TunConfiguration.proxyPort else {
            throw NetworkError("局域网代理端口应为 1024 至 65535，且不能使用内部探测端口 18797。")
        }
        if authenticationEnabled {
            guard !username.isEmpty, username.utf8.count <= 255, !username.contains(":"),
                  username.utf8.allSatisfy({ (33...126).contains($0) }),
                  !password.isEmpty, password.utf8.count <= 255,
                  password.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw NetworkError("代理账号和密码应为 1 至 255 字节的可见英文字符，账号不能包含冒号或空格。")
            }
        }
    }

    public func validateBinding() throws -> LANProxyBinding {
        try validate()
        let index = if_nametoindex(interfaceName)
        guard index != 0,
              let address = try InterfaceReader.lanAddresses().first(where: {
                  $0.interfaceName == interfaceName && $0.address == listenAddress
              }), if_nametoindex(interfaceName) == index else {
            throw NetworkError("所选局域网地址已不在本机接口上，请刷新地址后重新选择。")
        }
        return LANProxyBinding(interfaceName: interfaceName, address: listenAddress,
                               netmask: address.netmask,
                               cidr: try LANProxyAddress.subnet(address: address.address, netmask: address.netmask), index: index)
    }

    static func isLANInterfaceName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count < Int(IFNAMSIZ),
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return false }
        return !["lo", "utun", "feth", "gif", "stf", "ipsec", "ppp"].contains(where: name.hasPrefix)
    }

    private enum CodingKeys: String, CodingKey { case interfaceName, listenAddress, port, authenticationEnabled, username, password }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(interfaceName: try container.decodeIfPresent(String.self, forKey: .interfaceName) ?? "",
                  listenAddress: try container.decodeIfPresent(String.self, forKey: .listenAddress) ?? "",
                  port: try container.decodeIfPresent(Int.self, forKey: .port) ?? 18_798,
                  authenticationEnabled: try container.decodeIfPresent(Bool.self, forKey: .authenticationEnabled) ?? true,
                  username: try container.decodeIfPresent(String.self, forKey: .username) ?? "campuslink",
                  password: try container.decodeIfPresent(String.self, forKey: .password) ?? UUID().uuidString.replacingOccurrences(of: "-", with: ""))
    }
}

public enum LANProxyPhase: String, Codable, Sendable {
    case idle, starting, running, stopping, stopped, failed
    public var label: String {
        switch self {
        case .idle: "局域网代理未启动"
        case .starting: "正在开启局域网代理"
        case .running: "局域网代理已开启"
        case .stopping: "正在关闭局域网代理"
        case .stopped: "局域网代理已停止"
        case .failed: "局域网代理需要处理"
        }
    }
}

public struct LANProxySnapshot: Codable, Equatable, Sendable {
    public var phase: LANProxyPhase
    public var isActive: Bool
    public var listenAddress: String?
    public var port: Int?
    public var exitCount: Int
    public var detail: String
    public var label: String { phase.label }
    public init(phase: LANProxyPhase = .idle, isActive: Bool = false, listenAddress: String? = nil,
                port: Int? = nil, exitCount: Int = 0, detail: String = "尚未启动局域网代理。") {
        self.phase = phase; self.isActive = isActive; self.listenAddress = listenAddress
        self.port = port; self.exitCount = exitCount; self.detail = detail
    }
}
