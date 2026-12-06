import CampusNetwork
import Darwin
import Foundation

/// Owns one direct child anchor and one PF enable reference. Never flushes the
/// main ruleset/state table. Existing states drain before interfaces disappear.
final class PFTestLifecycle {
    typealias Runner = ([String]) throws -> String
    private let run: Runner
    private let log: (String) -> Void
    private(set) var snapshot = PFTestSnapshot()
    private var plan: PFTestPlan?
    private var token: String?
    private var directory: PrivateRuntimeDirectory?
    private var rulesLoaded = false
    private var enableReferenceUncertain = false
    private var withdrawing = false
    private var lastPoll: TimeInterval = -.infinity
    private var lastError: String?
    private var networkRecovery: [String: Any] = [:]

    var hasResources: Bool { plan != nil || token != nil || rulesLoaded }
    var isStopping: Bool { withdrawing }
    var configuration: PFTestConfiguration? { plan?.configuration }

    func setNetworkRecovery(_ record: [String: Any]) {
        networkRecovery = record
    }

    init(run: @escaping Runner, log: @escaping (String) -> Void) {
        self.run = run; self.log = log
    }

    func start(_ proposed: PFTestPlan, commandID: UUID) throws {
        guard !hasResources else { throw NetworkError("请先停止并完成上一轮 PF 验证清理。") }
        if let failure = removeFiles() {
            throw NetworkError("上一轮 PF 恢复文件尚未清理：\(failure)")
        }
        defer { if plan == nil { removeFiles() } }
        snapshot = PFTestSnapshot(phase: .starting, commandID: commandID, targetAddress: proposed.configuration.targetAddress,
                                  exits: proposed.configuration.exits, detail: "正在检查并加载指定目标的双出口规则。")
        let nat = try run(["-s", "nat"])
        let filter = try run(["-s", "rules"])
        guard PFTestInspection.hasRequiredAnchors(nat: nat, filter: filter) else {
            throw NetworkError("当前 PF 主规则缺少 com.apple/* 的 NAT 或过滤挂点。未改写主规则，无法启动本次实验。")
        }
        let existing = try run(["-a", proposed.anchorName, "-s", "rules"])
            + run(["-a", proposed.anchorName, "-s", "nat"])
        guard rulesAreEmpty(existing) else {
            throw NetworkError("本次 PF anchor 名称已被使用，未接管已有规则。")
        }
        try prepareFiles(proposed)
        guard let directory else { throw NetworkError("无法建立 PF 实验工作目录。") }
        let rulesPath = try directory.fileURL("rules.pf").path
        _ = try run(["-n", "-a", proposed.anchorName, "-f", rulesPath])
        // Store ownership before the first mutation so even a partial load is
        // followed by cleanup. Every path/value below is generated, not IPC text.
        plan = proposed
        snapshot.isActive = true
        do {
            try journal()
            enableReferenceUncertain = true
            try journal()
            let enableOutput = try run(["-E"])
            let enableRecord = try directory.fileURL("enable-output.txt")
            // Preserve unexpected output for an administrator without putting
            // enable-reference tokens into the user-readable session log.
            try Data(enableOutput.utf8).write(to: enableRecord, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.fileURL("enable-output.txt").path)
            token = try PFTestInspection.enableToken(output: enableOutput)
            enableReferenceUncertain = false
            try journal()
            rulesLoaded = true // A failing load may have begun a transaction.
            try journal()
            _ = try run(["-a", proposed.anchorName, "-f", rulesPath])
            let loadedNAT = try run(["-a", proposed.anchorName, "-s", "nat"])
            let loadedRules = try run(["-a", proposed.anchorName, "-s", "rules"])
            guard loadedNAT.contains(proposed.packetTag), proposed.ruleLabels.allSatisfy(loadedRules.contains) else {
                throw NetworkError("PF 未读回预期的 NAT 标记和两条出口规则。")
            }
            snapshot.phase = .running
            snapshot.detail = "仅对 \(proposed.configuration.targetAddress) 的 TCP 新连接加载双出口规则；源 IP/MAC 和回程仍需验证。停止前请关闭到此目标的测试连接。"
            log("PF 双出口验证规则已加载：\(proposed.anchorName)，目标 \(proposed.configuration.targetAddress)。")
        } catch {
            let failure = error.localizedDescription
            requestStop(commandID: commandID)
            snapshot.phase = .failed
            snapshot.detail = "PF 加载失败：\(failure)" + (hasResources ? "；仍在撤销本次 PF 资源。" : self.directory != nil ? "；本次 PF 规则和启用引用已清理，仅恢复文件尚未清理。" : "；本次资源已清理。")
            throw error
        }
    }

    func reject(_ message: String, commandID: UUID?) {
        snapshot.commandID = commandID
        snapshot.phase = .failed
        snapshot.isActive = hasResources
        snapshot.detail = message
        log(message)
    }

    func requestStop(commandID: UUID? = nil) {
        if let commandID { snapshot.commandID = commandID }
        guard hasResources else {
            let fileFailure = removeFiles()
            snapshot.phase = fileFailure == nil ? .stopped : .failed
            snapshot.isActive = false
            snapshot.detail = fileFailure.map { "本次 PF 规则和启用引用已清理；仅恢复文件清理失败：\($0)" }
                ?? "本次 PF 验证未运行，未更改其他规则。"
            return
        }
        withdrawing = true
        snapshot.phase = .stopping; snapshot.isActive = true
        snapshot.detail = "正在撤销本次规则；等待测试 TCP 状态结束后释放出口，请关闭到测试目标的连接。"
        poll(force: true)
    }

    func poll(force: Bool = false) {
        guard hasResources else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastPoll >= (withdrawing ? 1 : 3) else { return }
        lastPoll = now
        guard let plan else { return }
        do {
            if !withdrawing {
                let nat = try run(["-s", "nat"])
                let filter = try run(["-s", "rules"])
                let ownNAT = try run(["-a", plan.anchorName, "-s", "nat"])
                let ownRules = try run(["-a", plan.anchorName, "-s", "rules"])
                guard PFTestInspection.hasRequiredAnchors(nat: nat, filter: filter), ownNAT.contains(plan.packetTag),
                      plan.ruleLabels.allSatisfy(ownRules.contains) else {
                    throw NetworkError("PF 挂点或本次规则已变化，停止实验。")
                }
                return
            }
            if rulesLoaded {
                // These modifiers only affect this anchor. In particular, do
                // not use -F all/-F states: PF state storage is global.
                _ = try run(["-a", plan.anchorName, "-F", "nat"])
                _ = try run(["-a", plan.anchorName, "-F", "rules"])
                let remaining = try run(["-a", plan.anchorName, "-s", "nat"])
                    + run(["-a", plan.anchorName, "-s", "rules"])
                guard rulesAreEmpty(remaining) else {
                    throw NetworkError("本次 anchor 仍有规则，暂不移除出口。")
                }
                rulesLoaded = false
                journalStopProgress()
            }
            let states = try run(["-s", "states"])
            if PFTestInspection.hasRelatedStates(output: states, plan: plan) {
                snapshot.phase = .stopping
                snapshot.detail = "本次 NAT 和过滤规则已撤销；仍有到 \(plan.configuration.targetAddress) 的 TCP 状态。请关闭测试连接，空闲后通常需 15–30 秒，期间保留虚拟出口。"
                return
            }
            if let token {
                _ = try run(["-X", token])
                self.token = nil
                journalStopProgress()
            }
            guard !enableReferenceUncertain else {
                throw NetworkError("无法确认本次 PF 启用引用，已保留管理员恢复记录；请核实 PF References，未猜测释放其他引用。")
            }
            self.plan = nil
            withdrawing = false; lastError = nil
            let fileFailure = removeFiles()
            snapshot.phase = fileFailure == nil ? .stopped : .failed
            snapshot.isActive = false
            snapshot.detail = "本次 PF 规则和相关 TCP 状态已结束，已释放本次启用引用；其他 PF 规则保持原状。"
                + (fileFailure.map { "仅恢复文件清理失败：\($0)" } ?? "")
            log(snapshot.detail)
        } catch {
            withdrawing = true
            snapshot.phase = .failed; snapshot.isActive = true
            snapshot.detail = "PF 清理尚未确认：\(error.localizedDescription)。保留出口并自动重试。"
            if lastError != snapshot.detail { log(snapshot.detail); lastError = snapshot.detail }
        }
    }

    var recoveryMessage: String {
        if !hasResources, let directory {
            return "本次 PF 规则和启用引用已清理；仅恢复文件尚未清理。管理员恢复记录：\(directory.path)。"
        }
        return "PF 清理未完成，已保留虚拟出口。管理员恢复记录：\(directory?.path ?? "未建立")。"
    }

    private func prepareFiles(_ plan: PFTestPlan) throws {
        let root = try PrivateRuntimeDirectory.create(parent: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
                                                     prefix: "campuslink-pf.")
        directory = root
        do {
            try Data(plan.rules.utf8).write(to: root.fileURL("rules.pf"), options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.fileURL("rules.pf").path)
        } catch { removeFiles(); throw error }
    }

    private func journal() throws {
        guard let directory, let plan else { return }
        // Root-owned 0700 directory; never expose the PF token to the UI log.
        let record: [String: Any] = ["anchor": plan.anchorName, "token": token ?? "", "rulesLoaded": rulesLoaded,
                                      "enableReferenceUncertain": enableReferenceUncertain, "workerPID": Int(getpid()),
                                      "networkResources": networkRecovery,
                                      "target": plan.configuration.targetAddress,
                                      "exits": plan.configuration.exits.map { ["interface": $0.interfaceName, "address": $0.address] }]
        let path = try directory.fileURL("recovery.json")
        try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.fileURL("recovery.json").path)
    }

    private func journalStopProgress() {
        do { try journal() }
        catch {
            // Rule/token ownership already changed in PF. A file failure must
            // not undo that confirmed state or prevent the remaining teardown.
            log("PF 恢复记录更新失败：\(error.localizedDescription)；继续撤销本次 PF 资源，保留恢复目录记录。")
        }
    }

    @discardableResult
    private func removeFiles() -> String? {
        guard let directory else { return nil }
        do {
            try directory.remove()
            self.directory = nil
            return nil
        } catch {
            let failure = "\(error.localizedDescription)；恢复目录：\(directory.path)。"
            log("PF 专用恢复文件清理失败，已保留恢复记录：\(failure)")
            return failure
        }
    }

    private func rulesAreEmpty(_ output: String) -> Bool {
        output.components(separatedBy: .newlines).allSatisfy { line in
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.isEmpty || value == "No ALTQ support in kernel" || value == "ALTQ related functions disabled"
        }
    }
}
