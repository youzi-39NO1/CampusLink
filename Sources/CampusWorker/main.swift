import Darwin
import Foundation
import CampusNetwork

private enum WorkerError: LocalizedError {
    case message(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .cancelled: return "操作已取消。"
        }
    }
}

// The signal handler only writes an atomic C integer; cleanup runs on the main thread.
nonisolated(unsafe) private let signalFlag = UnsafeMutablePointer<sig_atomic_t>.allocate(capacity: 1)

private typealias Request = WorkerRequest

private struct ProcessIdentity: Equatable {
    let pid: pid_t
    let owner: uid_t
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64

    init?(_ pid: pid_t) {
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, size) == size,
              information.pbi_status != UInt32(SZOMB) else { return nil }
        self.pid = pid
        owner = information.pbi_uid
        startedSeconds = information.pbi_start_tvsec
        startedMicroseconds = information.pbi_start_tvusec
    }

    var isAlive: Bool { ProcessIdentity(pid) == self }
}

private func systemError(_ message: String) -> WorkerError {
    .message("\(message)：\(String(cString: strerror(errno)))")
}

private func canonicalPath(_ path: String) throws -> String {
    guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX),
          !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) else {
        throw WorkerError.message("路径必须是没有相对路径片段的绝对路径。")
    }
    guard let resolved = realpath(path, nil) else { throw systemError("无法解析路径") }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// All privileged session I/O is relative to a verified directory descriptor.
/// The user may replace directory entries while the worker runs; openat and
/// renameat ensure that this never redirects a privileged write through a link.
private final class SecureSession {
    let path: String
    let owner: uid_t
    let group: gid_t
    let fd: Int32
    private var ownerProcess: ProcessIdentity?

    init(path: String, owner: uid_t) throws {
        guard owner > 0, let account = getpwuid(owner) else {
            throw WorkerError.message("--uid 必须是有效的普通用户。")
        }
        let resolved = try canonicalPath(path)
        guard resolved == path, path != "/" else {
            throw WorkerError.message("会话路径必须使用真实路径，不能包含符号链接。")
        }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw systemError("无法打开会话根目录") }
        do {
            for component in path.split(separator: "/") {
                let next = openat(descriptor, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw systemError("无法安全打开会话目录") }
                close(descriptor)
                descriptor = next
            }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else { throw systemError("无法读取会话目录属性") }
            guard metadata.st_uid == owner, metadata.st_mode & 0o777 == 0o700,
                  metadata.st_mode & S_IFMT == S_IFDIR else {
                throw WorkerError.message("会话目录必须由指定普通用户拥有，且权限为 700。")
            }
            self.path = path
            self.owner = owner
            group = account.pointee.pw_gid
            fd = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit { close(fd) }

    func openRegular(_ name: String, flags: Int32 = O_RDONLY, maximumSize: Int = 65_536) throws -> Int32 {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw WorkerError.message("会话文件名无效。")
        }
        let descriptor = openat(fd, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw systemError("无法安全打开会话文件 \(name)") }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            close(descriptor)
            throw systemError("无法检查会话文件")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == owner,
              metadata.st_mode & 0o777 == 0o600, metadata.st_nlink == 1,
              metadata.st_size >= 0, metadata.st_size <= maximumSize else {
            close(descriptor)
            throw WorkerError.message("\(name) 必须是该用户拥有、权限 600、没有其他硬链接且尺寸受限的普通文件。")
        }
        return descriptor
    }

    func readRequest(consuming: Bool = false) throws -> Request {
        let descriptor = try openRegular("request.json")
        defer { close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw systemError("读取启动请求失败")
            }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 65_536 else { throw WorkerError.message("启动请求超过 64 KiB 上限。") }
        }
        // A real worker needs this request only once. It may contain LAN
        // credentials, whereas the surrounding diagnostic directory outlives
        // the session. Remove the IPC entry before validation or startup; the
        // unprivileged --validate-request path remains read-only.
        if consuming, unlinkat(fd, "request.json", 0) != 0, errno != ENOENT {
            throw systemError("无法移除已读取的私有启动请求，未启动网络会话")
        }
        do { return try JSONDecoder().decode(Request.self, from: data) }
        catch { throw WorkerError.message("request.json 格式无效或缺少必要字段。") }
    }

    func readPFCommand() throws -> PFTestCommand? {
        var metadata = stat()
        if fstatat(fd, "pf-command.json", &metadata, AT_SYMLINK_NOFOLLOW) < 0 {
            if errno == ENOENT { return nil }
            throw systemError("无法检查 PF 命令")
        }
        let descriptor = try openRegular("pf-command.json", maximumSize: 4_096)
        defer { close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw systemError("无法读取 PF 命令") }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 4_096 else { throw WorkerError.message("PF 命令超过大小限制。") }
        }
        do { return try JSONDecoder().decode(PFTestCommand.self, from: data) }
        catch { throw WorkerError.message("PF 命令格式无效。") }
    }

    func makeLog() throws -> WorkerLog {
        var descriptor = openat(fd, "worker.log", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor < 0, errno == EEXIST {
            descriptor = try openRegular("worker.log", flags: O_WRONLY | O_APPEND, maximumSize: 64 * 1_024 * 1_024)
        } else if descriptor >= 0 {
            guard fchown(descriptor, owner, group) == 0, fchmod(descriptor, 0o600) == 0 else {
                close(descriptor)
                throw systemError("无法设置日志权限")
            }
        }
        guard descriptor >= 0 else { throw systemError("无法创建工作日志") }
        guard fcntl(descriptor, F_SETFL, O_APPEND) >= 0 else {
            close(descriptor)
            throw systemError("无法初始化工作日志")
        }
        return WorkerLog(fd: descriptor)
    }

    func writeEvent(_ phase: ConnectionPhase, _ message: String, warnings: [String] = [], exits: [ExitSnapshot] = [], pfTest: PFTestSnapshot? = nil,
                    discovery: AddressDiscoveryResult? = nil, tun: TunSnapshot? = nil, lanProxy: LANProxySnapshot? = nil) throws {
        let data = try JSONEncoder().encode(WorkerEvent(phase: phase, message: message, pid: Int(getpid()), cleanupWarnings: warnings, exits: exits, pfTest: pfTest,
                                                      discovery: discovery, tun: tun, lanProxy: lanProxy))
        let temporaryName = ".event-\(UUID().uuidString).json"
        let descriptor = openat(fd, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw systemError("无法创建状态文件") }
        defer {
            close(descriptor)
            unlinkat(fd, temporaryName, 0)
        }
        guard fchown(descriptor, owner, group) == 0, fchmod(descriptor, 0o600) == 0 else {
            throw systemError("无法设置状态文件权限")
        }
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress!.advanced(by: written), raw.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw systemError("写入运行状态失败") }
                written += count
            }
        }
        guard renameat(fd, temporaryName, fd, "event.json") == 0 else { throw systemError("更新运行状态失败") }
    }

    func stopRequested() -> Bool {
        if signalFlag.pointee != 0 { return true }
        if let ownerProcess, !ownerProcess.isAlive { return true }
        var metadata = stat()
        let result = fstatat(fd, "stop", &metadata, AT_SYMLINK_NOFOLLOW)
        if result < 0 { return errno != ENOENT }
        // Any entry means stop. No data is read and no link is followed.
        return true
    }

    /// A dead owner or a termination signal cannot keep the worker alive while
    /// waiting for user-visible cleanup.  Keep the same conservative PF
    /// cleanup path, but give it a bounded window before the process exits and
    /// leaves the root recovery record in place.
    func requiresBoundedStop() -> Bool {
        signalFlag.pointee != 0 || (ownerProcess != nil && ownerProcess?.isAlive == false)
    }

    func monitorOwnerProcess(_ pid: pid_t) throws {
        guard let identity = ProcessIdentity(pid), identity.owner == owner else {
            throw WorkerError.message("启动界面进程已退出，或不属于当前普通用户。")
        }
        ownerProcess = identity
    }

}

private final class WorkerLog {
    private let fd: Int32
    init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    func write(_ message: String) {
        // Never log configuration content. Redact credential-shaped fields if an
        // system tool includes one in a diagnostic line.
        let redacted = message.replacingOccurrences(
            of: "(?i)(password|uuid|token|secret|authorization|private-key|public-key)([\\\"'\\s]*[:=][\\\"'\\s]*)[^\\s,}\\\"']+",
            with: "$1$2[已隐藏]", options: .regularExpression)
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(redacted)\n"
        let data = Data(line.utf8)
        data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return }
                written += count
            }
        }
    }
}

private struct ValidatedRequest {
    let request: Request
    let subnet: String?

    init(_ request: Request) throws {
        guard request.ownerPID > 1 else {
            throw WorkerError.message("启动请求必须包含有效的界面进程 ownerPID。")
        }
        self.request = request
        switch request.operation {
        case .createExits:
            try NetworkValidation.validate(settings: request.settings)
            subnet = try NetworkValidation.subnet(settings: request.settings)
        case .startAggregation, .startLANProxy:
            try NetworkValidation.validate(settings: request.settings)
            guard request.settings.exits.contains(where: { $0.isEnabled && $0.addressMode == .manual && !$0.address.isEmpty }) else {
                throw WorkerError.message("系统聚合或局域网代理需要至少一个已填写 IPv4 的启用出口；请先在 IP 配置页点击自动配置或手动填写地址。")
            }
            guard !request.settings.exits.contains(where: { $0.isEnabled && $0.addressMode == .automatic }) else {
                throw WorkerError.message("系统聚合和局域网代理不在启动时隐式探测地址，请先完成自动配置 IP 并保存。")
            }
            if request.operation == .startLANProxy { try request.settings.lanProxy.validate() }
            subnet = try NetworkValidation.subnet(settings: request.settings)
        case .discoverAddresses:
            _ = try NetworkValidation.addressDiscoveryCandidates(settings: request.settings)
            subnet = nil
        }
    }
}

/// A child process with a dedicated process group and bounded, drained output.
/// No shell is used; only fixed system networking tools are executed.
private final class ChildProcess {
    let pid: pid_t
    private let outputFD: Int32
    private let log: WorkerLog
    private let captureOutput: Bool
    private let logsOutput: Bool
    private var pending = Data()
    private(set) var output = Data()
    private(set) var outputTruncated = false
    private(set) var exitCode: Int32?
    private var descendants: [pid_t: ProcessIdentity] = [:]

    init(executable: String, arguments: [String], log: WorkerLog, captureOutput: Bool = false, logsOutput: Bool = true) throws {
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { throw systemError("无法创建子进程输出管道") }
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
        let argumentStorage = ([executable] + arguments).map { strdup($0) }
        let environment: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "HOME=/var/root"]
        let environmentStorage = environment.map { strdup($0) }
        defer {
            argumentStorage.forEach { free($0) }
            environmentStorage.forEach { free($0) }
        }
        var argumentsC = argumentStorage + [nil]
        var environmentC = environmentStorage + [nil]
        var child: pid_t = 0
        let result = posix_spawn(&child, executable, &actions, &attributes, &argumentsC, &environmentC)
        guard result == 0 else {
            close(descriptors[0])
            throw WorkerError.message("无法启动子进程：\(String(cString: strerror(result)))")
        }
        _ = fcntl(descriptors[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(descriptors[0], F_SETFD, FD_CLOEXEC)
        pid = child
        outputFD = descriptors[0]
        self.log = log
        self.captureOutput = captureOutput
        self.logsOutput = logsOutput
    }

    deinit { close(outputFD) }

    @discardableResult func poll() -> Int32? {
        drain()
        if exitCode != nil { return exitCode }
        observeDescendants(of: pid)
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            let signal = status & 0x7f
            exitCode = signal == 0 ? (status >> 8) & 0xff : 128 + signal
            drain()
            if !pending.isEmpty { log.write(String(decoding: pending, as: UTF8.self)); pending.removeAll() }
        } else if result < 0, errno == ECHILD {
            exitCode = 255
        }
        return exitCode
    }

    func stop() -> String? {
        _ = poll()
        guard exitCode == nil || descendants.values.contains(where: \.isAlive) else { return nil }
        // Remember descendants even if a tool creates another process group,
        // with birth times so escalation cannot accidentally signal a reused PID.
        descendants.values.filter(\.isAlive).forEach { kill($0.pid, SIGTERM) }
        if exitCode == nil { kill(-pid, SIGTERM); kill(pid, SIGTERM) }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while isStillRunning(), ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if isStillRunning() {
            descendants.values.filter(\.isAlive).forEach { kill($0.pid, SIGKILL) }
            if exitCode == nil { kill(-pid, SIGKILL); kill(pid, SIGKILL) }
            let killDeadline = ProcessInfo.processInfo.systemUptime + 3
            while isStillRunning(), ProcessInfo.processInfo.systemUptime < killDeadline { Thread.sleep(forTimeInterval: 0.05) }
        }
        return isStillRunning() ? "未能确认网络命令子进程已退出（PID \(pid)），请检查日志。" : nil
    }

    private func isStillRunning() -> Bool {
        _ = poll()
        return exitCode == nil || descendants.values.contains(where: \.isAlive)
    }

    private func observeDescendants(of parent: pid_t, depth: Int = 0) {
        guard depth < 8 else { return }
        var children = [pid_t](repeating: 0, count: 256)
        let bytes = children.withUnsafeMutableBytes {
            proc_listchildpids(parent, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return }
        for child in children.prefix(min(Int(bytes) / MemoryLayout<pid_t>.size, children.count)) where child > 1 {
            if let identity = ProcessIdentity(child) {
                descendants[child] = identity
                observeDescendants(of: child, depth: depth + 1)
            }
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 8_192)
        for _ in 0..<128 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(outputFD, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            let chunk = buffer.prefix(count)
            if captureOutput {
                let remaining = 2 * 1_024 * 1_024 - output.count
                if chunk.count > remaining { outputTruncated = true }
                output.append(contentsOf: chunk.prefix(remaining))
            }
            guard logsOutput else { continue }
            pending.append(contentsOf: chunk)
            while let newline = pending.firstIndex(of: 10) {
                log.write(String(decoding: pending[..<newline], as: UTF8.self))
                pending.removeSubrange(...newline)
            }
            if pending.count > 65_536 {
                log.write(String(decoding: pending.prefix(65_536), as: UTF8.self) + " [超长日志已截断]")
                pending.removeAll(keepingCapacity: true)
            }
        }
    }
}

private final class Worker {
    private struct OwnedRoute {
        let interface: String
        let deletion: [String]
    }

    private let session: SecureSession
    private let validated: ValidatedRequest
    private let log: WorkerLog
    private var bridge = CampusConstants.bridgeName
    // Remember interface indices as well as names, so cleanup cannot knowingly
    // operate on an interface another process has recreated under the same name.
    private var created: [String] = []
    private var interfaceIndices: [String: UInt32] = [:]
    private var members: [String] = []
    private var routeDeletions: [OwnedRoute] = []
    private var resolvedAddresses: [Int: String] = [:]
    private var statuses: [Int: ExitStatus] = [:]
    private var details: [Int: String] = [:]
    private var cleanupWarnings: [String] = []
    private var phase: ConnectionPhase = .checking
    private var progressMessage = "正在检查网络环境。"
    private var lastEventAt: TimeInterval = -.infinity
    private var eventWriteFailure: Error?
    private var isCleaning = false
    private var lastPFCommandID: UUID?
    private var lastPFCommandReadError: String?
    private var lastPFRouteCheck: TimeInterval = -.infinity
    // Shared by run() and cleanup() so an owner-death/signal cleanup cannot
    // silently start a second full 35-second PF wait after run() returns.
    private var forcedStopDeadline: TimeInterval?
    private lazy var tun = TUNLifecycle(run: { [unowned self] path, arguments, quiet in
        try self.command(path, arguments, allowCancellation: false, quiet: quiet)
    }, log: { [unowned self] message in self.log.write(message) }, shouldStop: { [unowned self] in
        self.session.stopRequested()
    }, progress: { [unowned self] in
        try? self.heartbeat()
    })
    private lazy var pf = PFTestLifecycle(run: { [unowned self] arguments in
        try self.command("/sbin/pfctl", arguments, allowCancellation: false)
    }, log: { [unowned self] message in self.log.write(message) })
    var pfSnapshot: PFTestSnapshot { pf.snapshot }
    var tunSnapshot: TunSnapshot { tun.snapshot }
    var lanProxySnapshot: LANProxySnapshot { tun.lanProxySnapshot }

    private var settings: NetworkSettings { validated.request.settings }
    private var enabledExits: [ExitConfiguration] { settings.exits.filter(\.isEnabled) }
    private var isAggregation: Bool { validated.request.operation == .startAggregation }
    private var isLANProxy: Bool { validated.request.operation == .startLANProxy }
    private var usesCore: Bool { isAggregation || isLANProxy }

    init(session: SecureSession, settings: ValidatedRequest, log: WorkerLog) {
        self.session = session
        validated = settings
        self.log = log
        for item in settings.request.settings.exits {
            statuses[item.index] = item.isEnabled ? .pending : .disabled
            details[item.index] = item.isEnabled ? "等待创建虚拟接口。" : "此出口未启用。"
        }
    }

    func run() throws {
        try checkStop()
        if usesCore {
            // All read-only checks, including core availability and competing
            // routes, happen before creating a bridge or feth pair.
            try publish(.checking, isLANProxy ? "正在检查局域网代理条件；尚未创建虚拟出口。" : "正在检查系统接管条件；尚未创建虚拟出口。")
            try tun.preflight(physicalInterface: settings.physicalInterface, lanProxy: isLANProxy ? settings.lanProxy : nil)
            try heartbeat(force: true)
        }
        let localAddresses = try InterfaceReader.ipv4Addresses()
        let reused = enabledExits.filter { $0.addressMode == .manual && localAddresses.contains($0.address) }
        guard reused.isEmpty else {
            throw WorkerError.message("手动地址已被本机其他接口使用：\(reused.map(\.address).joined(separator: ", "))。请为虚拟出口选择独立地址。")
        }
        // Reject an impossible address plan before creating any interfaces.
        _ = try NetworkValidation.automaticCandidates(settings: settings, excluding: localAddresses)
        let existing = try command("/sbin/ifconfig", ["-l"]).split(whereSeparator: \.isWhitespace).map(String.init)
        let existingSet = Set(existing)
        guard let selectedBridge = CampusConstants.bridgeNameCandidates.first(where: { !existingSet.contains($0) }) else {
            throw WorkerError.message("没有可用的专用网桥名称（bridge100–bridge199 均已存在），本次不会接管或删除已有接口。")
        }
        bridge = selectedBridge
        let exitNames = enabledExits.flatMap { [$0.interfaceName, $0.peerName] }
        let collisions = exitNames.filter(existingSet.contains)
        guard collisions.isEmpty else {
            throw WorkerError.message("专用虚拟接口已存在：\(collisions.joined(separator: ", "))。本次不会接管或删除已有接口，请先停止其他运行实例。")
        }
        let physical = try command("/sbin/ifconfig", [settings.physicalInterface])
        guard physical.contains("status: active"), physical.contains("ether ") else {
            throw WorkerError.message("所选有线网卡未连接或不提供以太网接口。")
        }
        let allInterfaces = try command("/sbin/ifconfig", ["-a"])
        guard !allInterfaces.split(separator: "\n").contains(where: {
            let words = $0.split(whereSeparator: \.isWhitespace)
            return words.count >= 2 && words[0] == "member:" && words[1] == settings.physicalInterface
        }) else {
            throw WorkerError.message("所选物理网卡已经属于其他网桥。")
        }
        log.write("本次选择专用网桥 \(bridge)。")
        try publish(.starting, "正在创建启用的虚拟出口；地址使用已保存的 IPv4 配置。")
        try create(bridge)
        // A new macOS bridge defaults to 100 learned MAC addresses. Expand
        // only this session's bridge before attaching up to 128 exit peers.
        if settings.aggregationMode == .aggressive {
            _ = try command("/sbin/ifconfig", [bridge, "maxaddr", "512"])
        }
        _ = try command("/sbin/ifconfig", [bridge, "addm", settings.physicalInterface])
        members.append(settings.physicalInterface)
        _ = try command("/sbin/ifconfig", [bridge, "up"])

        for item in enabledExits {
            try checkStop()
            statuses[item.index] = .creating
            details[item.index] = "正在创建接口与桥接链路。"
            try heartbeat(force: true)
            do {
                try create(item.interfaceName)
                try create(item.peerName)
                _ = try command("/sbin/ifconfig", [item.interfaceName, "peer", item.peerName])
                _ = try command("/sbin/ifconfig", [item.interfaceName, "up"])
                _ = try command("/sbin/ifconfig", [item.peerName, "up"])
                _ = try command("/sbin/ifconfig", [bridge, "addm", item.peerName])
                members.append(item.peerName)
                let needsAddress = item.addressMode == .automatic || !item.address.isEmpty
                statuses[item.index] = needsAddress ? .checking : .unconfigured
                details[item.index] = item.addressMode == .automatic
                    ? "接口已创建，正在自动探测同一子网中的可用 IPv4。"
                    : (needsAddress ? "接口已创建，等待真实 ARP 冲突探测。" : "虚拟接口已创建，尚未配置 IPv4。")
            } catch WorkerError.cancelled {
                throw WorkerError.cancelled
            } catch {
                try checkStop()
                statuses[item.index] = .failed
                details[item.index] = error.localizedDescription
                log.write("出口 \(item.index + 1) 创建失败：\(error.localizedDescription)")
                cleanupExit(item)
            }
        }
        try resolveAddresses()
        try configureResolvedExits()
        try checkStop()
        guard enabledExits.contains(where: { statuses[$0.index] == .ready || statuses[$0.index] == .unconfigured }) else {
            throw WorkerError.message("没有可继续运行的虚拟出口，请检查各出口的错误信息。")
        }
        if usesCore {
            let ready = snapshots().filter { $0.status == .ready && $0.isUp == true && $0.address != nil }
            guard !ready.isEmpty else {
                throw WorkerError.message("系统聚合或局域网代理至少需要一个已配置且仍在线的 IPv4 出口；请检查地址和接口状态。")
            }
            let pool = ready.compactMap { snapshot -> FlowExit? in
                guard let address = snapshot.address else { return nil }
                return FlowExit(interfaceName: snapshot.interfaceName, address: address)
            }
            try tun.start(exits: pool, physicalInterface: settings.physicalInterface,
                         netmask: settings.netmask, gateway: settings.gateway,
                         aggregationMode: settings.aggregationMode, lanProxy: isLANProxy ? settings.lanProxy : nil)
            try heartbeat(force: true)
        }
        try publish(.running, runningMessage())
        log.write(isLANProxy ? "虚拟出口创建完成，局域网 HTTP / SOCKS5 TCP 代理已开启；未接管本机系统流量。" : isAggregation
                  ? "虚拟出口创建完成，mihomo 已接管 IPv4 TCP/UDP；IPv6 保持系统路径。"
                  : "虚拟出口创建完成。地址使用已保存的 IPv4 配置；未启动系统自动分流或代理核心。")
        while true {
            if session.stopRequested() {
                if session.requiresBoundedStop(), forcedStopDeadline == nil {
                    forcedStopDeadline = ProcessInfo.processInfo.systemUptime + 35
                    log.write("启动界面已退出或工作进程收到终止信号；PF 清理最多等待 35 秒，未完成时保留恢复记录。")
                }
                if usesCore, tun.hasResources {
                    phase = .stopping
                    progressMessage = isLANProxy ? "正在关闭局域网代理；确认核心停止后才清理虚拟出口。" : "正在撤销系统 IPv4 接管；确认路由恢复后才清理虚拟出口。"
                    let warnings = tun.stop()
                    for warning in warnings where !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
                    if tun.hasResources {
                        progressMessage = tun.cleanupBlockingMessage
                        try? heartbeat(force: true)
                        Thread.sleep(forTimeInterval: 0.5)
                        continue
                    }
                }
                if pf.hasResources {
                    phase = .stopping
                    progressMessage = "正在撤销 PF 实验，等待测试连接结束后清理出口。请关闭到测试目标的连接。"
                    if !pf.isStopping { pf.requestStop() }
                    pf.poll()
                    if !pf.hasResources { break }
                    if let deadline = forcedStopDeadline,
                       ProcessInfo.processInfo.systemUptime >= deadline {
                        log.write("PF 清理在有界等待内未完成；保留恢复记录和网络资源，结束工作进程。")
                        break
                    }
                } else { break }
            } else {
                try processPFCommand()
                pf.poll()
                // Route and exit checks keep their normal cadence even when
                // low-power mode publishes UI statistics less frequently.
                let current = (usesCore || pf.snapshot.phase == .running)
                    ? snapshots(includeStatistics: false) : []
                if usesCore {
                    try tun.poll(exits: current)
                }
                if pf.snapshot.phase == .running {
                    let invalid = pf.snapshot.exits.contains { exit in
                        !current.contains { $0.interfaceName == exit.interfaceName && $0.status == .ready && $0.address == exit.address }
                    }
                    if invalid { log.write("PF 实验出口失效，正在撤销规则。"); pf.requestStop() }
                    let now = ProcessInfo.processInfo.systemUptime
                    if !invalid, now - lastPFRouteCheck >= 3, let configuration = pf.configuration {
                        lastPFRouteCheck = now
                        do {
                            let currentRoute = try command("/sbin/route", ["-n", "get", configuration.targetAddress])
                            let interface = try PFTestInspection.routeInterface(output: currentRoute)
                            guard interface == configuration.originalInterface,
                                  InterfaceReader.read(name: interface)?.address == configuration.originalAddress else {
                                throw WorkerError.message("测试目标的出接口或原源地址已变化。")
                            }
                        } catch {
                            log.write("测试路由检查失败，撤销 PF 实验：\(error.localizedDescription)")
                            pf.requestStop()
                        }
                    }
                }
            }
            try heartbeat()
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func processPFCommand() throws {
        let request: PFTestCommand
        do {
            guard let pending = try session.readPFCommand(), pending.id != lastPFCommandID else { return }
            request = pending
        } catch {
            if lastPFCommandReadError != error.localizedDescription {
                log.write("拒绝 PF 命令：\(error.localizedDescription)")
                lastPFCommandReadError = error.localizedDescription
            }
            return
        }
        lastPFCommandID = request.id
        lastPFCommandReadError = nil
        if usesCore {
            pf.reject("系统聚合或局域网代理运行期间不允许启动 PF 验证。", commandID: request.id)
            try heartbeat(force: true)
            return
        }
        if request.action == .stop { pf.requestStop(commandID: request.id); try heartbeat(force: true); return }
        guard !pf.hasResources else {
            pf.reject("PF 验证仍在运行或清理，请先停止。", commandID: request.id)
            pf.requestStop(commandID: request.id)
            try heartbeat(force: true)
            return
        }
        do {
            guard let target = request.targetAddress else { throw WorkerError.message("PF 验证缺少目标 IPv4。") }
            _ = try NetworkValidation.unicast(target)
            let pair = Array(snapshots().filter { $0.status == .ready }.prefix(2))
            guard pair.count == 2 else { throw WorkerError.message("PF 验证至少需要两个实际已配置的出口。") }
            for item in pair {
                guard owns(item.interfaceName), let address = item.address, address == resolvedAddresses[item.index] else {
                    throw WorkerError.message("PF 验证出口已被替换或地址已变化。")
                }
            }
            let route = try command("/sbin/route", ["-n", "get", target])
            let originalInterface = try PFTestInspection.routeInterface(output: route)
            guard let source = InterfaceReader.read(name: originalInterface), source.isUp, let sourceAddress = source.address else {
                throw WorkerError.message("无法确定测试目标当前路由的 IPv4 源地址。")
            }
            let sourceAddresses = try InterfaceReader.ipv4Addresses(on: originalInterface)
            guard sourceAddresses == Set([sourceAddress]) else {
                throw WorkerError.message("测试目标的原出站网卡有多个 IPv4 地址，无法无歧义确定本次源地址；请先停用别名地址或选择单地址接口。")
            }
            if let netmask = source.netmask {
                let sourceIP = try NetworkValidation.ipv4(sourceAddress)
                let sourceMask = try NetworkValidation.ipv4(netmask)
                let destination = try NetworkValidation.ipv4(target)
                guard destination != sourceIP & sourceMask, destination != ((sourceIP & sourceMask) | ~sourceMask) else {
                    throw WorkerError.message("PF 验证目标不能是原出站网卡子网的网络或广播地址。")
                }
            }
            let candidates = pair.map { FlowExit(interfaceName: $0.interfaceName, address: $0.address!) }
            let plan = try PFTestPlan(configuration: PFTestConfiguration(targetAddress: target,
                originalInterface: originalInterface, originalAddress: sourceAddress, netmask: settings.netmask,
                gateway: settings.gateway, exits: candidates), localAddresses: InterfaceReader.ipv4Addresses())
            let connections = try command("/usr/sbin/netstat", ["-an", "-f", "inet", "-p", "tcp"])
            guard !PFTestInspection.hasTCPConnections(output: connections, target: target) else {
                throw WorkerError.message("测试目标已有 TCP 连接，请关闭这些连接或选择独立测试服务器后重试。")
            }
            let states = try command("/sbin/pfctl", ["-s", "states"])
            guard !PFTestInspection.containsAddress(in: states, address: target) else {
                throw WorkerError.message("PF 已有该目标的状态，请等待其结束或选择独立测试服务器。")
            }
            try checkStop()
            pf.setNetworkRecovery(networkRecoveryRecord())
            try pf.start(plan, commandID: request.id)
        } catch {
            if pf.hasResources { pf.requestStop(commandID: request.id) }
            pf.reject("双出口验证未能启动：\(error.localizedDescription)", commandID: request.id)
        }
        try heartbeat(force: true)
    }

    private func networkRecoveryRecord() -> [String: Any] {
        ["bridge": bridge, "physicalInterface": settings.physicalInterface, "members": members,
         "interfaces": interfaceIndices.mapValues { Int($0) },
         "routeDeletions": routeDeletions.map { ["interface": $0.interface, "arguments": $0.deletion] as [String: Any] }]
    }

    private func resolveAddresses() throws {
        resolvedAddresses.removeAll()
        let localAddresses = try InterfaceReader.ipv4Addresses()
        let manual = enabledExits.filter { $0.addressMode == .manual && !$0.address.isEmpty && statuses[$0.index] == .checking }
        for item in manual {
            if localAddresses.contains(item.address) {
                statuses[item.index] = .conflict
                details[item.index] = "此 IPv4 已被本机其他接口使用，未重复分配。"
                cleanupExit(item)
            } else {
                resolvedAddresses[item.index] = item.address
            }
        }

        let automatic = enabledExits.filter { $0.addressMode == .automatic && statuses[$0.index] == .checking }
        guard !automatic.isEmpty else { return }
        guard let probeInterface = automatic.first?.interfaceName, owns(probeInterface) else {
            for item in automatic {
                statuses[item.index] = .failed
                details[item.index] = "自动探测没有可用的以太网出口。"
                cleanupExit(item)
            }
            return
        }
        let candidates: [String]
        do { candidates = try NetworkValidation.automaticCandidates(settings: settings, excluding: localAddresses) }
        catch {
            for item in automatic {
                statuses[item.index] = .failed
                details[item.index] = error.localizedDescription
                cleanupExit(item)
            }
            return
        }
        var eventFailure: Error?
        do {
            log.write("正在自动探测 \(candidates.count) 个同子网 IPv4 候选地址。")
            let result = try ARPProbe.runFast(interface: probeInterface, targets: candidates, shouldStop: {
                do { try self.heartbeat() }
                catch { eventFailure = error; return true }
                return self.session.stopRequested()
            })
            log.write("ARP 自动探测\(result.statistics.summary)。")
            let conflicts = Set(result.conflicts.map(\.address))
            let available = candidates.filter { !conflicts.contains($0) }
            guard available.count >= automatic.count else {
                throw WorkerError.message("自动探测只找到 \(available.count) 个未发现冲突的地址，需要 \(automatic.count) 个；ARP 无回应不代表上游一定允许使用。")
            }
            for (item, address) in zip(automatic, available) {
                resolvedAddresses[item.index] = address
                details[item.index] = "自动探测选择 \(address)，等待最终冲突复核。"
            }
            log.write("自动探测找到 \(available.count) 个未发现冲突的地址；地址是否获上游允许仍需实际验证。")
        } catch ARPProbeError.cancelled {
            if let eventFailure { throw eventFailure }
            throw WorkerError.cancelled
        } catch {
            log.write("ARP 自动探测失败：\(error.localizedDescription)")
            for item in automatic {
                statuses[item.index] = .failed
                details[item.index] = "自动探测失败：\(error.localizedDescription)"
                cleanupExit(item)
            }
        }
    }

    private func configureResolvedExits() throws {
        let targets = enabledExits.filter { statuses[$0.index] == .checking && resolvedAddresses[$0.index] != nil }
        guard let first = targets.first else { return }
        var eventFailure: Error?
        let probe: ARPProbeResult
        do {
            log.write("正在执行真实 ARP 冲突探测。")
            probe = try ARPProbe.run(interface: first.interfaceName, targets: targets.compactMap { resolvedAddresses[$0.index] }, shouldStop: {
                do { try self.heartbeat() }
                catch { eventFailure = error; return true }
                return self.session.stopRequested()
            })
        } catch ARPProbeError.cancelled {
            if let eventFailure { throw eventFailure }
            throw WorkerError.cancelled
        } catch {
            log.write("ARP 冲突探测失败：\(error.localizedDescription)")
            for item in targets {
                statuses[item.index] = .failed
                details[item.index] = "无法完成 ARP 冲突检测，未配置地址：\(error.localizedDescription)"
                cleanupExit(item)
            }
            log.write("ARP 探测失败；所有待分配的地址均未启用。")
            return
        }
        log.write("ARP 探测\(probe.statistics.summary)；未观察到冲突不代表地址已被保留或获准使用。")
        let conflicts = Set(probe.conflicts.map(\.address))
        for item in targets {
            try checkStop()
            guard let address = resolvedAddresses[item.index] else {
                statuses[item.index] = .failed
                details[item.index] = "未能确定出口 IPv4 地址。"
                cleanupExit(item)
                continue
            }
            if conflicts.contains(address) {
                statuses[item.index] = .conflict
                details[item.index] = "检测到 ARP 地址声明或竞争探测，未分配 \(address)。"
                cleanupExit(item)
                continue
            }
            do {
                guard let subnet = validated.subnet else { throw WorkerError.message("地址配置缺少有效子网。") }
                guard owns(item.interfaceName) else { throw WorkerError.message("虚拟接口已被其他进程替换或移除。") }
                _ = try command("/sbin/ifconfig", [item.interfaceName, "inet", address, "netmask", settings.netmask])
                _ = try command("/sbin/route", ["-n", "add", "-net", "-ifscope", item.interfaceName, subnet, "-interface", item.interfaceName, "-cloning"])
                routeDeletions.append(OwnedRoute(interface: item.interfaceName, deletion: ["-n", "delete", "-net", "-ifscope", item.interfaceName, subnet, "-interface", item.interfaceName]))
                _ = try command("/sbin/route", ["-n", "add", "default", "-ifscope", item.interfaceName, settings.gateway])
                routeDeletions.append(OwnedRoute(interface: item.interfaceName, deletion: ["-n", "delete", "default", "-ifscope", item.interfaceName, settings.gateway]))
                guard let observed = InterfaceReader.read(name: item.interfaceName), observed.address == address, observed.isUp else {
                    throw WorkerError.message("配置后未能读回预期的 IPv4 地址或接口未启用。")
                }
                statuses[item.index] = .ready
                details[item.index] = item.addressMode == .automatic
                    ? "自动探测选择的 IPv4 已配置；尚未进行联网验证。"
                    : "静态 IPv4 和接口作用域路由已配置；尚未进行联网验证。"
            } catch WorkerError.cancelled {
                throw WorkerError.cancelled
            } catch {
                try checkStop()
                statuses[item.index] = .failed
                details[item.index] = error.localizedDescription
                log.write("出口 \(item.index + 1) 配置失败：\(error.localizedDescription)")
                cleanupExit(item)
            }
            try heartbeat(force: true)
        }
    }

    func cleanup() -> [String] {
        isCleaning = true
        phase = .stopping
        if usesCore {
            let warnings = tun.stop()
            for warning in warnings where !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
            if tun.hasResources {
                warn(tun.cleanupBlockingMessage)
                return cleanupWarnings
            }
        }
        if pf.hasResources {
            pf.requestStop()
            let deadline = forcedStopDeadline ?? (ProcessInfo.processInfo.systemUptime + 35)
            while pf.hasResources, ProcessInfo.processInfo.systemUptime < deadline {
                pf.poll(); try? heartbeat(); Thread.sleep(forTimeInterval: 0.1)
            }
            if pf.hasResources { warn(pf.recoveryMessage); return cleanupWarnings }
        }
        let hadOwnedResources = !created.isEmpty || !interfaceIndices.isEmpty || !members.isEmpty || !routeDeletions.isEmpty
        progressMessage = hadOwnedResources
            ? "正在清理本次创建的接口与作用域路由。"
            : "本次未创建网络资源，无需清理。"
        log.write(progressMessage)
        guard hadOwnedResources else { return cleanupWarnings }
        for item in enabledExits.reversed() { cleanupExit(item) }
        if owns(bridge) {
            for member in members.reversed() {
                clean("/sbin/ifconfig", [bridge, "deletem", member])
            }
            members.removeAll()
            destroy(bridge)
        } else if interfaceIndices[bridge] != nil {
            warn("本次网桥已被移除或替换，未清理同名网桥或其成员。")
        }
        for name in created.reversed() { destroy(name) }
        for item in enabledExits where statuses[item.index] != .failed && statuses[item.index] != .conflict {
            if owns(item.interfaceName) || owns(item.peerName) {
                statuses[item.index] = .failed
                details[item.index] = "部分接口清理未完成，请检查清理警告。"
            } else {
                statuses[item.index] = .stopped
                details[item.index] = "本次虚拟出口已停止。"
            }
        }
        log.write(cleanupWarnings.isEmpty ? "本次创建的网络资源已清理。" : "清理存在警告，请检查日志。")
        return cleanupWarnings
    }

    func snapshots(includeStatistics: Bool = true) -> [ExitSnapshot] {
        let ownedNames = Set(settings.exits.map(\.interfaceName).filter(owns))
        let observations = InterfaceReader.read(names: ownedNames, includeStatistics: includeStatistics)
        return settings.exits.map { item in
            // Never present observations from pre-existing or replacement interfaces
            // as though this session created and owns them.
            let observation = owns(item.interfaceName) ? observations[item.interfaceName] : nil
            if !isCleaning, statuses[item.index] == .ready,
               resolvedAddresses[item.index] == nil || observation?.address != resolvedAddresses[item.index]
                || observation?.netmask != settings.netmask || observation?.isUp != true {
                statuses[item.index] = .failed
                details[item.index] = "已配置的接口被移除、停用或地址发生变化；此出口不再可用。"
            } else if !isCleaning, statuses[item.index] == .unconfigured, observation?.isUp != true {
                statuses[item.index] = .failed
                details[item.index] = "未配置地址的接口被移除或停用。"
            }
            return ExitSnapshot(index: item.index, status: statuses[item.index] ?? .pending,
                                mac: observation?.mac, address: observation?.address, netmask: observation?.netmask,
                                gateway: statuses[item.index] == .ready ? settings.gateway : nil,
                                detail: details[item.index] ?? "", receivedBytes: observation?.receivedBytes,
                                sentBytes: observation?.sentBytes, flags: observation?.flags)
        }
    }

    private func runningMessage() -> String {
        let ready = statuses.values.filter { $0 == .ready }.count
        let unconfigured = statuses.values.filter { $0 == .unconfigured }.count
        if isLANProxy {
            return "局域网代理：\(tun.lanProxySnapshot.listenAddress ?? settings.lanProxy.listenAddress):\(tun.lanProxySnapshot.port ?? settings.lanProxy.port)，\(tun.lanProxySnapshot.exitCount) / \(ready) 个出口通过联网检查并参与新连接轮询。"
        }
        if isAggregation {
            return "已配置 \(ready) / \(enabledExits.count) 个出口，其中 \(tun.snapshot.exitCount) 个通过联网检查并参与 IPv4 TCP/UDP 分流；IPv6 保持原系统路径。"
        }
        return "已配置 \(ready) / \(enabledExits.count) 个启用出口，\(unconfigured) 个未配置地址。可停止后选择系统聚合或局域网代理。"
    }

    private func publish(_ phase: ConnectionPhase, _ message: String) throws {
        self.phase = phase
        progressMessage = message
        try heartbeat(force: true)
    }

    private func heartbeat(force: Bool = false) throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastEventAt >= settings.aggregationMode.statisticsInterval else { return }
        let exits = snapshots()
        if phase == .running { progressMessage = runningMessage() }
        try session.writeEvent(phase, progressMessage, warnings: cleanupWarnings, exits: exits, pfTest: pf.snapshot,
                               tun: isAggregation ? tun.snapshot : nil, lanProxy: isLANProxy ? tun.lanProxySnapshot : nil)
        lastEventAt = now
    }

    private func create(_ name: String) throws {
        try checkStop()
        guard if_nametoindex(name) == 0 else { throw WorkerError.message("\(name) 已存在，本次不会接管。") }
        _ = try command("/sbin/ifconfig", [name, "create"])
        // Record successful creation even if observing its index fails, so the
        // failure is reported; cleanup still refuses an unverifiable interface.
        created.append(name)
        let index = if_nametoindex(name)
        guard index != 0 else { throw WorkerError.message("创建后无法确认 \(name) 的接口标识。") }
        interfaceIndices[name] = index
    }

    private func owns(_ name: String) -> Bool {
        guard let index = interfaceIndices[name] else { return false }
        return if_nametoindex(name) == index
    }

    private func cleanupExit(_ item: ExitConfiguration) {
        let routes = routeDeletions.filter { $0.interface == item.interfaceName }
        for route in routes.reversed() {
            if owns(route.interface) {
                if clean("/sbin/route", route.deletion) {
                    routeDeletions.removeAll { $0.interface == route.interface && $0.deletion == route.deletion }
                }
            }
            else { warn("\(route.interface) 已被移除或替换，未操作同名接口的路由。") }
        }
        if members.contains(item.peerName), owns(bridge), owns(item.peerName) {
            if clean("/sbin/ifconfig", [bridge, "deletem", item.peerName]) {
                members.removeAll { $0 == item.peerName }
            }
        }
        destroy(item.interfaceName)
        destroy(item.peerName)
    }

    private func destroy(_ name: String) {
        guard created.contains(name) else { return }
        if owns(name) {
            if !clean("/sbin/ifconfig", [name, "destroy"]) { return }
        } else if if_nametoindex(name) != 0 {
            warn("\(name) 的接口标识发生变化，未删除同名接口。")
        }
        created.removeAll { $0 == name }
        interfaceIndices.removeValue(forKey: name)
    }

    private func checkStop() throws {
        if let eventWriteFailure { throw eventWriteFailure }
        if session.stopRequested() { throw WorkerError.cancelled }
    }

    @discardableResult private func command(_ path: String, _ arguments: [String], timeout: TimeInterval = 10,
                                           allowCancellation: Bool = true, quiet: Bool = false) throws -> String {
        if allowCancellation { try checkStop() }
        let displayed = path == "/sbin/pfctl" && arguments.first == "-X" ? ["-X", "[已隐藏引用]"] : arguments
        let commandName = "\(URL(fileURLWithPath: path).lastPathComponent) \(displayed.joined(separator: " "))"
        if !quiet { log.write("执行 \(commandName)") }
        let logsOutput = !quiet && !(path == "/usr/sbin/netstat" || (path == "/sbin/pfctl" && (arguments == ["-E"] || arguments == ["-s", "states"])))
        let process = try ChildProcess(executable: path, arguments: arguments, log: log, captureOutput: true, logsOutput: logsOutput)
        func failure(_ reason: String) -> WorkerError {
            if quiet {
                log.write("检查 \(commandName) 失败：\(reason)")
                let output = String(decoding: process.output.suffix(4_000), as: UTF8.self)
                if !output.isEmpty { log.write(output) }
            }
            return WorkerError.message(reason)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.poll() == nil, ProcessInfo.processInfo.systemUptime < deadline {
            if allowCancellation {
                do { try heartbeat() }
                // Let a bounded network command finish, then give its caller a
                // chance to record the resource before handling cancellation or
                // an event-write error at the next command/checkStop boundary.
                catch { eventWriteFailure = error }
            } else {
                // Status delivery must never prevent cleanup after a directory
                // becomes unwritable, but a healthy UI still receives progress.
                try? heartbeat()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let code = process.poll() else {
            let warning = process.stop()
            throw failure("\(URL(fileURLWithPath: path).lastPathComponent) 执行超时。\(warning ?? "")")
        }
        guard code == 0 else {
            throw failure("\(URL(fileURLWithPath: path).lastPathComponent) 执行失败，退出码 \(code)。请查看工作日志。")
        }
        guard !process.outputTruncated else { throw failure("系统命令输出超过检查上限，无法可靠验证状态。") }
        return String(decoding: process.output, as: UTF8.self)
    }

    @discardableResult private func clean(_ path: String, _ arguments: [String]) -> Bool {
        do { _ = try command(path, arguments, allowCancellation: false); return true }
        catch { warn("清理 \(arguments.joined(separator: " "))：\(error.localizedDescription)"); return false }
    }

    private func warn(_ message: String) {
        cleanupWarnings.append(message)
        log.write(message)
    }
}

private struct Options {
    let session: String
    let uid: uid_t
    let validateOnly: Bool

    init() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        var session: String?
        var uid: uid_t?
        var validate = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--validate-request":
                guard !validate else { throw WorkerError.message("重复的 --validate-request 参数。") }
                validate = true
                index += 1
            case "--session":
                guard session == nil, index + 1 < arguments.count else { throw WorkerError.message("--session 参数无效。") }
                session = arguments[index + 1]
                index += 2
            case "--uid":
                guard uid == nil, index + 1 < arguments.count, let value = uid_t(arguments[index + 1]), value > 0 else {
                    throw WorkerError.message("--uid 参数无效。")
                }
                uid = value
                index += 2
            default: throw WorkerError.message("用法：CampusWorker [--validate-request] --session /绝对会话路径 --uid 普通用户ID")
            }
        }
        guard let session, let uid else { throw WorkerError.message("必须提供 --session 和 --uid。") }
        self.session = session
        self.uid = uid
        validateOnly = validate
    }
}

signalFlag.initialize(to: 0)
defer { signalFlag.deinitialize(count: 1); signalFlag.deallocate() }

do {
    let options = try Options()
    guard options.validateOnly || geteuid() == 0 else {
        throw WorkerError.message("网络工作进程需要管理员授权；请从软件界面启动。")
    }
    let session = try SecureSession(path: options.session, owner: options.uid)
    if options.validateOnly {
        _ = try ValidatedRequest(session.readRequest())
        _ = try session.readPFCommand()
        print("{\"valid\":true}")
    } else {
        let log = try session.makeLog()
        signal(SIGTERM) { _ in signalFlag.pointee = 1 }
        signal(SIGINT) { _ in signalFlag.pointee = 1 }
        signal(SIGHUP) { _ in signalFlag.pointee = 1 }
        signal(SIGPIPE, SIG_IGN)
        var worker: Worker?
        var failure: String?
        var operation = WorkerOperation.createExits
        var discovery: AddressDiscoveryResult?
        do {
            try session.writeEvent(.checking, "正在验证启动配置和运行环境。")
            let request = try session.readRequest(consuming: true)
            operation = request.operation
            let settings = try ValidatedRequest(request)
            try session.monitorOwnerProcess(settings.request.ownerPID)
            switch operation {
            case .createExits:
                let instance = Worker(session: session, settings: settings, log: log)
                worker = instance
                try instance.run()
            case .startAggregation, .startLANProxy:
                let instance = Worker(session: session, settings: settings, log: log)
                worker = instance
                try instance.run()
            case .discoverAddresses:
                log.write("开始一次性 ARP 地址探测；不会创建接口、配置地址或修改路由。")
                discovery = try AddressDiscovery.run(settings: settings.request.settings,
                                                       shouldStop: { session.stopRequested() },
                                                       progress: { message in
                    try session.writeEvent(.checking, message)
                })
                if session.stopRequested() {
                    discovery = nil
                    throw WorkerError.cancelled
                }
                log.write("地址探测及三次复核已完成，等待界面核对后保存。")
            }
        } catch WorkerError.cancelled {
            log.write("用户请求停止。")
        } catch ARPProbeError.cancelled {
            log.write("ARP 探测期间收到停止请求。")
        } catch {
            if session.stopRequested() {
                log.write("收到停止请求：\(error.localizedDescription)")
            } else {
                failure = error.localizedDescription
                log.write("运行失败：\(error.localizedDescription)")
            }
        }
        if worker != nil {
            do { try session.writeEvent(.stopping, "正在清理本次创建的网络资源。", exits: worker?.snapshots() ?? [], pfTest: worker?.pfSnapshot,
                                         tun: operation == .startAggregation ? worker?.tunSnapshot : nil,
                                         lanProxy: operation == .startLANProxy ? (worker?.lanProxySnapshot ?? LANProxySnapshot()) : nil) }
            catch { log.write("无法写入停止状态：\(error.localizedDescription)") }
        }
        let warnings = worker?.cleanup() ?? []
        if let failure {
            try session.writeEvent(.failed, failure, warnings: warnings, exits: worker?.snapshots() ?? [], pfTest: worker?.pfSnapshot,
                                   tun: operation == .startAggregation ? worker?.tunSnapshot : nil,
                                   lanProxy: operation == .startLANProxy ? (worker?.lanProxySnapshot ?? LANProxySnapshot()) : nil)
            exit(EXIT_FAILURE)
        } else {
            let message: String
            switch operation {
            case .createExits:
                message = warnings.isEmpty ? "已停止，本次创建的网络资源已清理。" : "工作进程已结束，部分清理操作需要检查。"
            case .startAggregation:
                message = warnings.isEmpty ? "已停止系统聚合，本次创建的网络资源已清理。" : "系统聚合已停止，但部分清理操作需要检查。"
            case .startLANProxy:
                message = warnings.isEmpty ? "已停止局域网代理，本次创建的网络资源已清理。" : "局域网代理清理未确认，请检查恢复记录和必要网络资源。"
            case .discoverAddresses:
                message = discovery == nil ? "已取消探测，原地址配置未修改。" : "已完成地址探测，结果仅用于保存配置；尚未配置虚拟网口。"
            }
            try session.writeEvent(.stopped, message, warnings: warnings, exits: worker?.snapshots() ?? [], pfTest: worker?.pfSnapshot,
                                   discovery: discovery, tun: operation == .startAggregation ? worker?.tunSnapshot : nil,
                                   lanProxy: operation == .startLANProxy ? (worker?.lanProxySnapshot ?? LANProxySnapshot()) : nil)
        }
    }
} catch {
    fputs("启动失败：\(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}
