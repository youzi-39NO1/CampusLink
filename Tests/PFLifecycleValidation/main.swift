import CampusNetwork
import Darwin
import Foundation

var passed = 0
var failed = 0
func require(_ condition: @autoclosure () -> Bool, _ detail: String) throws {
    if !condition() { throw NetworkError(detail) }
}
func check(_ name: String, _ operation: () throws -> Void) {
    do { try operation(); passed += 1; print("PASS \(name)") }
    catch { failed += 1; print("FAIL \(name): \(error.localizedDescription)") }
}
func rejects(_ operation: () throws -> Void) throws {
    var rejected = false
    do { try operation() } catch { rejected = true }
    try require(rejected, "应抛出失败")
}
func makePlan() throws -> PFTestPlan {
    try PFTestPlan(configuration: PFTestConfiguration(
        targetAddress: "1.1.1.1", originalInterface: "en0", originalAddress: "192.168.31.10",
        netmask: "255.255.255.0", gateway: "192.168.10.1",
        exits: [FlowExit(interfaceName: "feth100", address: "192.168.10.100"),
                FlowExit(interfaceName: "feth102", address: "192.168.10.101")]))
}

/// A strict in-memory pfctl simulator. No Process, sudo, socket, pf device or
/// network command is used by this runner. Every accepted mutation is scoped
/// to this test's freshly generated anchor or opaque enable reference.
final class FakePF {
    let plan: PFTestPlan
    let token = "12345678901234567890"
    var commands: [[String]] = []
    var logs: [String] = []
    var hasHooks = true
    var collision = false
    var natLoaded = false
    var rulesLoaded = false
    var enabledReference = false
    var relatedStates = false
    var failLoadOnce = false
    var failFlushNATOnce = false
    var failFlushRulesOnce = false
    var failReleaseOnce = false
    var failStateReadOnce = false
    var failParseOnce = false
    var invalidEnableOutput = false
    var omitReadbackLabels = false
    var restrictDirectoryAfterRelease = false
    var rulesPath: URL?
    var workingDirectory: URL? { rulesPath?.deletingLastPathComponent() }

    init(_ plan: PFTestPlan) { self.plan = plan }

    var mutationCommands: [[String]] {
        commands.filter { $0 == ["-E"] || $0.first == "-X" || ($0.first == "-a" && ($0.contains("-f") || $0.contains("-F"))) }
    }
    func numberOf(_ command: [String]) -> Int { commands.filter { $0 == command }.count }

    func run(_ arguments: [String]) throws -> String {
        commands.append(arguments)
        if arguments == ["-s", "nat"] { return hasHooks ? "nat-anchor \"com.apple/*\" all\n" : "" }
        if arguments == ["-s", "rules"] { return hasHooks ? "anchor \"com.apple/*\" all\n" : "" }
        if arguments == ["-s", "states"] {
            if failStateReadOnce { failStateReadOnce = false; throw NetworkError("simulated PF state read failure") }
            return relatedStates ? "all tcp 192.168.31.10:50100 (192.168.10.100:50100) -> 1.1.1.1:443 ESTABLISHED:ESTABLISHED\n" : ""
        }
        if arguments == ["-E"] {
            try require(!enabledReference, "只允许获得一次本次引用")
            enabledReference = true
            return invalidEnableOutput ? "pf enabled\nToken : unexpected-format\n" : "pf enabled\nToken : \(token)\n"
        }
        if arguments == ["-X", token] {
            try require(enabledReference, "只能释放持有的引用")
            if failReleaseOnce { failReleaseOnce = false; throw NetworkError("simulated PF reference release failure") }
            enabledReference = false
            if restrictDirectoryAfterRelease, let workingDirectory {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: workingDirectory.path)
            }
            return ""
        }
        if arguments.count == 5, arguments[0] == "-n", arguments[1] == "-a", arguments[2] == plan.anchorName, arguments[3] == "-f" {
            rulesPath = URL(fileURLWithPath: arguments[4])
            let storedRules = try String(contentsOf: rulesPath!, encoding: .utf8)
            try require(storedRules == plan.rules, "解析前规则必须已落盘且与plan相符")
            if failParseOnce { failParseOnce = false; throw NetworkError("simulated PF parser rejection") }
            return ""
        }
        if arguments.count == 4, arguments[0] == "-a", arguments[1] == plan.anchorName {
            if arguments[2] == "-s", arguments[3] == "nat" {
                return collision || natLoaded ? "nat tag \"\(plan.packetTag)\"\n" : ""
            }
            if arguments[2] == "-s", arguments[3] == "rules" {
                return collision || rulesLoaded ? (omitReadbackLabels ? "pass out\n" : plan.ruleLabels.map { "pass label \"\($0)\"" }.joined(separator: "\n") + "\n") : ""
            }
            if arguments[2] == "-f" {
                try require(enabledReference && arguments[3] == rulesPath?.path, "加载必须持有引用且使用已解析规则文件")
                // A failing transaction may already have mutated kernel state.
                natLoaded = true; rulesLoaded = true
                if failLoadOnce { failLoadOnce = false; throw NetworkError("simulated partial PF rule load") }
                return ""
            }
            if arguments[2] == "-F", arguments[3] == "nat" {
                if failFlushNATOnce { failFlushNATOnce = false; throw NetworkError("simulated NAT withdrawal failure") }
                natLoaded = false
                return ""
            }
            if arguments[2] == "-F", arguments[3] == "rules" {
                if failFlushRulesOnce { failFlushRulesOnce = false; throw NetworkError("simulated filter withdrawal failure") }
                rulesLoaded = false
                return ""
            }
        }
        throw NetworkError("禁止或未知的 PF 命令：\(arguments.joined(separator: " "))")
    }

    func lifecycle() -> PFTestLifecycle {
        PFTestLifecycle(run: { try self.run($0) }, log: { self.logs.append($0) })
    }

    func assertNoGlobalMutations() throws {
        for command in commands {
            try require(!command.contains("-d") && !command.contains("-e") && !command.contains("-k") && !command.contains("-K"), "禁止全局禁用或kill PF状态")
            if let modifierIndex = command.firstIndex(of: "-F") {
                try require(modifierIndex + 1 < command.count && ["nat", "rules"].contains(command[modifierIndex + 1]), "禁止全局或state/table flush")
                try require(Array(command.prefix(2)) == ["-a", plan.anchorName], "flush必须限定本次anchor")
            }
            if command.contains("-f"), !command.contains("-n") {
                try require(Array(command.prefix(2)) == ["-a", plan.anchorName], "规则加载必须限定本次anchor")
            }
        }
    }

    /// Test-only cleanup for a failed assertion; never issues PF commands.
    func removeTestFiles() { if let workingDirectory { try? FileManager.default.removeItem(at: workingDirectory) } }
}

check("正常启动/停止严格撤销本次规则后释放引用") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    let lifecycle = fake.lifecycle()
    let commandID = UUID()
    try lifecycle.start(fake.plan, commandID: commandID)
    try require(lifecycle.hasResources && lifecycle.snapshot.isActive && lifecycle.snapshot.phase == .running, "加载后必须报告持有资源")
    try require(lifecycle.snapshot.commandID == commandID && fake.enabledReference && fake.natLoaded && fake.rulesLoaded, "完整启动状态")
    let directory = fake.workingDirectory!
    let journalURL = directory.appendingPathComponent("recovery.json")
    let journal = try JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as! [String: Any]
    try require(journal["anchor"] as? String == fake.plan.anchorName && journal["token"] as? String == fake.token, "恢复记录必须准确")
    let mode = (try FileManager.default.attributesOfItem(atPath: journalURL.path)[.posixPermissions] as? NSNumber)?.intValue
    try require(mode == 0o600, "token恢复记录必须仅owner可读写")
    let enableURL = directory.appendingPathComponent("enable-output.txt")
    let enableOutput = try String(contentsOf: enableURL, encoding: .utf8)
    let enableMode = (try FileManager.default.attributesOfItem(atPath: enableURL.path)[.posixPermissions] as? NSNumber)?.intValue
    try require(enableOutput.contains(fake.token) && enableMode == 0o600, "原始-E输出仅供owner诊断")
    let mutationsBeforePoll = fake.mutationCommands.count
    lifecycle.poll(force: true)
    try require(lifecycle.snapshot.phase == .running && !lifecycle.isStopping && fake.mutationCommands.count == mutationsBeforePoll, "运行巡检只读检查hooks和自身规则")
    lifecycle.requestStop()
    try require(!lifecycle.hasResources && !lifecycle.snapshot.isActive && lifecycle.snapshot.phase == .stopped, "停止后不得残留资源")
    try require(!fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded && !FileManager.default.fileExists(atPath: directory.path), "停止后完成引用/规则/文件清理")
    let tail = Array(fake.commands.suffix(6))
    try require(tail == [["-a", fake.plan.anchorName, "-F", "nat"], ["-a", fake.plan.anchorName, "-F", "rules"], ["-a", fake.plan.anchorName, "-s", "nat"], ["-a", fake.plan.anchorName, "-s", "rules"], ["-s", "states"], ["-X", fake.token]], "必须按撤NAT、撤filter、读回、等state、释token顺序")
    try require(fake.logs.allSatisfy { !$0.contains(fake.token) }, "不得将私有PF token写入UI日志")
    try fake.assertNoGlobalMutations()
}
check("主挂点缺失和已有anchor冲突均不触发变更") {
    for hasHooks in [false, true] {
        let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
        fake.hasHooks = hasHooks; fake.collision = hasHooks
        let lifecycle = fake.lifecycle()
        try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
        try require(!lifecycle.hasResources && fake.mutationCommands.isEmpty && fake.rulesPath == nil, "前置检查失败不得创建PF资源")
        try fake.assertNoGlobalMutations()
    }
}
check("离线解析失败删除工作目录且不启用PF") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    fake.failParseOnce = true
    let lifecycle = fake.lifecycle()
    try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
    try require(!lifecycle.hasResources && !fake.enabledReference && fake.mutationCommands.isEmpty, "解析失败不得修改PF")
    try require(fake.workingDirectory != nil && !FileManager.default.fileExists(atPath: fake.workingDirectory!.path), "解析失败不得泄漏专用目录")
    try fake.assertNoGlobalMutations()
}
check("部分加载失败立即回滚本次引用和两类规则") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    fake.failLoadOnce = true
    let lifecycle = fake.lifecycle()
    try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
    try require(!lifecycle.hasResources && !fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded, "部分加载失败也必须完成清理")
    try require(lifecycle.snapshot.phase == .failed && !lifecycle.snapshot.isActive, "失败应可见且不再占用资源")
    try require(fake.numberOf(["-X", fake.token]) == 1, "只释放本次一次引用")
    try fake.assertNoGlobalMutations()
}
check("规则读回不符按部分加载失败清理") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    fake.omitReadbackLabels = true
    let lifecycle = fake.lifecycle()
    try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
    try require(!lifecycle.hasResources && !fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded, "读回不符不得标记成功")
    try fake.assertNoGlobalMutations()
}
check("相关状态存续期间保留出口资源直到自然结束") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    let lifecycle = fake.lifecycle()
    try lifecycle.start(fake.plan, commandID: UUID())
    fake.relatedStates = true
    lifecycle.requestStop()
    try require(lifecycle.hasResources && lifecycle.snapshot.isActive && lifecycle.snapshot.phase == .stopping, "相关state存在必须阻止worker清理出口")
    try require(!fake.natLoaded && !fake.rulesLoaded && fake.enabledReference, "先撤规则仍保留引用和出口")
    try require(fake.numberOf(["-X", fake.token]) == 0, "不得提前释放引用")
    try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
    lifecycle.poll(force: true)
    try require(fake.numberOf(["-a", fake.plan.anchorName, "-F", "nat"]) == 1, "等待state时不应重复刷新已撤规则")
    fake.relatedStates = false
    lifecycle.poll(force: true)
    try require(!lifecycle.hasResources && !fake.enabledReference && lifecycle.snapshot.phase == .stopped, "state自然清空后可完成停止")
    try fake.assertNoGlobalMutations()
}
check("运行期间挂点或自身规则被移除会转撤销并等待状态") {
    for changedResource in ["hooks", "nat", "filter"] {
        let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
        let lifecycle = fake.lifecycle()
        lifecycle.setNetworkRecovery(["bridge": "bridge150", "interfaces": ["feth100", "feth101", "feth102", "feth103"]])
        try lifecycle.start(fake.plan, commandID: UUID())
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: fake.workingDirectory!.appendingPathComponent("recovery.json"))) as! [String: Any]
        let resources = record["networkResources"] as? [String: Any]
        try require(resources?["bridge"] as? String == "bridge150" && (resources?["interfaces"] as? [String])?.count == 4, "恢复记录必须包含worker拥有的网络资源")
        switch changedResource {
        case "hooks": fake.hasHooks = false
        case "nat": fake.natLoaded = false
        default: fake.rulesLoaded = false
        }
        fake.relatedStates = true
        lifecycle.poll(force: true)
        try require(lifecycle.hasResources && lifecycle.isStopping && lifecycle.snapshot.phase == .failed && lifecycle.snapshot.isActive, "\(changedResource)丢失必须进入停止路径且保留出口")
        try require(fake.enabledReference && fake.numberOf(["-X", fake.token]) == 0, "巡检失败不得提前释放引用")
        lifecycle.poll(force: true)
        try require(lifecycle.hasResources && lifecycle.isStopping && lifecycle.snapshot.phase == .stopping, "撤销后相关state存在继续保留资源")
        try require(!fake.natLoaded && !fake.rulesLoaded && fake.enabledReference, "外部修改之后仍只撤销自身规则")
        fake.relatedStates = false
        lifecycle.poll(force: true)
        try require(!lifecycle.hasResources && !lifecycle.isStopping && !fake.enabledReference, "state消失后才完成清理")
        try fake.assertNoGlobalMutations()
    }
}
check("NAT或filter撤销失败保留资源并允许自动重试") {
    for failNAT in [true, false] {
        let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
        let lifecycle = fake.lifecycle()
        try lifecycle.start(fake.plan, commandID: UUID())
        fake.failFlushNATOnce = failNAT; fake.failFlushRulesOnce = !failNAT
        lifecycle.requestStop()
        try require(lifecycle.hasResources && lifecycle.snapshot.isActive && lifecycle.snapshot.phase == .failed, "撤销失败必须保留出口和恢复信息")
        try require(fake.enabledReference && fake.numberOf(["-X", fake.token]) == 0, "撤规则失败不得释放token")
        try require(FileManager.default.fileExists(atPath: fake.workingDirectory!.appendingPathComponent("recovery.json").path), "失败时必须留恢复记录")
        lifecycle.poll(force: true)
        try require(!lifecycle.hasResources && !fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded, "下一次poll应完成重试清理")
        try fake.assertNoGlobalMutations()
    }
}
check("PF state读取失败不能当作已清空") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    let lifecycle = fake.lifecycle()
    try lifecycle.start(fake.plan, commandID: UUID())
    fake.failStateReadOnce = true
    lifecycle.requestStop()
    try require(lifecycle.hasResources && lifecycle.snapshot.phase == .failed && fake.enabledReference, "未知state必须保留出口")
    lifecycle.poll(force: true)
    try require(!lifecycle.hasResources && !fake.enabledReference, "状态成功读取后才能释放")
    try fake.assertNoGlobalMutations()
}
check("引用释放失败保留相同token重试且不会重复撤规则") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    let lifecycle = fake.lifecycle()
    try lifecycle.start(fake.plan, commandID: UUID())
    fake.failReleaseOnce = true
    lifecycle.requestStop()
    try require(lifecycle.hasResources && lifecycle.snapshot.isActive && fake.enabledReference, "-X失败仍然持有原引用")
    let recovery = try JSONSerialization.jsonObject(with: Data(contentsOf: fake.workingDirectory!.appendingPathComponent("recovery.json"))) as! [String: Any]
    try require(recovery["token"] as? String == fake.token, "-X失败不得提前清空token")
    lifecycle.poll(force: true)
    try require(!lifecycle.hasResources && !fake.enabledReference && fake.numberOf(["-X", fake.token]) == 2, "使用同一token重试")
    try require(fake.numberOf(["-a", fake.plan.anchorName, "-F", "nat"]) == 1 && fake.numberOf(["-a", fake.plan.anchorName, "-F", "rules"]) == 1, "引用重试不得重撤规则")
    lifecycle.requestStop(); lifecycle.poll(force: true)
    try require(fake.numberOf(["-X", fake.token]) == 2, "清理完成后不可再次释放")
    try fake.assertNoGlobalMutations()
}
check("启用成功但token不明保留恢复记录不假装完成") {
    let fake = FakePF(try makePlan()); defer { fake.removeTestFiles() }
    fake.invalidEnableOutput = true
    let lifecycle = fake.lifecycle()
    try rejects { try lifecycle.start(fake.plan, commandID: UUID()) }
    try require(lifecycle.hasResources && lifecycle.snapshot.isActive && lifecycle.snapshot.phase == .failed, "未知引用归属必须保留恢复状态")
    try require(fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded, "未加载规则但启用引用仍可能存在")
    let recoveryURL = fake.workingDirectory!.appendingPathComponent("recovery.json")
    let record = try JSONSerialization.jsonObject(with: Data(contentsOf: recoveryURL)) as! [String: Any]
    try require(record["enableReferenceUncertain"] as? Bool == true && record["token"] as? String == "", "恢复记录必须明确token未知")
    lifecycle.requestStop(); lifecycle.poll(force: true)
    try require(lifecycle.hasResources && lifecycle.snapshot.isActive && FileManager.default.fileExists(atPath: recoveryURL.path), "无法确认引用时继续保留记录和出口")
    try require(fake.commands.filter { $0.first == "-X" }.isEmpty && fake.numberOf(["-E"]) == 1, "不可猜token释放或再次增加引用")
    try fake.assertNoGlobalMutations()
}
check("引用已释放后恢复文件失败不误报PF活跃并可重试清理") {
    let fake = FakePF(try makePlan())
    defer {
        if let directory = fake.workingDirectory {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        fake.removeTestFiles()
    }
    let lifecycle = fake.lifecycle()
    try lifecycle.start(fake.plan, commandID: UUID())
    let directory = fake.workingDirectory!
    let journalURL = directory.appendingPathComponent("recovery.json")
    fake.restrictDirectoryAfterRelease = true
    lifecycle.requestStop()
    try require(!lifecycle.hasResources && !lifecycle.snapshot.isActive && !lifecycle.isStopping,
                "文件失败不得把已结束的PF资源标为活跃或保留出口")
    try require(!fake.enabledReference && !fake.natLoaded && !fake.rulesLoaded,
                "即使恢复记录无法更新也必须完成PF规则和引用释放")
    try require(lifecycle.snapshot.phase == .failed && lifecycle.snapshot.detail.contains("仅恢复文件清理失败"),
                "文件失败应单独可见")
    try require(FileManager.default.fileExists(atPath: journalURL.path), "文件清理失败时必须保留恢复记录")
    try require(lifecycle.recoveryMessage.contains("仅恢复文件尚未清理") && lifecycle.recoveryMessage.contains(directory.path),
                "保留目录归属且准确区分文件与PF资源")
    try require(fake.logs.contains { $0.contains("PF 恢复记录更新失败") }, "恢复文件更新失败必须记录")
    lifecycle.requestStop()
    try require(lifecycle.snapshot.phase == .failed && fake.numberOf(["-X", fake.token]) == 1,
                "目录仍不可清理时重试不得再次释放引用")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    lifecycle.requestStop()
    try require(lifecycle.snapshot.phase == .stopped && !lifecycle.snapshot.isActive && !lifecycle.hasResources,
                "目录恢复后应完成剩余文件清理")
    try require(!FileManager.default.fileExists(atPath: directory.path) && fake.numberOf(["-X", fake.token]) == 1,
                "重试仅移除保留的恢复文件，不得重复释放PF引用")
    try fake.assertNoGlobalMutations()
}

print("PF lifecycle validation: \(passed) passed; \(failed) failed")
exit(failed == 0 ? 0 : 1)
