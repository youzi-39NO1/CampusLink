import AppKit
import CampusNetwork
import Combine
import Foundation
import UniformTypeIdentifiers

enum ExitBatchAction {
    case enable, disable, clearAddress, delete
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published var settings: NetworkSettings {
        didSet {
            persistSettings(passwordChanged: oldValue.lanProxy.password != settings.lanProxy.password)
            // Once the worker is no longer active, any event snapshots belong
            // to the previous configuration and must not survive edits.
            if !isSessionActive { exits = []; resetTraffic() }
            if oldValue.physicalInterface != settings.physicalInterface {
                physicalLink = nil
                refreshPhysicalLink(force: true)
            }
        }
    }
    @Published private(set) var interfaces: [HardwareInterface] = []
    @Published private(set) var phase: ConnectionPhase = .idle
    @Published private(set) var message = "选择有线网卡后创建虚拟出口；可手动填写 IPv4，或先点击自动配置 IP。"
    @Published private(set) var exits: [ExitSnapshot] = []
    @Published private(set) var logs = ""
    @Published private(set) var cleanupWarnings: [String] = []
    @Published private(set) var startedAt: Date?
    @Published private(set) var stopInProgress = false
    @Published private(set) var isDiscoveringAddresses = false
    @Published private(set) var discoveryMessage: String?
    @Published private(set) var portRates: [Int: PortTrafficRate] = [:]
    @Published private(set) var physicalLink: PhysicalLinkStatus?
    @Published var pfTarget = ""
    @Published private(set) var pfTest = PFTestSnapshot()
    @Published private(set) var tun = TunSnapshot()
    @Published private(set) var lanProxy = LANProxySnapshot()
    @Published private(set) var lanAddresses: [LANProxyAddress] = []
    @Published private(set) var isRefreshingLANAddresses = false
    @Published private(set) var lanAddressMessage: String?
    @Published private(set) var isLoadingLANCredentials = true
    @Published private(set) var isSavingLANCredentials = false
    @Published private(set) var lanCredentialMessage: String?
    @Published private(set) var activeOperation: WorkerOperation?
    @Published private var pendingPFCommand: PFTestCommand?
    @Published var errorMessage: String?
    @Published var selectedPage: AppPage = .overview
    @Published private(set) var selectedExitIndices: Set<Int> = []

    let routing = TransparentProxyController()
    private var routingObservation: AnyCancellable?
    private var launcher: Process?
    private var launcherHandle: FileHandle?
    private var session: URL?
    private var previousSession: URL?
    private var sessionCleanupConfirmed = false
    private var previousSessionCleanupConfirmed = false
    private var poller: Timer?
    private var lastEventData: Data?
    private var quitting = false
    private var stopRequested = false
    private var workerMayExist = false
    private var workerReportedTerminal = false
    private var workerStamp: ProcessStamp?
    private var lastWorkerPID: Int32?
    private var helperExitedAt: Date?
    private var didReplyToQuit = false
    @Published private var finishing = false
    private var activityLogs = ""
    private var workerLogs = ""
    private var workerLogBytes = Data()
    private var workerLogOffset: UInt64 = 0
    private var workerLogReadTask: Task<Void, Never>?
    private var workerLogRefreshPending = false
    private var pendingPFExits: [ExitSnapshot] = []
    private var trafficSampler = PortTrafficSampler()
    private var discoveryBaseline: NetworkSettings?
    private var discoveryResult: AddressDiscoveryResult?
    private var physicalLinkReadInProgress = false
    private var lastPhysicalLinkRefresh: TimeInterval?
    private var lastPhysicalLinkInterface: String?
    private var credentialSaveTask: Task<Void, Never>?
    private var credentialRevision = 0
    private var applyingLoadedPassword = false
    private var needsLANCredentialLoad = true

    var isWorkerActive: Bool { launcher != nil || workerMayExist }
    var isSessionActive: Bool { isWorkerActive || routing.isManagingNetwork || isPFTestActive || isDiscoveringAddresses || isLANProxyActive || tun.isActive || [.starting, .running, .stopping].contains(tun.phase) || stopInProgress || finishing }
    var canStart: Bool { !isSessionActive && !settings.physicalInterface.isEmpty }
    var isLANProxyActive: Bool { lanProxy.isActive || [.starting, .running, .stopping].contains(lanProxy.phase) }
    var isLANProxySession: Bool { activeOperation == .startLANProxy || isLANProxyActive }
    var stopActionTitle: String { isLANProxySession ? "停止局域网代理" : activeOperation == .createExits ? "停止出口" : "停止聚合" }
    var connectionStatus: String { isLANProxySession ? lanProxy.phase.label : tun.phase.label }
    var connectionDetail: String { isLANProxySession ? lanProxy.detail : tun.detail }
    var areLANCredentialsReady: Bool {
        !isLoadingLANCredentials && (!settings.lanProxy.authenticationEnabled || (!isSavingLANCredentials && lanCredentialMessage == nil))
    }
    var hasPendingLANCredentialSave: Bool { isSavingLANCredentials }
    var canStartLANProxy: Bool { canStart && areLANCredentialsReady && lanProxyConfigurationIssue == nil }
    var lanProxyConfigurationIssue: String? {
        do {
            try settings.lanProxy.validate()
            guard let address = lanAddresses.first(where: {
                $0.interfaceName == settings.lanProxy.interfaceName && $0.address == settings.lanProxy.listenAddress
            }), address.cidr != nil else {
                return "所选局域网地址不可用，请刷新地址后重新选择。"
            }
            return nil
        }
        catch { return error.localizedDescription }
    }
    var lanProxyEndpoint: String? {
        guard lanProxy.phase == .running, lanProxy.isActive,
              let address = lanProxy.listenAddress, let port = lanProxy.port else { return nil }
        return "\(address):\(port)"
    }
    var readyExits: [ExitSnapshot] { phase == .running ? exits.filter { $0.status == .ready && $0.isUp != false && $0.address != nil } : [] }
    var canEnableRouting: Bool { phase == .running && !isLANProxySession && tun.phase == .idle && !tun.isActive && !readyExits.isEmpty && routing.canStart && !isPFTestActive && !stopRequested }
    var isAggregationActive: Bool { tun.isActive || [.starting, .running, .stopping].contains(tun.phase) }
    var pfCommandPending: Bool { pendingPFCommand != nil }
    var isPFTestActive: Bool { pfTest.isActive || [.starting, .running, .stopping].contains(pfTest.phase) || pfCommandPending }
    var pfTestStatus: String {
        if let pendingPFCommand { return pendingPFCommand.action == .start ? "等待加载验证规则" : "等待撤销验证规则" }
        return pfTest.phase.label
    }
    var pfTestExits: [ExitSnapshot] {
        if !pfTest.exits.isEmpty && pfTest.isActive {
            return pfTest.exits.compactMap { exit in
                guard let configuration = settings.exits.first(where: { $0.interfaceName == exit.interfaceName }) else { return nil }
                return ExitSnapshot(index: configuration.index, status: .ready, address: exit.address)
            }
        }
        if pfCommandPending { return pendingPFExits }
        return Array(readyExits.sorted { $0.index < $1.index }.prefix(2))
    }
    var pfTargetIssue: String? {
        let target = pfTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let address = try NetworkValidation.unicast(target)
            guard target != settings.gateway, !readyExits.contains(where: { $0.address == target }) else {
                return "测试目标不能是网关或本机虚拟出口。"
            }
            if let gateway = try? NetworkValidation.ipv4(settings.gateway), let mask = try? NetworkValidation.ipv4(settings.netmask) {
                let network = gateway & mask
                if address == network || address == (network | ~mask) { return "测试目标不能是网络地址或广播地址。" }
            }
            return nil
        } catch { return error.localizedDescription }
    }
    var canStartPFTest: Bool {
        phase == .running && isWorkerActive && !isLANProxySession && tun.phase == .idle && !isAggregationActive && readyExits.count >= 2 && !routing.isManagingNetwork &&
            !isPFTestActive && !stopRequested && pfTargetIssue == nil
    }
    var canStopPFTest: Bool { isWorkerActive && isPFTestActive && !stopRequested }
    var pfTestDetail: String {
        if let pendingPFCommand {
            return pendingPFCommand.action == .start
                ? "已提交指定目标的双出口验证请求，等待网络工作进程确认。"
                : "已提交停止请求；撤销本次规则后仍需等待测试 TCP 状态自然结束，请先关闭到测试目标的连接。"
        }
        if pfTest.phase != .idle { return pfTest.detail }
        if routing.isManagingNetwork { return "请先关闭 Network Extension 分流，再启动 PF 验证。" }
        if readyExits.count < 2 { return "先创建至少两个已配置 IPv4 的出口。验证将使用按编号排序的前两个可用出口。" }
        return "填写一个可访问的目标 IPv4，再点击开始。工作进程会检查实际路由及 PF 环境，未通过检查时不会加载验证规则。"
    }
    var displayExits: [ExitSnapshot] {
        settings.exits.map { configuration in
            exits.first(where: { $0.index == configuration.index }) ?? ExitSnapshot(
                index: configuration.index, status: configuration.isEnabled ? .pending : .disabled,
                address: configuration.address.isEmpty ? nil : configuration.address,
                netmask: settings.netmask.isEmpty ? nil : settings.netmask,
                gateway: settings.gateway.isEmpty ? nil : settings.gateway,
                detail: configuration.isEnabled
                    ? "已保存配置，启动时应用；创建后显示实际 MAC 与地址。"
                    : "此出口未启用；显示已保存配置，启用并启动后应用。创建后显示实际 MAC 与地址。")
        }
    }

    var canDiscoverAddresses: Bool {
        !isSessionActive && !settings.physicalInterface.isEmpty &&
            settings.exits.contains { $0.isEnabled && $0.address.isEmpty }
    }

    var aggregatePortRates: (received: Double, sent: Double, sampledCount: Int)? {
        guard phase == .running, !isDiscoveringAddresses else { return nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        let fresh = portRates.values.filter { $0.isFresh(at: uptime) }
        guard !fresh.isEmpty else { return nil }
        return (fresh.reduce(0) { $0 + $1.receivedBytesPerSecond },
                fresh.reduce(0) { $0 + $1.sentBytesPerSecond }, fresh.count)
    }

    func setAggregationMode(_ mode: AggregationMode) {
        guard !isSessionActive, mode != settings.aggregationMode else { return }
        var updated = settings
        updated.setAggregationMode(mode)
        selectedExitIndices = []
        discoveryMessage = nil
        settings = updated
        errorMessage = nil
    }

    var areAllExitsSelected: Bool { selectedExitIndices.count == settings.exits.count }
    var canDeleteSelectedExits: Bool {
        !isSessionActive && !selectedExitIndices.isEmpty && selectedExitIndices.count < settings.exits.count
    }

    func setExitSelected(_ index: Int, isSelected: Bool) {
        guard !isSessionActive, settings.exits.contains(where: { $0.index == index }) else { return }
        if isSelected { selectedExitIndices.insert(index) }
        else { selectedExitIndices.remove(index) }
    }

    func toggleAllExitSelection() {
        guard !isSessionActive else { return }
        selectedExitIndices = areAllExitsSelected ? [] : Set(settings.exits.map(\.index))
    }

    func invertExitSelection() {
        guard !isSessionActive else { return }
        selectedExitIndices = Set(settings.exits.map(\.index)).subtracting(selectedExitIndices)
    }

    func clearExitSelection() {
        guard !isSessionActive else { return }
        selectedExitIndices = []
    }

    func applyToSelectedExits(_ action: ExitBatchAction) {
        guard !isSessionActive, !selectedExitIndices.isEmpty else { return }
        if case .delete = action { guard canDeleteSelectedExits else { return } }
        var updated = settings
        if case .delete = action {
            updated.exits.removeAll { selectedExitIndices.contains($0.index) }
            for position in updated.exits.indices { updated.exits[position].index = position }
            // IDs and interface names follow the index; never carry selection
            // over to the different exits that receive those indices.
            selectedExitIndices = []
        } else {
            for position in updated.exits.indices where selectedExitIndices.contains(updated.exits[position].index) {
                switch action {
                case .enable: updated.exits[position].isEnabled = true
                case .disable: updated.exits[position].isEnabled = false
                case .clearAddress:
                    updated.exits[position].address = ""
                    updated.exits[position].addressMode = .manual
                case .delete: break
                }
            }
        }
        // Save the complete batch once and invalidate the old run's snapshots.
        settings = updated
    }

    func portRate(for index: Int) -> PortTrafficRate? {
        guard phase == .running, !isDiscoveringAddresses,
              let rate = portRates[index], rate.isFresh(at: ProcessInfo.processInfo.systemUptime) else { return nil }
        return rate
    }

    private func resetTraffic() {
        trafficSampler.reset()
        portRates = [:]
    }

    func addExit() {
        guard !isSessionActive, settings.exits.count < settings.aggregationMode.maxExitCount else { return }
        var updated = settings
        updated.addExit()
        selectedExitIndices = []
        settings = updated
    }

    func removeExit(at index: Int) {
        guard !isSessionActive, settings.exits.count > 1,
              let position = settings.exits.firstIndex(where: { $0.index == index }) else { return }
        var updated = settings
        updated.exits.remove(at: position)
        for position in updated.exits.indices { updated.exits[position].index = position }
        selectedExitIndices = []
        settings = updated
    }

    func setAddressMode(_ mode: ExitAddressMode, for index: Int) {
        guard !isSessionActive else { return }
        guard let position = settings.exits.firstIndex(where: { $0.index == index }) else { return }
        settings.exits[position].addressMode = mode
        if mode == .automatic { settings.exits[position].address = "" }
        exits = []
    }

    private init() {
        var restored = NetworkSettings()
        if let data = UserDefaults.standard.data(forKey: "networkSettings"),
           let saved = try? JSONDecoder().decode(NetworkSettings.self, from: data),
           (1...saved.aggregationMode.maxExitCount).contains(saved.exits.count),
           saved.exits.count + saved.reservedExits.count <= CampusConstants.maxExitCount,
           saved.exits.map(\.index) == Array(0..<saved.exits.count) {
            // The configuration page now uses a one-shot discovery button.
            // Migrate active and reserved modes without discarding saved IPs;
            // restoring exits must not silently discover new addresses.
            var migrated = saved
            for index in migrated.exits.indices { migrated.exits[index].addressMode = .manual }
            for index in migrated.reservedExits.indices { migrated.reservedExits[index].addressMode = .manual }
            restored = migrated
        }
        settings = restored
        persistSettings(passwordChanged: false)
        loadLANCredentials()
        routingObservation = routing.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        refreshInterfaces()
        refreshLANAddresses()
    }

    private func persistSettings(passwordChanged: Bool) {
        if passwordChanged && !applyingLoadedPassword { scheduleLANCredentialSave() }
        var stored = settings
        stored.lanProxy.password = ""
        if let data = try? JSONEncoder().encode(stored) { UserDefaults.standard.set(data, forKey: "networkSettings") }
    }

    private func loadLANCredentials() {
        isLoadingLANCredentials = true
        lanCredentialMessage = nil
        let revision = credentialRevision
        let initialPassword = settings.lanProxy.password
        Task {
            do {
                let password = try await LANProxyCredentialsStore.loadOrCreate(initialPassword: initialPassword)
                isLoadingLANCredentials = false
                guard revision == credentialRevision else {
                    scheduleLANCredentialSave()
                    return
                }
                applyingLoadedPassword = true
                settings.lanProxy.password = password
                applyingLoadedPassword = false
                needsLANCredentialLoad = false
            } catch {
                isLoadingLANCredentials = false
                guard revision == credentialRevision else {
                    scheduleLANCredentialSave()
                    return
                }
                lanCredentialMessage = error.localizedDescription
            }
        }
    }

    private func scheduleLANCredentialSave(debounce: Bool = true) {
        credentialRevision += 1
        credentialSaveTask?.cancel()
        isSavingLANCredentials = true
        lanCredentialMessage = nil
        guard !isLoadingLANCredentials else { return }
        needsLANCredentialLoad = false
        let revision = credentialRevision
        let password = settings.lanProxy.password
        credentialSaveTask = Task {
            do {
                if debounce && !quitting { try await Task.sleep(nanoseconds: 500_000_000) }
                try Task.checkCancellation()
                try await LANProxyCredentialsStore.savePassword(password)
                guard revision == credentialRevision else { return }
                isSavingLANCredentials = false
                credentialSaveTask = nil
                replyToQuitIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                guard revision == credentialRevision else { return }
                isSavingLANCredentials = false
                credentialSaveTask = nil
                lanCredentialMessage = error.localizedDescription
                cancelPendingQuitIfNeeded()
            }
        }
    }

    func retryLANCredentials() {
        guard !isLoadingLANCredentials, !isSavingLANCredentials else { return }
        if needsLANCredentialLoad { loadLANCredentials() }
        else { scheduleLANCredentialSave() }
    }

    func refreshLANAddresses() {
        guard !isRefreshingLANAddresses else { return }
        isRefreshingLANAddresses = true
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try InterfaceReader.lanAddresses() }
            }.value
            defer { isRefreshingLANAddresses = false }
            switch result {
            case .success(let addresses):
                lanAddresses = addresses
                lanAddressMessage = addresses.isEmpty ? "尚未检测到可供局域网设备连接的本机 IPv4，请连接 Wi-Fi 或有线网络后刷新。" : nil
                if !isSessionActive, settings.lanProxy.listenAddress.isEmpty, let first = addresses.first {
                    selectLANAddress(first)
                }
            case .failure:
                lanAddresses = []
                lanAddressMessage = "无法读取本机局域网地址，请刷新后重试。"
            }
        }
    }

    func selectLANAddress(_ address: LANProxyAddress) {
        guard !isSessionActive else { return }
        settings.lanProxy.interfaceName = address.interfaceName
        settings.lanProxy.listenAddress = address.address
    }

    func copyLANProxyEndpoint() {
        guard let endpoint = lanProxyEndpoint else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint, forType: .string)
    }

    func refreshInterfaces() {
        Task {
            let found = await Task.detached { () -> [HardwareInterface] in
                let task = Process(), output = Pipe()
                task.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                task.arguments = ["-listallhardwareports"]
                task.standardOutput = output
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return [] }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                var result: [HardwareInterface] = []
                var name = ""
                for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
                    if line.hasPrefix("Hardware Port: ") { name = String(line.dropFirst(15)) }
                    if line.hasPrefix("Device: ") {
                        let device = String(line.dropFirst(8))
                        if device.range(of: "^en[0-9]+$", options: .regularExpression) != nil,
                           !name.lowercased().contains("wi-fi"), !name.lowercased().contains("airport") {
                            result.append(HardwareInterface(name: name, device: device))
                        }
                    }
                }
                return result
            }.value
            interfaces = found
            if settings.physicalInterface.isEmpty, let first = found.first { settings.physicalInterface = first.device }
            refreshPhysicalLink(force: true)
        }
    }

    private func refreshPhysicalLink(force: Bool = false) {
        let name = settings.physicalInterface
        guard !name.isEmpty else { physicalLink = nil; return }
        guard !physicalLinkReadInProgress else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard force || lastPhysicalLinkInterface != name ||
                lastPhysicalLinkRefresh.map({ uptime - $0 >= 30 }) != false else { return }
        physicalLinkReadInProgress = true
        lastPhysicalLinkInterface = name
        lastPhysicalLinkRefresh = uptime
        Task {
            let status = await Task.detached { PhysicalLinkReader.read(name: name) }.value
            physicalLinkReadInProgress = false
            guard settings.physicalInterface == name else {
                refreshPhysicalLink(force: true)
                return
            }
            physicalLink = status
        }
    }

    func start() {
        guard !isSessionActive else { return }
        launch(operation: .startAggregation)
    }

    /// Create the configured links without starting a traffic forwarding mode.
    func createExitsOnly() {
        guard !isSessionActive else { return }
        launch(operation: .createExits)
    }

    func startLANProxy() {
        guard !isSessionActive else { return }
        launch(operation: .startLANProxy)
    }

    func discoverAddresses() {
        guard canDiscoverAddresses else { return }
        do {
            _ = try NetworkValidation.addressDiscoveryCandidates(settings: settings, excluding: InterfaceReader.ipv4Addresses())
            launch(operation: .discoverAddresses)
        } catch {
            discoveryMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    func cancelAddressDiscovery() {
        guard isDiscoveringAddresses else { return }
        stop()
    }

    private func launch(operation: WorkerOperation) {
        guard !isSessionActive else { return }
        refreshPhysicalLink(force: true)
        let priorSession = session
        let priorCleanupConfirmed = sessionCleanupConfirmed
        do {
            switch operation {
            case .createExits, .startAggregation, .startLANProxy:
                try NetworkValidation.validate(settings: settings)
                if operation == .startAggregation || operation == .startLANProxy {
                    guard settings.exits.contains(where: { $0.isEnabled && !$0.address.isEmpty && $0.addressMode == .manual }) else {
                        throw NetworkError("启动前，请先为至少一个启用出口填写 IPv4，或点击自动配置 IP。")
                    }
                    guard !settings.exits.contains(where: { $0.isEnabled && $0.addressMode == .automatic }) else {
                        throw NetworkError("请先完成自动配置 IP；启动时不会隐式探测地址。")
                    }
                }
                if operation == .startLANProxy {
                    guard areLANCredentialsReady else {
                        throw NetworkError("局域网代理凭据尚未就绪，请等待读取或保存完成；失败时可在高级面板重试。")
                    }
                    try settings.lanProxy.validate()
                    _ = try settings.lanProxy.validateBinding()
                }
            case .discoverAddresses:
                _ = try NetworkValidation.addressDiscoveryCandidates(settings: settings, excluding: [])
            }
            let worker = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/CampusWorker")
            guard FileManager.default.isExecutableFile(atPath: worker.path) else { throw NetworkError("安装包缺少网络工作进程，请使用完整构建的应用。") }
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("campuslink-\(getuid())-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            session = directory
            sessionCleanupConfirmed = false
            resetWorkerLogReader()
            activityLogs = ""; workerLogs = ""; logs = ""
            if let priorSession { appendLog("上一轮诊断目录保留于 \(priorSession.path)。") }
            var requestSettings = settings
            if operation != .startLANProxy { requestSettings.lanProxy.password = "" }
            try writePrivate(JSONEncoder().encode(WorkerRequest(ownerPID: getpid(), settings: requestSettings, operation: operation)), to: directory.appendingPathComponent("request.json"))
            try writePrivate(Data(), to: directory.appendingPathComponent("worker.log"))
            let launchLog = directory.appendingPathComponent("launcher.log")
            try writePrivate(Data(), to: launchLog)
            launcherHandle = try FileHandle(forWritingTo: launchLog)
            let shell = [worker.path, "--session", directory.path, "--uid", String(getuid())].map(shellQuote).joined(separator: " ")
            let script = "do shell script \(appleScriptQuote(shell)) with administrator privileges"
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", script]
            task.standardOutput = launcherHandle
            task.standardError = launcherHandle
            task.terminationHandler = { [weak self] completed in
                let status = completed.terminationStatus
                Task { @MainActor in self?.launcherFinished(status: status) }
            }
            cleanupWarnings = []; exits = []; resetTraffic()
            isDiscoveringAddresses = operation == .discoverAddresses
            discoveryBaseline = isDiscoveringAddresses ? settings : nil
            discoveryResult = nil; discoveryMessage = nil
            pfTest = PFTestSnapshot(); pendingPFCommand = nil; pendingPFExits = []
            tun = TunSnapshot()
            lanProxy = LANProxySnapshot()
            activeOperation = operation
            errorMessage = nil; lastEventData = nil
            workerReportedTerminal = false; workerStamp = nil; lastWorkerPID = nil
            helperExitedAt = nil; stopRequested = false; finishing = false
            phase = .authorizing
            message = isDiscoveringAddresses
                ? "请允许管理员授权，以探测当前有线网络中未发现冲突的 IPv4。"
                : operation == .startAggregation
                    ? "请在系统授权窗口中允许创建虚拟出口并开启 IPv4 系统聚合。"
                    : operation == .startLANProxy
                        ? "请在系统授权窗口中允许创建虚拟出口并开启局域网代理；本机网络不接管。"
                        : "请在系统授权窗口中允许创建临时虚拟网口；本次仅创建出口。"
            launcher = task
            try task.run()
            retainPreviousSession(priorSession, cleanupConfirmed: priorCleanupConfirmed)
            workerMayExist = true
            let interval = settings.aggregationMode.uiPollInterval
            poller = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollSession() }
            }
            poller?.tolerance = interval * 0.2
        } catch {
            launcher = nil; workerMayExist = false
            try? launcherHandle?.close(); launcherHandle = nil
            if session != priorSession {
                // Process.run did not succeed, so this new directory has never
                // been used by a privileged network worker.
                sessionCleanupConfirmed = true
                removeConsumedRequest()
                retainPreviousSession(priorSession, cleanupConfirmed: priorCleanupConfirmed)
            }
            isDiscoveringAddresses = false; discoveryBaseline = nil; discoveryResult = nil
            activeOperation = nil
            phase = .failed; message = error.localizedDescription; errorMessage = error.localizedDescription
            appendLog("启动失败：\(error.localizedDescription)")
            refreshWorkerLogs()
        }
    }

    func enableRouting() {
        guard canEnableRouting, let owner = ProcessStamp(pid: getpid()), let worker = workerStamp, worker.isAlive else {
            errorMessage = "需要正在运行的网络工作进程和至少一个实际可用的 IPv4 出口。"; return
        }
        let candidates = readyExits.compactMap { snapshot -> FlowExit? in
            guard let address = snapshot.address else { return nil }
            return FlowExit(interfaceName: snapshot.interfaceName, address: address)
        }
        routing.start(exits: candidates, owner: owner, worker: worker)
        appendLog("已请求开启系统 TCP 分流，等待系统确认。")
    }

    func disableRouting() {
        guard !stopInProgress else { return }
        Task {
            do { try await routing.stop(); appendLog("系统 TCP 分流已关闭。") }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func startPFTest() {
        guard canStartPFTest else {
            errorMessage = pfTargetIssue ?? "需要正在运行的工作进程、两个已配置 IPv4 的出口，并先关闭 Network Extension 分流。"
            return
        }
        do {
            let target = pfTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = PFTestCommand(action: .start, targetAddress: target)
            try sendPFCommand(command)
            pfTarget = target
            appendLog("已请求对指定目标开启 PF 双出口验证，等待工作进程确认。")
        } catch { errorMessage = error.localizedDescription }
    }

    func stopPFTest() {
        guard canStopPFTest, !pfCommandPending, !stopInProgress else { return }
        do {
            try sendPFCommand(PFTestCommand(action: .stop))
            appendLog("已请求撤销 PF 双出口验证，等待工作进程确认。")
        } catch { errorMessage = error.localizedDescription }
    }

    private func sendPFCommand(_ command: PFTestCommand) throws {
        guard let session, workerIsAlive, phase == .running else {
            throw NetworkError("网络工作进程未运行，无法提交分流验证请求。")
        }
        let candidates = Array(readyExits.sorted { $0.index < $1.index }.prefix(2))
        try writePrivate(JSONEncoder().encode(command), to: session.appendingPathComponent("pf-command.json"))
        pendingPFExits = command.action == .start ? candidates : pfTestExits
        pendingPFCommand = command
        errorMessage = nil
    }

    func stop() {
        guard !stopInProgress else { return }
        stopInProgress = true
        stopRequested = true
        resetTraffic()
        phase = .stopping
        message = isDiscoveringAddresses ? "正在取消地址探测，已填写的 IP 保持不变。"
            : isLANProxySession ? "正在关闭局域网代理，确认转发核心退出后清理虚拟出口。"
            : "正在关闭流量转发，再清理本次创建的虚拟网口和路由。"
        Task {
            defer { stopInProgress = false; replyToQuitIfNeeded() }
            do {
                try await routing.stop()
                if let session, isWorkerActive {
                    try writePrivate(Data(), to: session.appendingPathComponent("stop"))
                    message = isDiscoveringAddresses ? "等待探测任务退出；取消后不会填写 IP。"
                        : "等待网络工作进程确认转发服务和虚拟网口已清理。"
                } else if lanProxy.isActive {
                    throw NetworkError("工作进程已结束，尚未确认局域网代理核心已退出；请检查恢复记录。")
                } else if tun.isActive {
                    throw NetworkError("工作进程已结束，尚未确认系统接管路由和核心已清理；请检查恢复记录。")
                } else if isPFTestActive {
                    throw NetworkError("工作进程已结束，尚未确认 PF 验证资源已清理。请保留运行记录并检查清理状态。")
                } else {
                    phase = .stopped; message = "系统聚合已关闭，网络工作进程未运行。"
                }
            } catch {
                phase = .failed
                errorMessage = error.localizedDescription
                message = "停止尚未完成，保留虚拟出口以便重试。"
                cancelPendingQuitIfNeeded()
            }
        }
    }

    func requestQuit() {
        quitting = true; didReplyToQuit = false
        if isSavingLANCredentials && !isLoadingLANCredentials { scheduleLANCredentialSave(debounce: false) }
        if isSessionActive { stop() } else { replyToQuitIfNeeded() }
    }

    private func readEventData(_ url: URL) -> Data? {
        let limit = 1_048_576
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            guard size > 0, size <= UInt64(limit) else { return nil }
            try handle.seek(toOffset: 0)
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
            return data
        } catch { return nil }
    }

    private func pollSession() {
        refreshPhysicalLink()
        guard let session else { return }
        let eventURL = session.appendingPathComponent("event.json")
        if let data = readEventData(eventURL), data != lastEventData,
           let event = try? JSONDecoder().decode(WorkerEvent.self, from: data) {
            lastEventData = data
            if !stopRequested || [.stopped, .failed].contains(event.phase) { phase = event.phase; message = event.message }
            cleanupWarnings = event.cleanupWarnings
            let configuredIndices = Set(settings.exits.map(\.index))
            exits = event.exits.filter { configuredIndices.contains($0.index) }
            if !isDiscoveringAddresses, !stopRequested, event.phase == .running, let sampledAt = event.sampleUptime {
                portRates = trafficSampler.consume(exits: exits, sampleUptime: sampledAt,
                                                   receivedAtUptime: ProcessInfo.processInfo.systemUptime,
                                                   maximumSampleInterval: settings.aggregationMode.statisticsInterval * 3)
            } else { resetTraffic() }
            if isDiscoveringAddresses {
                discoveryMessage = event.message
                if event.phase == .stopped, !stopRequested, event.cleanupWarnings.isEmpty {
                    discoveryResult = event.discovery
                }
                if event.phase == .failed { errorMessage = event.message }
            }
            if let snapshot = event.pfTest {
                pfTest = snapshot
                if snapshot.commandID == pendingPFCommand?.id {
                    pendingPFCommand = nil; pendingPFExits = []
                }
                // A terminal worker event with a clean PF snapshot also
                // confirms cancellation of an unprocessed start request.
                if [.stopped, .failed].contains(event.phase), !snapshot.isActive {
                    pendingPFCommand = nil; pendingPFExits = []
                }
            }
            if let snapshot = event.tun {
                tun = snapshot
            }
            if let snapshot = event.lanProxy {
                lanProxy = snapshot
            } else if activeOperation == .startLANProxy, [.stopped, .failed].contains(event.phase) {
                markLANProxyStateUnknownIfNeeded()
            }
            if let pid = Int32(exactly: event.pid) {
                lastWorkerPID = pid
                if workerStamp == nil { workerStamp = ProcessStamp(pid: pid) }
            }
            workerReportedTerminal = [.stopped, .failed].contains(event.phase)
            if workerReportedTerminal {
                sessionCleanupConfirmed = event.cleanupWarnings.isEmpty &&
                    !(event.tun?.isActive ?? false) && !(event.pfTest?.isActive ?? false) && !isLANProxyActive
            }
            if event.phase == .running && !isDiscoveringAddresses && startedAt == nil { startedAt = Date() }
        }
        // Expire the display even if a live worker stops publishing events.
        let uptime = ProcessInfo.processInfo.systemUptime
        if portRates.values.contains(where: { !$0.isFresh(at: uptime) }) {
            portRates = portRates.filter { $0.value.isFresh(at: uptime) }
        }
        refreshWorkerLogs()
        if launcher == nil && workerMayExist {
            if workerReportedTerminal { finishSession() }
            else if !workerIsAlive && (lastWorkerPID != nil || helperExitedAt.map { Date().timeIntervalSince($0) > 5 } == true) {
                workerMayExist = false
                poller?.invalidate(); poller = nil; startedAt = nil
                phase = .failed
                message = "工作进程已结束，但没有确认清理结果；请检查运行记录。"
                resetTraffic()
                if isDiscoveringAddresses {
                    discoveryMessage = "探测任务意外结束，未修改 IP。"
                    isDiscoveringAddresses = false; discoveryBaseline = nil; discoveryResult = nil
                }
                markPFStateUnknownIfNeeded()
                markTunStateUnknownIfNeeded()
                markLANProxyStateUnknownIfNeeded()
                Task {
                    do { try await routing.stop() }
                    catch { errorMessage = error.localizedDescription }
                    if self.isPFTestActive || self.tun.isActive || self.isLANProxyActive { self.cancelPendingQuitIfNeeded() }
                    replyToQuitIfNeeded()
                }
            }
        }
    }

    private func markPFStateUnknownIfNeeded() {
        guard isPFTestActive else { return }
        let recordedExits = pfTestExits.compactMap { snapshot -> FlowExit? in
            snapshot.address.map { FlowExit(interfaceName: snapshot.interfaceName, address: $0) }
        }
        pfTest = PFTestSnapshot(phase: .failed, commandID: pendingPFCommand?.id, isActive: true,
                                targetAddress: pfTest.targetAddress ?? pfTarget, exits: recordedExits,
                                detail: "网络工作进程已结束，未确认 PF 验证规则和连接状态已撤销。当前状态未知，请检查运行记录；不会按已停止处理。")
        pendingPFCommand = nil; pendingPFExits = []
        cleanupWarnings.append("PF 验证资源的清理结果未知。")
    }

    private func markTunStateUnknownIfNeeded() {
        guard tun.isActive || [.starting, .running, .stopping].contains(tun.phase) else { return }
        tun = TunSnapshot(phase: .failed, isActive: true, interfaceName: tun.interfaceName,
                          exitCount: tun.exitCount, detail: "网络工作进程已结束，未确认 IPv4 接管路由和核心已撤销；请检查运行记录和恢复文件。",
                          proxyPort: tun.proxyPort)
        cleanupWarnings.append("系统 IPv4 接管资源的清理结果未知。")
    }

    private func markLANProxyStateUnknownIfNeeded() {
        guard isLANProxyActive || activeOperation == .startLANProxy else { return }
        lanProxy = LANProxySnapshot(phase: .failed, isActive: true,
                                    listenAddress: lanProxy.listenAddress, port: lanProxy.port,
                                    exitCount: lanProxy.exitCount,
                                    detail: "网络工作进程已结束，未确认局域网代理核心已退出。请检查运行记录和恢复文件。")
        let warning = "局域网代理资源的清理结果未知。"
        if !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
    }

    private var workerIsAlive: Bool {
        if let workerStamp { return workerStamp.isAlive }
        guard let pid = lastWorkerPID, pid > 1 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private func finishSession() {
        guard !finishing else { return }
        finishing = true
        if workerReportedTerminal { removeConsumedRequest() }
        workerMayExist = false
        startedAt = nil
        resetTraffic()
        Task {
            defer { finishing = false; replyToQuitIfNeeded() }
            await finishReadingWorkerLogs()
            poller?.invalidate(); poller = nil
            do { if routing.isManagingNetwork { try await routing.stop() } }
            catch { errorMessage = error.localizedDescription; cleanupWarnings.append("系统分流尚未确认关闭。") }
            if isPFTestActive {
                let warning = "PF 验证资源尚未确认清理；已保留会话记录，请勿按已停止处理。"
                if !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
                cancelPendingQuitIfNeeded()
            }
            if tun.isActive {
                let warning = "系统 IPv4 接管资源尚未确认清理；已保留恢复状态，请勿按已停止处理。"
                if !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
                cancelPendingQuitIfNeeded()
            } else if tun.phase == .stopped {
                tun = TunSnapshot()
            }
            if isLANProxyActive {
                let warning = "局域网代理核心尚未确认退出；已保留恢复状态，请勿按已停止处理。"
                if !cleanupWarnings.contains(warning) { cleanupWarnings.append(warning) }
                cancelPendingQuitIfNeeded()
            }
            if isDiscoveringAddresses { finishAddressDiscovery() }
            sessionCleanupConfirmed = sessionCleanupConfirmed && cleanupWarnings.isEmpty && !tun.isActive && !isPFTestActive && !isLANProxyActive
            if !tun.isActive && !isPFTestActive && !isLANProxyActive { activeOperation = nil }
            if !cleanupWarnings.isEmpty { appendLog("清理存在未完成项：\n" + cleanupWarnings.joined(separator: "\n")) }
            if let session { appendLog("本轮诊断目录保留于 \(session.path)。") }
        }
    }

    private func finishAddressDiscovery() {
        defer {
            isDiscoveringAddresses = false
            discoveryBaseline = nil; discoveryResult = nil
        }
        guard !stopRequested else {
            discoveryMessage = "已取消探测，IP 未修改。"
            return
        }
        guard phase == .stopped, cleanupWarnings.isEmpty,
              var baseline = discoveryBaseline, let result = discoveryResult else {
            discoveryMessage = phase == .failed ? message : "探测未返回完整结果，IP 未修改。"
            return
        }
        do {
            // Keychain loading may finish while a read-only IP discovery is
            // running. LAN credentials do not affect its address plan; keep
            // their latest values both in this comparison and the saved result.
            baseline.lanProxy = settings.lanProxy
            guard baseline == settings else { throw NetworkError("探测期间配置已变更，未覆盖当前 IP。") }
            let targets = Set(baseline.exits.filter { $0.isEnabled && $0.address.isEmpty }.map(\.index))
            let assignments = result.assignments
            guard !targets.isEmpty, assignments.count == targets.count,
                  Set(assignments.map(\.index)) == targets,
                  Set(assignments.map(\.address)).count == assignments.count else {
                throw NetworkError("探测返回的出口或地址不完整，IP 未修改。")
            }
            let allowed = Set(try NetworkValidation.addressDiscoveryCandidates(settings: baseline, excluding: InterfaceReader.ipv4Addresses()))
            guard assignments.allSatisfy({ allowed.contains($0.address) }) else {
                throw NetworkError("探测返回了无效或已被本机使用的地址，IP 未修改。")
            }
            var updated = baseline
            for assignment in assignments {
                updated.exits[assignment.index].address = assignment.address
                updated.exits[assignment.index].addressMode = .manual
            }
            try NetworkValidation.validate(settings: updated)
            settings = updated
            exits = []
            let summary = "已填入 \(assignments.count) 个 IP，启动出口时生效。"
            discoveryMessage = summary; message = summary
            appendLog(summary + "启动时仍会再次检查地址冲突。")
        } catch {
            phase = .failed
            discoveryMessage = "IP 未修改。"
            errorMessage = error.localizedDescription
        }
    }

    private func replyToQuitIfNeeded() {
        guard quitting, !isSessionActive, !finishing, !isSavingLANCredentials, !didReplyToQuit else { return }
        didReplyToQuit = true
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }

    private func cancelPendingQuitIfNeeded() {
        guard quitting, !didReplyToQuit else { return }
        quitting = false; didReplyToQuit = true
        NSApplication.shared.reply(toApplicationShouldTerminate: false)
    }

    private func launcherFinished(status: Int32) {
        pollSession()
        try? launcherHandle?.close(); launcherHandle = nil
        launcher = nil
        let launchText = session.flatMap {
            WorkerLogRead.read($0.appendingPathComponent("launcher.log"), offset: 0,
                               previousBytes: Data(), limit: 8_000)?.text
        } ?? ""
        let authorizationCancelled = launchText.contains("-128") || launchText.contains("User canceled")
        if authorizationCancelled && workerStamp == nil {
            workerMayExist = false
            poller?.invalidate(); poller = nil; startedAt = nil
            phase = .stopped
            message = isDiscoveringAddresses ? "已取消管理员授权，IP 未修改。" : "已取消管理员授权，未创建虚拟出口。"
            if isDiscoveringAddresses { discoveryMessage = message }
            isDiscoveringAddresses = false; discoveryBaseline = nil; discoveryResult = nil
            sessionCleanupConfirmed = true
            removeConsumedRequest()
            activeOperation = nil
            if let session { appendLog("本轮诊断目录保留于 \(session.path)。") }
        } else if workerReportedTerminal { finishSession() }
        else {
            workerMayExist = true; helperExitedAt = Date()
            phase = .failed
            message = "授权辅助进程已退出（\(status)），仍在等待工作进程完成清理。"
            cleanupWarnings = ["尚未收到最终清理状态；会话保留于 \(session?.path ?? "未知位置")。"]
            if !launchText.isEmpty { appendLog(String(launchText.prefix(4000))) }
            // Keep a cancellation marker even if the worker has not published a PID.
            do { if let session, !routing.isManagingNetwork { try writePrivate(Data(), to: session.appendingPathComponent("stop")) } }
            catch { errorMessage = "无法记录停止请求，请保留窗口并重试停止。" }
            stop()
        }
        replyToQuitIfNeeded()
    }

    private func retainPreviousSession(_ directory: URL?, cleanupConfirmed: Bool) {
        // Only retire directories created by this app instance. Never scan or
        // remove other sessions: a worker from another instance may use them.
        if let previousSession, previousSession != directory, previousSession != session {
            if previousSessionCleanupConfirmed {
                try? FileManager.default.removeItem(at: previousSession)
            } else {
                appendLog("更早会话的清理未确认，诊断目录继续保留于 \(previousSession.path)。")
            }
        }
        previousSession = directory
        previousSessionCleanupConfirmed = cleanupConfirmed
    }

    /// Only called after a confirmed terminal result or before a worker has
    /// been launched. Never race an authorizing worker that still needs input.
    private func removeConsumedRequest() {
        guard let session else { return }
        try? FileManager.default.removeItem(at: session.appendingPathComponent("request.json"))
    }

    private func resetWorkerLogReader() {
        workerLogReadTask?.cancel()
        workerLogReadTask = nil
        workerLogRefreshPending = false
        workerLogOffset = 0
        workerLogBytes = Data()
    }

    private func refreshWorkerLogs() {
        guard let session else { return }
        guard workerLogReadTask == nil else {
            workerLogRefreshPending = true
            return
        }
        let offset = workerLogOffset, previousBytes = workerLogBytes
        workerLogRefreshPending = false
        workerLogReadTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                WorkerLogRead.read(session.appendingPathComponent("worker.log"), offset: offset, previousBytes: previousBytes)
            }.value
            guard !Task.isCancelled, let self, self.session == session else { return }
            self.workerLogReadTask = nil
            if let result {
                self.workerLogOffset = result.offset
                self.workerLogBytes = result.bytes
                let text = self.redactingLANPassword(in: result.text)
                if self.workerLogs != text {
                    self.workerLogs = text
                    self.updateLogs()
                }
            }
            if self.workerLogRefreshPending { self.refreshWorkerLogs() }
        }
    }

    private func finishReadingWorkerLogs() async {
        // First let an older snapshot finish, then take one final bounded read
        // after the terminal event. Waiting never depends on the worker exiting
        // again, and another session cannot start while finishing is true.
        if let pending = workerLogReadTask { await pending.value }
        refreshWorkerLogs()
        if let finalRead = workerLogReadTask { await finalRead.value }
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "CampusLink-诊断.txt"
        panel.allowedContentTypes = [.plainText]
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                var text = "CampusLink \(CampusConstants.version)\n出口：\(self.phase.label)\n系统聚合：\(self.tun.phase.label)\n\(self.tun.detail)\n局域网代理：\(self.lanProxy.phase.label)\n\(self.lanProxy.detail)\n\n\(self.logs)"
                text = self.redactingLANPassword(in: text)
                let patterns = [
                    (#"(?i)https?://[^\s\"<>]+"#, "[URL]"),
                    (#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, "[IP]"),
                    (#"(?i)\b(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\b"#, "[MAC]"),
                    (#"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#, "[ID]"),
                    (#"(?im)^.*(?:password|passwd|secret|token|uuid|private.key).*$"#, "[已隐藏敏感行]")
                ]
                for (pattern, replacement) in patterns { text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression) }
                do { try self.writePrivate(Data(text.utf8), to: url) }
                catch { self.errorMessage = "诊断文件导出失败。" }
            }
        }
    }

    func openLicenses() {
        let url = Bundle.main.resourceURL?.appendingPathComponent("Licenses", isDirectory: true)
        if let url, FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
        else { errorMessage = "请在项目根目录查看 LICENSE 和第三方许可说明。" }
    }

    private func appendLog(_ text: String) {
        activityLogs += "[\(Date().formatted(date: .omitted, time: .standard))] \(redactingLANPassword(in: text))\n"
        if activityLogs.utf8.count > 30_000 { activityLogs = String(activityLogs.suffix(20_000)) }
        updateLogs()
    }
    private func updateLogs() {
        let updated = redactingLANPassword(in: activityLogs + workerLogs)
        if logs != updated { logs = updated }
    }
    private func redactingLANPassword(in text: String) -> String {
        let password = settings.lanProxy.password
        return password.isEmpty ? text : text.replacingOccurrences(of: password, with: "[已隐藏代理密码]")
    }
    private func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func appleScriptQuote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}

/// One background read captures at most the display limit, even while a worker
/// continues appending. Unchanged files never have their contents read again.
private struct WorkerLogRead: Sendable {
    let offset: UInt64
    let bytes: Data
    let text: String

    static func read(_ url: URL, offset: UInt64, previousBytes: Data, limit: Int = 120_000) -> Self? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            let count = try handle.seekToEnd()
            guard count != offset else { return nil }
            let continues = count > offset
            let start = max(continues ? offset : 0, count > UInt64(limit) ? count - UInt64(limit) : 0)
            try handle.seek(toOffset: start)
            var appended = Data()
            let requested = Int(count - start)
            while appended.count < requested {
                guard let chunk = try handle.read(upToCount: requested - appended.count), !chunk.isEmpty else { break }
                appended.append(chunk)
            }
            var bytes = continues && start == offset ? previousBytes : Data()
            bytes.append(appended)
            if bytes.count > limit { bytes = Data(bytes.suffix(limit)) }
            return Self(offset: start + UInt64(appended.count), bytes: bytes,
                        text: String(decoding: bytes, as: UTF8.self))
        } catch { return nil }
    }
}

enum AppPage: String, CaseIterable, Identifiable {
    case overview = "连接概览", network = "网络设置", logs = "运行日志"
    var id: String { rawValue }
    var icon: String {
        switch self { case .overview: return "point.3.connected.trianglepath.dotted"; case .network: return "network"; case .logs: return "terminal" }
    }
}
