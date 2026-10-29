import Darwin
import Foundation

public enum ConnectionPhase: String, Codable, Sendable {
    case idle, authorizing, checking, starting, running, stopping, stopped, failed
    public var label: String {
        switch self {
        case .idle, .stopped: return "出口未创建"
        case .authorizing: return "等待管理员授权"
        case .checking: return "检查网络环境"
        case .starting: return "正在创建虚拟出口"
        case .running: return "虚拟出口已创建"
        case .stopping: return "正在停止并清理"
        case .failed: return "需要处理"
        }
    }
    public var isBusy: Bool { [.authorizing, .checking, .starting, .running, .stopping].contains(self) }
}

public enum ExitStatus: String, Codable, Sendable {
    case disabled, pending, creating, unconfigured, checking, ready, conflict, failed, stopped
    public var label: String {
        switch self {
        case .disabled: return "未启用"
        case .pending: return "待创建"
        case .creating: return "创建中"
        case .unconfigured: return "未配置地址"
        case .checking: return "检查冲突"
        case .ready: return "IPv4 地址已配置"
        case .conflict: return "IP 冲突"
        case .failed: return "出口异常"
        case .stopped: return "已停止"
        }
    }
}

public struct ExitSnapshot: Codable, Equatable, Identifiable, Sendable {
    public let index: Int
    public var status: ExitStatus
    public var mac: String?
    public var address: String?
    public var netmask: String?
    public var gateway: String?
    public var detail: String
    public var receivedBytes: UInt64?
    public var sentBytes: UInt64?
    public var flags: UInt32?
    public var id: Int { index }
    public var interfaceName: String { ExitConfiguration.interfaceName(for: index) }
    public var isUp: Bool? { flags.map { $0 & UInt32(IFF_UP) != 0 } }

    public init(index: Int, status: ExitStatus = .pending, mac: String? = nil, address: String? = nil,
                netmask: String? = nil, gateway: String? = nil, detail: String = "",
                receivedBytes: UInt64? = nil, sentBytes: UInt64? = nil, flags: UInt32? = nil) {
        self.index = index; self.status = status; self.mac = mac; self.address = address
        self.netmask = netmask; self.gateway = gateway; self.detail = detail
        self.receivedBytes = receivedBytes; self.sentBytes = sentBytes; self.flags = flags
    }
}

public struct WorkerEvent: Codable, Sendable {
    public let phase: ConnectionPhase
    public let message: String
    public let pid: Int
    public let cleanupWarnings: [String]
    public let exits: [ExitSnapshot]
    public let pfTest: PFTestSnapshot?
    public let discovery: AddressDiscoveryResult?
    public let tun: TunSnapshot?
    public let lanProxy: LANProxySnapshot?
    /// Monotonic time for this event's counter sample. Older workers omit it.
    public let sampleUptime: TimeInterval?
    public init(phase: ConnectionPhase, message: String, pid: Int, cleanupWarnings: [String] = [], exits: [ExitSnapshot] = [], pfTest: PFTestSnapshot? = nil,
                discovery: AddressDiscoveryResult? = nil, tun: TunSnapshot? = nil, lanProxy: LANProxySnapshot? = nil,
                sampleUptime: TimeInterval? = ProcessInfo.processInfo.systemUptime) {
        self.phase = phase; self.message = message; self.pid = pid
        self.cleanupWarnings = cleanupWarnings; self.exits = exits
        self.pfTest = pfTest; self.discovery = discovery; self.tun = tun; self.lanProxy = lanProxy; self.sampleUptime = sampleUptime
    }
}

public struct DiscoveredAddress: Codable, Equatable, Sendable {
    public let index: Int
    public let address: String
    public init(index: Int, address: String) { self.index = index; self.address = address }
}

public struct AddressDiscoveryResult: Codable, Equatable, Sendable {
    public let assignments: [DiscoveredAddress]
    public init(assignments: [DiscoveredAddress]) { self.assignments = assignments }
}

public struct PFTestCommand: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case start, stop }
    public let id: UUID
    public let action: Action
    public let targetAddress: String?
    public init(id: UUID = UUID(), action: Action, targetAddress: String? = nil) {
        self.id = id; self.action = action; self.targetAddress = targetAddress
    }
}

public enum PFTestPhase: String, Codable, Sendable {
    case idle, starting, running, stopping, stopped, failed
    public var label: String {
        switch self {
        case .idle: return "验证未启动"
        case .starting: return "正在加载验证规则"
        case .running: return "验证规则已加载"
        case .stopping: return "正在撤销验证规则"
        case .stopped: return "验证已停止"
        case .failed: return "验证需要处理"
        }
    }
}

public struct PFTestSnapshot: Codable, Sendable {
    public var phase: PFTestPhase
    public var commandID: UUID?
    /// Remains true if resources could not be removed, even on failure.
    public var isActive: Bool
    public var targetAddress: String?
    public var exits: [FlowExit]
    public var detail: String
    public init(phase: PFTestPhase = .idle, commandID: UUID? = nil, isActive: Bool = false,
                targetAddress: String? = nil, exits: [FlowExit] = [], detail: String = "仅验证指定 IPv4 目标的 TCP 新连接。") {
        self.phase = phase; self.commandID = commandID; self.isActive = isActive
        self.targetAddress = targetAddress; self.exits = exits; self.detail = detail
    }
}

public enum WorkerOperation: String, Codable, Sendable {
    case createExits, discoverAddresses, startAggregation, startLANProxy
}

public enum TunPhase: String, Codable, Sendable {
    case idle, starting, running, stopping, stopped, failed
    public var label: String {
        switch self {
        case .idle: return "系统聚合未启动"
        case .starting: return "正在开启系统聚合"
        case .running: return "IPv4 系统接管已开启"
        case .stopping: return "正在恢复系统网络"
        case .stopped: return "系统聚合已停止"
        case .failed: return "系统聚合需要处理"
        }
    }
}

public struct TunSnapshot: Codable, Equatable, Sendable {
    public var phase: TunPhase
    /// Remains true while owned routes or a core process still need cleanup.
    public var isActive: Bool
    public var interfaceName: String?
    public var exitCount: Int
    public var detail: String
    /// Internal loopback listener used by the bundled core; the UI does not
    /// expose it as a user-configured HTTP/SOCKS service.
    public var proxyPort: Int?
    public var label: String { phase.label }
    public init(phase: TunPhase = .idle, isActive: Bool = false, interfaceName: String? = nil,
                exitCount: Int = 0, detail: String = "尚未启动系统聚合。", proxyPort: Int? = TunConfiguration.proxyPort) {
        self.phase = phase; self.isActive = isActive; self.interfaceName = interfaceName
        self.exitCount = exitCount; self.detail = detail; self.proxyPort = proxyPort
    }
}

public struct WorkerRequest: Codable, Sendable {
    public let ownerPID: Int32
    public let settings: NetworkSettings
    public let operation: WorkerOperation
    public init(ownerPID: Int32, settings: NetworkSettings, operation: WorkerOperation = .createExits) {
        self.ownerPID = ownerPID; self.settings = settings; self.operation = operation
    }

    private enum CodingKeys: String, CodingKey { case ownerPID, settings, operation }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ownerPID = try container.decode(Int32.self, forKey: .ownerPID)
        settings = try container.decode(NetworkSettings.self, forKey: .settings)
        operation = try container.decodeIfPresent(WorkerOperation.self, forKey: .operation) ?? .createExits
    }
}

public struct ProcessStamp: Codable, Equatable, Sendable {
    public let pid: Int32
    public let userID: UInt32
    public let startedSeconds: UInt64
    public let startedMicroseconds: UInt64

    public init?(pid: Int32) {
        guard pid > 1 else { return nil }
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, size) == size,
              information.pbi_status != UInt32(SZOMB) else { return nil }
        self.pid = pid; userID = information.pbi_uid
        startedSeconds = information.pbi_start_tvsec
        startedMicroseconds = information.pbi_start_tvusec
    }

    public var isAlive: Bool { ProcessStamp(pid: pid) == self }
}
