import Foundation

public enum CampusConstants {
    public static let version = "0.3.0"
    public static let defaultExitCount = 10
    public static let maxExitCount = 128
    public static let maxAutomaticHostCount = 1_022
    /// Preferred first name. The worker selects the first unused candidate so
    /// Parallels and other virtualization products can keep their own bridges.
    public static let bridgeName = "bridge100"
    public static let bridgeNameCandidates = (100...199).map { "bridge\($0)" }
    public static let providerBundleID = "io.github.campuslink.flow"
}

public enum AggregationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case lowPower
    case standard
    case aggressive

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lowPower: "低功耗"
        case .standard: "标准"
        case .aggressive: "暴力聚合（实验）"
        }
    }

    public var maxExitCount: Int {
        switch self {
        case .lowPower: 10
        case .standard: 32
        case .aggressive: CampusConstants.maxExitCount
        }
    }

    public var tunStack: String { self == .aggressive ? "mixed" : "gvisor" }
    public var statisticsInterval: TimeInterval { self == .lowPower ? 2 : 1 }
    public var uiPollInterval: TimeInterval { self == .lowPower ? 2 : 0.5 }
    public var allowsFlowAnimation: Bool { self != .lowPower }
}

public enum ExitAddressMode: String, Codable, Equatable, Sendable {
    case manual
    case automatic
}

public struct ExitConfiguration: Codable, Equatable, Identifiable, Sendable {
    public var index: Int
    public var isEnabled: Bool
    public var addressMode: ExitAddressMode
    public var address: String
    public var id: Int { index }
    public var interfaceName: String { Self.interfaceName(for: index) }
    public var peerName: String { "feth\(101 + index * 2)" }

    public init(index: Int, isEnabled: Bool = true, addressMode: ExitAddressMode = .manual, address: String = "") {
        self.index = index
        self.isEnabled = isEnabled
        self.addressMode = addressMode
        self.address = address
    }

    public static func interfaceName(for index: Int) -> String { "feth\(100 + index * 2)" }

    private enum CodingKeys: String, CodingKey { case index, isEnabled, addressMode, address }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        addressMode = try container.decodeIfPresent(ExitAddressMode.self, forKey: .addressMode) ?? .manual
        address = try container.decodeIfPresent(String.self, forKey: .address) ?? ""
    }
}

public struct NetworkSettings: Codable, Equatable, Sendable {
    public var physicalInterface: String
    public var netmask: String
    public var gateway: String
    public var exits: [ExitConfiguration]
    /// Saved tail configurations, restored in order when the active list grows.
    /// These entries never create interfaces or participate in the current pool.
    public var reservedExits: [ExitConfiguration]
    public var aggregationMode: AggregationMode
    public var lanProxy: LANProxySettings

    public init(physicalInterface: String = "", netmask: String = "255.255.255.0", gateway: String = "",
                exits: [ExitConfiguration] = (0..<CampusConstants.defaultExitCount).map { ExitConfiguration(index: $0) },
                aggregationMode: AggregationMode = .standard, reservedExits: [ExitConfiguration] = [],
                lanProxy: LANProxySettings = LANProxySettings()) {
        self.physicalInterface = physicalInterface
        self.netmask = netmask
        self.gateway = gateway
        self.exits = exits
        self.reservedExits = reservedExits
        self.aggregationMode = aggregationMode
        self.lanProxy = lanProxy
    }

    /// Only an explicit change of mode resizes the configured exits. Loading a
    /// saved configuration or selecting the existing mode keeps its count.
    public mutating func setAggregationMode(_ mode: AggregationMode) {
        guard mode != aggregationMode else { return }
        let count = mode.maxExitCount
        if exits.count > count {
            reservedExits = Array(exits.dropFirst(count)) + reservedExits
            exits = Array(exits.prefix(count))
        }
        aggregationMode = mode
        while exits.count < count { addExit() }
        for index in exits.indices { exits[index].index = index }
    }

    /// Manual additions share the restoration order used by mode changes.
    public mutating func addExit() {
        guard exits.count < aggregationMode.maxExitCount else { return }
        var exit = reservedExits.isEmpty
            ? ExitConfiguration(index: exits.count) : reservedExits.removeFirst()
        exit.index = exits.count
        exits.append(exit)
    }

    private enum CodingKeys: String, CodingKey { case physicalInterface, netmask, gateway, exits, reservedExits, aggregationMode, lanProxy, addressA, addressB }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        physicalInterface = try container.decode(String.self, forKey: .physicalInterface)
        netmask = try container.decodeIfPresent(String.self, forKey: .netmask) ?? "255.255.255.0"
        gateway = try container.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        aggregationMode = try container.decodeIfPresent(AggregationMode.self, forKey: .aggregationMode) ?? .standard
        lanProxy = try container.decodeIfPresent(LANProxySettings.self, forKey: .lanProxy) ?? LANProxySettings()
        reservedExits = try container.decodeIfPresent([ExitConfiguration].self, forKey: .reservedExits) ?? []
        if let saved = try container.decodeIfPresent([ExitConfiguration].self, forKey: .exits) {
            exits = saved
        } else {
            // Migrate the old pair of static addresses without changing the network.
            exits = (0..<CampusConstants.defaultExitCount).map { ExitConfiguration(index: $0) }
            exits[0].address = try container.decodeIfPresent(String.self, forKey: .addressA) ?? ""
            exits[1].address = try container.decodeIfPresent(String.self, forKey: .addressB) ?? ""
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(physicalInterface, forKey: .physicalInterface)
        try container.encode(netmask, forKey: .netmask)
        try container.encode(gateway, forKey: .gateway)
        try container.encode(exits, forKey: .exits)
        try container.encode(reservedExits, forKey: .reservedExits)
        try container.encode(aggregationMode, forKey: .aggregationMode)
        try container.encode(lanProxy, forKey: .lanProxy)
    }
}

public struct HardwareInterface: Identifiable, Hashable, Sendable {
    public let name: String
    public let device: String
    public var id: String { device }
    public var label: String { "\(name) · \(device)" }
    public init(name: String, device: String) { self.name = name; self.device = device }
}

public struct NetworkError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum NetworkValidation {
    public static func validate(settings: NetworkSettings) throws {
        guard settings.physicalInterface.range(of: "^en[0-9]{1,8}$", options: .regularExpression) != nil else {
            throw NetworkError("请选择有效的有线网卡，接口名称应为 en 加数字。")
        }
        guard (1...settings.aggregationMode.maxExitCount).contains(settings.exits.count),
              settings.exits.map(\.index) == Array(0..<settings.exits.count) else {
            throw NetworkError("\(settings.aggregationMode.title)模式的网络配置必须按顺序包含 1 至 \(settings.aggregationMode.maxExitCount) 个虚拟出口。")
        }
        guard settings.reservedExits.count <= CampusConstants.maxExitCount - settings.exits.count else {
            throw NetworkError("当前与备用出口配置合计不能超过 \(CampusConstants.maxExitCount) 个。")
        }
        guard settings.exits.contains(where: \.isEnabled) else { throw NetworkError("请至少启用一个虚拟出口。") }
        let automatic = settings.exits.filter { $0.isEnabled && $0.addressMode == .automatic }
        let configured = settings.exits.filter { $0.isEnabled && $0.addressMode == .manual && !$0.address.isEmpty }
        for item in automatic where !item.address.isEmpty {
            throw NetworkError("自动探测出口 \(item.index + 1) 不应填写固定 IPv4 地址。")
        }
        guard !configured.isEmpty || !automatic.isEmpty else { return } // Creating interfaces does not assign an address or route.
        let mask = try ipv4(settings.netmask)
        let inverse = ~mask
        guard mask != 0, inverse >= 3, inverse & (inverse &+ 1) == 0 else {
            throw NetworkError("子网掩码必须连续，且前缀长度在 /1 到 /30 之间。")
        }
        let router = try unicast(settings.gateway)
        let network = router & mask
        let broadcast = network | inverse
        guard router != network && router != broadcast else { throw NetworkError("网关不能是网络地址或广播地址。") }
        if !automatic.isEmpty, inverse - 1 > UInt32(CampusConstants.maxAutomaticHostCount) {
            throw NetworkError("自动探测仅支持最多 1022 个主机地址的子网，请使用 /22 至 /30 的子网掩码。")
        }
        var seen = Set<UInt32>()
        for item in configured {
            let ip = try unicast(item.address)
            guard ip & mask == network, ip != network, ip != broadcast, ip != router else {
                throw NetworkError("出口 \(item.index + 1) 必须使用网关子网内的主机地址，且不能等于网关。")
            }
            guard seen.insert(ip).inserted else { throw NetworkError("启用的出口不能使用重复的 IPv4 地址。") }
        }
        if !automatic.isEmpty {
            let candidates = hostCandidates(router: router, mask: mask,
                                            excluding: Set(configured.map(\.address) + settings.reservedExits.map(\.address)))
            guard candidates.count >= automatic.count else {
                throw NetworkError("此子网排除网关、手动地址和备用地址后，候选地址不足以配置 \(automatic.count) 个自动出口。")
            }
        }
    }

    /// Plans candidates without sending packets. Callers supply all local IPv4
    /// addresses (including aliases) so discovery cannot reuse this Mac's IPs.
    public static func automaticCandidates(settings: NetworkSettings, excluding: Set<String>) throws -> [String] {
        try validate(settings: settings)
        let automaticCount = settings.exits.filter { $0.isEnabled && $0.addressMode == .automatic }.count
        guard automaticCount > 0 else { return [] }
        let manual = settings.exits.filter { $0.isEnabled && $0.addressMode == .manual }.map(\.address)
        let candidates = hostCandidates(router: try unicast(settings.gateway), mask: try ipv4(settings.netmask),
                                        excluding: excluding.union(manual).union(settings.reservedExits.map(\.address)))
        guard candidates.count >= automaticCount else {
            throw NetworkError("此子网排除网关、手动地址、备用地址和本机已有地址后，候选地址不足以配置 \(automaticCount) 个自动出口。")
        }
        return candidates
    }

    /// Plans the one-shot button operation without changing the saved modes or
    /// addresses. Unlike legacy automatic mode, disabled saved addresses are
    /// reserved as well, including dormant exits saved by a mode change.
    public static func addressDiscoveryCandidates(settings: NetworkSettings, excluding: Set<String> = []) throws -> [String] {
        guard settings.exits.contains(where: { $0.isEnabled && $0.address.isEmpty }) else {
            throw NetworkError("没有需要填入 IPv4 的启用出口；已有地址将保留。")
        }
        var planned = settings
        for index in planned.exits.indices {
            planned.exits[index].addressMode = planned.exits[index].isEnabled && planned.exits[index].address.isEmpty
                ? .automatic : .manual
        }
        let reserved = Set((settings.exits + settings.reservedExits).filter { !$0.address.isEmpty }.map(\.address))
        return try automaticCandidates(settings: planned, excluding: excluding.union(reserved))
    }

    private static func hostCandidates(router: UInt32, mask: UInt32, excluding: Set<String>) -> [String] {
        let network = router & mask
        let broadcast = network | ~mask
        return (network + 1 ..< broadcast).compactMap { value in
            let address = text(value)
            guard value != router, !excluding.contains(address), (try? unicast(address)) != nil else { return nil }
            return address
        }
    }

    public static func subnet(settings: NetworkSettings) throws -> String? {
        try validate(settings: settings)
        guard settings.exits.contains(where: { $0.isEnabled && ($0.addressMode == .automatic || !$0.address.isEmpty) }) else { return nil }
        let mask = try ipv4(settings.netmask)
        return text(try ipv4(settings.gateway) & mask) + "/" + String(mask.nonzeroBitCount)
    }

    public static func ipv4(_ value: String) throws -> UInt32 {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { throw NetworkError("请输入完整的 IPv4 地址。") }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }), part.count <= 3,
                  let byte = UInt32(part), byte <= 255, String(byte) == part else {
                throw NetworkError("IPv4 地址必须是四段 0 到 255 的十进制数，且不能包含空格或前导零。")
            }
            result = result << 8 | byte
        }
        return result
    }

    public static func unicast(_ value: String) throws -> UInt32 {
        let address = try ipv4(value)
        let first = address >> 24
        guard first > 0, first < 224, first != 127, address >> 16 != 0xA9FE else {
            throw NetworkError("请使用可联网的 IPv4 单播地址，不能使用回环、组播或链路本地地址。")
        }
        return address
    }

    public static func text(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
    }
}

public struct FlowExit: Codable, Equatable, Sendable {
    public let interfaceName: String
    public let address: String
    public init(interfaceName: String, address: String) { self.interfaceName = interfaceName; self.address = address }

    public static func validate(_ exits: [FlowExit]) throws {
        let allowed = Set((0..<CampusConstants.maxExitCount).map(ExitConfiguration.interfaceName))
        guard !exits.isEmpty, exits.count <= CampusConstants.maxExitCount,
              Set(exits.map(\.interfaceName)).count == exits.count,
              Set(exits.map(\.address)).count == exits.count else { throw NetworkError("系统分流需要 1 至 \(CampusConstants.maxExitCount) 个不同的有效出口。") }
        for item in exits {
            guard allowed.contains(item.interfaceName) else { throw NetworkError("系统分流配置包含不属于 CampusLink 的接口。") }
            _ = try NetworkValidation.unicast(item.address)
        }
    }
}
