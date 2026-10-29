import CampusNetwork
import Combine
import Foundation
import NetworkExtension
import Security
import SystemExtensions

enum SystemRoutingPhase {
    case unavailable, inactive, activating, approval, reboot, ready, starting, running, stopping, failed

    var label: String {
        switch self {
        case .unavailable: return "系统分流不可用"
        case .inactive: return "扩展尚未激活"
        case .activating: return "正在激活扩展"
        case .approval: return "等待系统批准"
        case .reboot: return "重启后生效"
        case .ready: return "系统分流未开启"
        case .starting: return "正在开启系统分流"
        case .running: return "系统 TCP 分流运行中"
        case .stopping: return "正在关闭系统分流"
        case .failed: return "系统分流需要处理"
        }
    }
}

struct FlowStatistics: Decodable {
    let tcpOnly: Bool
    let activeFlows: Int
    let availableExits: [String]
    let missingExits: [String]
    let acceptedFlows: UInt64
    let rejectedFlows: UInt64
    let lastError: String?
}

/// Activation is an explicit user action. Merely opening this controller never
/// installs an extension, changes preferences, or starts intercepting traffic.
@MainActor
final class TransparentProxyController: NSObject, ObservableObject, @preconcurrency OSSystemExtensionRequestDelegate {
    @Published private(set) var phase: SystemRoutingPhase = .unavailable
    @Published private(set) var detail = "正在检查系统分流组件。"
    @Published private(set) var availabilityIssue: String?
    @Published private(set) var statistics: FlowStatistics?
    @Published private(set) var isActivated = false

    private var manager: NETransparentProxyManager?
    private var extensionRequest: OSSystemExtensionRequest?
    private var propertiesRequest: OSSystemExtensionRequest?
    private var statusObserver: NSObjectProtocol?
    private var statisticsTimer: Timer?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Error>?
    private var operationID: UUID?
    private var stopping = false
    private var messagePending = false

    var isManagingNetwork: Bool {
        startTask != nil || stopTask != nil || stopping || manager.map { ![.invalid, .disconnected].contains($0.connection.status) } == true
    }
    var canActivate: Bool { availabilityIssue == nil && !isManagingNetwork && ![.activating, .approval, .reboot].contains(phase) }
    var canStart: Bool { availabilityIssue == nil && isActivated && !isManagingNetwork }

    override init() {
        super.init()
        availabilityIssue = Self.installationIssue()
        if let availabilityIssue { phase = .unavailable; detail = availabilityIssue }
        else {
            phase = .inactive
            detail = "点击激活扩展后，按 macOS 提示批准；激活不会自动开启系统分流。"
            // This only reads our own previously saved preferences.
            Task { await inspectExistingConfiguration() }
        }
    }

    func activate() {
        guard canActivate else { return }
        phase = .activating
        detail = "正在向 macOS 请求激活 CampusLink 网络扩展。"
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: CampusConstants.providerBundleID, queue: .main)
        request.delegate = self
        extensionRequest = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func start(exits: [FlowExit], owner: ProcessStamp, worker: ProcessStamp) {
        guard canStart else { return }
        guard !exits.isEmpty, owner.isAlive, worker.isAlive else {
            phase = .failed; detail = "至少需要一个已通过冲突检测的出口，以及正在运行的网络工作进程。"; return
        }
        let identifier = UUID()
        operationID = identifier
        phase = .starting
        detail = "正在保存本机 TCP 分流设置，等待系统报告连接状态。"
        startTask = Task { [weak self] in
            guard let self else { return }
            defer { self.startTask = nil }
            do {
                let stored = try await Self.loadManagers()
                guard self.operationID == identifier else { return }
                let target = stored.first(where: Self.isOurManager) ?? NETransparentProxyManager()
                self.manager = target
                self.observe(target)
                let configuration = NETunnelProviderProtocol()
                configuration.providerBundleIdentifier = CampusConstants.providerBundleID
                configuration.serverAddress = "CampusLink 本地出口"
                configuration.providerConfiguration = [
                    "exits": try JSONEncoder().encode(exits),
                    "owner": try JSONEncoder().encode(owner),
                    "worker": try JSONEncoder().encode(worker)
                ]
                target.protocolConfiguration = configuration
                target.localizedDescription = "CampusLink · 系统 TCP 分流"
                target.isOnDemandEnabled = false
                target.onDemandRules = []
                target.isEnabled = true
                try await Self.save(target)
                guard self.operationID == identifier else { return }
                try await Self.reload(target)
                guard self.operationID == identifier else { return }
                guard owner.isAlive, worker.isAlive else { throw RoutingError("网络工作进程已结束，请重新创建出口。") }
                try target.connection.startVPNTunnel()
                self.updateConnectionStatus()
            } catch {
                guard self.operationID == identifier else { return }
                self.phase = .failed
                self.detail = Self.describe(error, action: "开启系统分流失败")
            }
        }
    }

    /// Stop and await the actual disconnected state before interfaces may be
    /// removed. Invalidate pending starts first so a delayed save cannot start
    /// the provider after the user has requested cleanup.
    func stop() async throws {
        if let stopTask { try await stopTask.value; return }
        let task = Task { try await self.performStop() }
        stopTask = task
        defer { stopTask = nil }
        try await task.value
    }

    private func performStop() async throws {
        operationID = nil
        stopping = true
        phase = .stopping
        detail = "等待系统 TCP 分流断开，再清理虚拟出口。"
        defer { stopping = false }
        manager?.connection.stopVPNTunnel()
        await startTask?.value
        if manager == nil, availabilityIssue == nil {
            manager = try await Self.loadManagers().first(where: Self.isOurManager)
            if let manager { observe(manager) }
        }
        guard let manager else {
            phase = availabilityIssue == nil ? (isActivated ? .ready : .inactive) : .unavailable
            detail = availabilityIssue ?? "系统分流未开启。"
            return
        }
        manager.connection.stopVPNTunnel()
        for _ in 0..<75 {
            if [.invalid, .disconnected].contains(manager.connection.status) { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        guard [.invalid, .disconnected].contains(manager.connection.status) else {
            phase = .failed
            detail = "系统尚未确认分流已断开，暂不移除虚拟出口。请重试停止。"
            throw RoutingError(detail)
        }
        manager.isOnDemandEnabled = false
        manager.isEnabled = false
        do { try await Self.save(manager) }
        catch {
            phase = .failed
            detail = Self.describe(error, action: "分流已断开，但保存停用设置失败")
            throw RoutingError(detail)
        }
        statisticsTimer?.invalidate(); statisticsTimer = nil
        messagePending = false
        statistics = nil
        phase = isActivated ? .ready : .inactive
        detail = "系统 TCP 分流已关闭。"
    }

    private func inspectExistingConfiguration() async {
        do {
            manager = try await Self.loadManagers().first(where: Self.isOurManager)
            if let manager { observe(manager); updateConnectionStatus() }
            let request = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: CampusConstants.providerBundleID, queue: .main)
            request.delegate = self
            propertiesRequest = request
            OSSystemExtensionManager.shared.submitRequest(request)
        } catch {
            phase = .failed
            detail = Self.describe(error, action: "读取已有分流设置失败")
        }
    }

    private func observe(_ manager: NETransparentProxyManager) {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        statusObserver = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: manager.connection, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateConnectionStatus() }
        }
    }

    private func updateConnectionStatus() {
        guard !stopping, let manager else { return }
        switch manager.connection.status {
        case .connected:
            phase = .running
            detail = "系统已报告 TCP 分流连接；UDP 与 DNS 保持系统原路径。"
            if statisticsTimer == nil {
                statisticsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.requestStatistics() }
                }
            }
            requestStatistics()
        case .connecting, .reasserting:
            phase = .starting
            detail = "等待系统 TCP 分流连接。"
        case .disconnecting:
            phase = .stopping
            detail = "系统正在断开 TCP 分流。"
        case .disconnected, .invalid:
            statisticsTimer?.invalidate(); statisticsTimer = nil
            statistics = nil
            if phase == .starting || phase == .running {
                phase = .failed
                detail = "系统 TCP 分流已断开；虚拟出口保持原状态，可查看运行记录后重试。"
            } else if phase != .activating && phase != .approval && phase != .reboot {
                phase = isActivated ? .ready : .inactive
                detail = isActivated ? "系统分流未开启。" : "扩展尚未激活。"
            }
        @unknown default:
            phase = .failed; detail = "系统返回了无法识别的分流状态。"
        }
    }

    private func requestStatistics() {
        guard !messagePending, let session = manager?.connection as? NETunnelProviderSession, session.status == .connected else { return }
        messagePending = true
        do {
            try session.sendProviderMessage(Data("status".utf8)) { [weak self] data in
                Task { @MainActor in
                    guard let self else { return }
                    self.messagePending = false
                    if self.phase == .running, let data, data.count < 65_536 { self.statistics = try? JSONDecoder().decode(FlowStatistics.self, from: data) }
                }
            }
        } catch { messagePending = false }
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        request === extensionRequest && ext.bundleIdentifier == CampusConstants.providerBundleID ? .replace : .cancel
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard request === extensionRequest else { return }
        phase = .approval
        detail = "请在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中允许 CampusLink，再返回此处。"
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard request === extensionRequest else { return }
        extensionRequest = nil
        if result == .willCompleteAfterReboot {
            isActivated = false
            phase = .reboot; detail = "macOS 要求重新启动后才能启用网络扩展。"
        } else {
            isActivated = true
            phase = .ready
            detail = "扩展已激活。创建并配置出口后，可单独开启系统 TCP 分流。"
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if request === propertiesRequest {
            propertiesRequest = nil
            if !isManagingNetwork { detail = Self.describe(error, action: "查询扩展激活状态失败") }
            return
        }
        guard request === extensionRequest else { return }
        extensionRequest = nil
        phase = .failed
        detail = Self.describe(error, action: "网络扩展请求失败")
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard request === propertiesRequest else { return }
        propertiesRequest = nil
        // A query begun at launch can finish after an explicit activation
        // request. Its older state must not dismiss approval/reboot feedback.
        guard extensionRequest == nil, phase != .reboot else { return }
        isActivated = properties.contains { $0.isEnabled && !$0.isUninstalling }
        if properties.contains(where: { $0.isAwaitingUserApproval }) {
            phase = .approval; detail = "网络扩展仍在等待 macOS 批准。"
        } else if !isManagingNetwork {
            phase = isActivated ? .ready : .inactive
            detail = isActivated ? "扩展已激活，系统分流未开启。" : "点击激活扩展，再按 macOS 提示批准。"
        }
    }

    private static func isOurManager(_ manager: NETransparentProxyManager) -> Bool {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == CampusConstants.providerBundleID
    }

    private static func loadManagers() async throws -> [NETransparentProxyManager] {
        try await withCheckedThrowingContinuation { continuation in
            NETransparentProxyManager.loadAllFromPreferences { managers, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: managers ?? []) }
            }
        }
    }

    private static func save(_ manager: NETransparentProxyManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static func reload(_ manager: NETransparentProxyManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static func installationIssue() -> String? {
        let appURL = Bundle.main.bundleURL
        let extensionURL = appURL.appendingPathComponent("Contents/Library/SystemExtensions/\(CampusConstants.providerBundleID).systemextension")
        guard FileManager.default.fileExists(atPath: extensionURL.path), let extensionBundle = Bundle(url: extensionURL), extensionBundle.bundleIdentifier == CampusConstants.providerBundleID else {
            return "安装包没有完整的系统网络扩展，当前只能创建和检查虚拟出口。"
        }
        guard let appSigning = signingInformation(appURL), let extensionSigning = signingInformation(extensionURL),
              let team = appSigning[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              extensionSigning[kSecCodeInfoTeamIdentifier as String] as? String == team else {
            return "当前为未获授权的开发构建。系统分流需要同一 Apple 开发者团队签名的应用与扩展。"
        }
        let hostEntitlements = appSigning[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        let providerEntitlements = extensionSigning[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        for (entitlements, identifier) in [(hostEntitlements, "io.github.campuslink.app"), (providerEntitlements, CampusConstants.providerBundleID)] {
            guard entitlements["com.apple.developer.team-identifier"] as? String == team,
                  let appID = entitlements["com.apple.application-identifier"] as? String,
                  appID.hasSuffix(".\(identifier)"), !appID.contains("*") else {
                return "签名缺少正确的 App ID 或 Team ID，请使用包含完整授权信息的构建重新签名。"
            }
        }
        let capability = "app-proxy-provider-systemextension"
        guard hostEntitlements["com.apple.developer.system-extension.install"] as? Bool == true,
              (hostEntitlements["com.apple.developer.networking.networkextension"] as? [String])?.contains(capability) == true,
              (providerEntitlements["com.apple.developer.networking.networkextension"] as? [String])?.contains(capability) == true else {
            return "应用或扩展缺少 Apple 授予的 Network Extension 权限，系统分流不可用。"
        }
        for bundleURL in [appURL, extensionURL] {
            let profile = bundleURL.appendingPathComponent("Contents/embedded.provisionprofile")
            guard let values = try? profile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
                return "应用或扩展缺少嵌入的授权描述文件。请使用包含有效授权文件的签名构建。"
            }
        }
        guard appURL.resolvingSymlinksInPath().path.hasPrefix("/Applications/") else {
            return "请将签名后的 CampusLink 移至“应用程序”目录，再激活系统网络扩展。"
        }
        return nil
    }

    private static func signingInformation(_ url: URL) -> [String: Any]? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else { return nil }
        return information as? [String: Any]
    }

    private static func describe(_ error: Error, action: String) -> String {
        if let error = error as? RoutingError { return error.message }
        let systemError = error as NSError
        return "\(action)：\(systemError.localizedDescription)（\(systemError.domain)，\(systemError.code)）。请检查系统批准状态、开发者签名和授权文件。"
    }
}

private struct RoutingError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
