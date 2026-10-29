import Foundation

/// A deliberately limited PF experiment. The worker must also verify the live
/// route, addresses, interface ownership, and existing connections before load.
/// No caller-supplied PF text, anchor path, host name, or shell fragment is used.
public struct PFTestConfiguration: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let targetAddress: String
    public let originalInterface: String
    public let originalAddress: String
    public let netmask: String
    public let gateway: String
    public let exits: [FlowExit]

    public init(sessionID: UUID = UUID(), targetAddress: String, originalInterface: String,
                originalAddress: String, netmask: String, gateway: String, exits: [FlowExit]) {
        self.sessionID = sessionID
        self.targetAddress = targetAddress
        self.originalInterface = originalInterface
        self.originalAddress = originalAddress
        self.netmask = netmask
        self.gateway = gateway
        self.exits = exits
    }
}

public struct PFTestPlan: Equatable, Sendable {
    public let configuration: PFTestConfiguration
    public let anchorName: String
    public let packetTag: String
    public let ruleLabels: [String]
    public let rules: String

    /// `localAddresses` must come from a fresh, complete getifaddrs snapshot in
    /// the privileged worker. It includes aliases and other physical interfaces.
    public init(configuration: PFTestConfiguration, localAddresses: Set<String> = []) throws {
        guard configuration.exits.count == 2 else {
            throw NetworkError("PF 实验必须恰好选择两个已配置的虚拟出口。")
        }
        try FlowExit.validate(configuration.exits)
        let settings = NetworkSettings(
            physicalInterface: configuration.originalInterface,
            netmask: configuration.netmask,
            gateway: configuration.gateway,
            exits: configuration.exits.enumerated().map { ExitConfiguration(index: $0.offset, address: $0.element.address) })
        try NetworkValidation.validate(settings: settings)

        let original = try NetworkValidation.unicast(configuration.originalAddress)
        let target = try NetworkValidation.unicast(configuration.targetAddress)
        let gateway = try NetworkValidation.unicast(configuration.gateway)
        let mask = try NetworkValidation.ipv4(configuration.netmask)
        let network = gateway & mask
        let broadcast = network | ~mask
        let exitAddresses = Set(configuration.exits.map(\.address))
        guard original != gateway, !exitAddresses.contains(configuration.originalAddress) else {
            throw NetworkError("PF 实验的原始源地址不能等于网关或虚拟出口地址。")
        }
        guard target != original, target != gateway, target != network, target != broadcast,
              !exitAddresses.contains(configuration.targetAddress), !localAddresses.contains(configuration.targetAddress) else {
            throw NetworkError("PF 实验目标不能是本机、网关、虚拟出口、网络地址或广播地址。")
        }

        let identifier = configuration.sessionID.uuidString.lowercased()
        self.configuration = configuration
        anchorName = "com.apple/000.CampusLink.\(identifier)"
        packetTag = "CampusLink.\(identifier)"
        ruleLabels = configuration.exits.indices.map { "CampusLink.\(identifier).\($0)" }

        // NAT chooses one address per new state. Route rules then select the
        // matching feth from that translated address, rather than independently
        // advancing a second round-robin pool. A tag prevents unrelated traffic
        // already bound to an exit address from matching these route rules.
        let pool = configuration.exits.map(\.address).joined(separator: ", ")
        var lines = ["nat on \(configuration.originalInterface) inet proto tcp from \(configuration.originalAddress) to \(configuration.targetAddress) tag \"\(packetTag)\" -> { \(pool) } round-robin"]
        for (index, item) in configuration.exits.enumerated() {
            // The initial packet is seen on the original route, while replies
            // arrive on feth. Floating states permit reverse NAT across them.
            lines.append("pass out quick on \(configuration.originalInterface) route-to (\(item.interfaceName) \(configuration.gateway)) inet proto tcp from \(item.address) to \(configuration.targetAddress) flags S/SA tagged \"\(packetTag)\" keep state (floating, max 128, tcp.first 30, tcp.opening 15, tcp.established 15, tcp.closing 3, tcp.finwait 3, tcp.closed 3) label \"\(ruleLabels[index])\"")
        }
        rules = lines.joined(separator: "\n") + "\n"
    }
}

/// Inspects command output only. The caller must treat a failed command as an
/// error before calling these helpers; an error message is not an empty table.
public enum PFTestInspection {
    /// Both live root rulesets need an unrestricted wildcard hook. An anchor
    /// loaded without these hooks exists but will never process these packets.
    public static func hasRequiredAnchors(nat: String, filter: String) -> Bool {
        func hasHook(_ output: String, keyword: String) -> Bool {
            let pattern = "^\\s*\(keyword)\\s+\"com\\.apple/\\*\"(?:\\s+all)?\\s*$"
            return output.components(separatedBy: .newlines).contains {
                $0.range(of: pattern, options: .regularExpression) != nil
            }
        }
        return hasHook(nat, keyword: "nat-anchor") && hasHook(filter, keyword: "anchor")
    }

    /// Extracts the explicit interface from `route -n get <IPv4>`. A VPN or
    /// ambiguous/changed output is rejected instead of assuming a physical NIC.
    public static func routeInterface(output: String) throws -> String {
        let fields = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("interface:") }
        guard fields.count == 1 else {
            throw NetworkError("无法唯一确认实验目标当前使用的出站接口。")
        }
        let value = String(fields[0].dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces)
        guard value.range(of: "^en[0-9]{1,8}$", options: .regularExpression) != nil else {
            throw NetworkError("PF 实验目标的当前路由必须经过 en 数字接口；请先处理接管该目标的 VPN 或 TUN。")
        }
        return value
    }

    /// Exact IPv4 tokens, with an optional PF `:port` or netstat `.port` suffix.
    /// It does not confuse 1.1.1.1 with 11.1.1.1, 1.1.1.10, or a host name.
    public static func containsAddress(in output: String, address: String) -> Bool {
        guard (try? NetworkValidation.ipv4(address)) != nil else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: address)
        let pattern = "(?<![0-9A-Za-z_.:])(?:::[fF]{4}:)?\(escaped)(?:[.:][0-9*]+)?(?![0-9A-Za-z_.:])"
        return output.range(of: pattern, options: .regularExpression) != nil
    }

    /// Deliberately includes states involving the original address: macOS shows
    /// NAT's original LAN key and does not expose a reliable CLI owner selector.
    /// Waiting for an unrelated same-target state is safer than deleting it.
    public static func hasRelatedStates(output: String, plan: PFTestPlan) -> Bool {
        let sources = [plan.configuration.originalAddress] + plan.configuration.exits.map(\.address)
        return output.components(separatedBy: .newlines).contains { line in
            containsAddress(in: line, address: plan.configuration.targetAddress)
                && sources.contains { containsAddress(in: line, address: $0) }
        }
    }

    /// `netstat -an -p tcp` rows start with tcp/tcp4/tcp6. Check every endpoint
    /// token in the row so extra platform columns cannot hide a live connection.
    public static func hasTCPConnections(output: String, target: String) -> Bool {
        output.components(separatedBy: .newlines).contains { line in
            guard let proto = line.split(whereSeparator: \.isWhitespace).first,
                  ["tcp", "tcp4", "tcp6"].contains(String(proto)) else { return false }
            return containsAddress(in: line, address: target)
        }
    }

    /// A token is an opaque UInt64 belonging to this invocation of pfctl -E.
    /// Releasing an inferred or duplicated token could affect another service.
    public static func enableToken(output: String) throws -> String {
        let fields = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.range(of: "^Token(?:\\s|:|$)", options: .regularExpression) != nil }
        guard fields.count == 1,
              fields[0].range(of: "^Token\\s*:\\s*[0-9]+$", options: .regularExpression) != nil,
              let colon = fields[0].firstIndex(of: ":"),
              let value = UInt64(fields[0][fields[0].index(after: colon)...].trimmingCharacters(in: .whitespaces)) else {
            throw NetworkError("无法唯一确认本次 PF 启用引用 Token；不会猜测或释放其他服务的引用。")
        }
        return String(value)
    }
}
