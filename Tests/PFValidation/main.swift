import CampusNetwork
import Darwin
import Foundation

let identifier = UUID(uuidString: "2E69A793-3A68-47A1-95E6-5EE1C44E175B")!
func sample(target: String = "1.1.1.1", originalInterface: String = "en0", originalAddress: String = "192.168.31.10",
            netmask: String = "255.255.255.0", gateway: String = "192.168.10.1", exits: [FlowExit]? = nil) -> PFTestConfiguration {
    PFTestConfiguration(sessionID: identifier, targetAddress: target, originalInterface: originalInterface,
                        originalAddress: originalAddress, netmask: netmask, gateway: gateway,
                        exits: exits ?? [FlowExit(interfaceName: "feth100", address: "192.168.10.100"),
                                         FlowExit(interfaceName: "feth102", address: "192.168.10.101")])
}

if CommandLine.arguments.dropFirst() == ["--print-rules"] {
    do { print(try PFTestPlan(configuration: sample()).rules, terminator: ""); exit(0) }
    catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
}
guard CommandLine.arguments.count == 1 else { fputs("用法：PFValidation [--print-rules]\n", stderr); exit(2) }

var passed = 0
var failed = 0
func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw NetworkError(message) }
}
func check(_ name: String, _ operation: () throws -> Void) {
    do { try operation(); passed += 1; print("PASS \(name)") }
    catch { failed += 1; print("FAIL \(name): \(error.localizedDescription)") }
}
func rejects(_ operation: () throws -> Void) throws {
    var rejected = false
    do { try operation() } catch { rejected = true }
    try require(rejected, "应拒绝无效 PF 参数")
}

check("仅生成单目标 TCP NAT 与固定源地址路由") {
    let plan = try PFTestPlan(configuration: sample())
    let lines = plan.rules.split(separator: "\n")
    try require(lines.count == 3, "应有一条 NAT 和两条路由规则")
    try require(lines.allSatisfy { $0.contains("inet proto tcp") && $0.contains(" to 1.1.1.1 ") }, "必须限定IPv4 TCP单目标")
    try require(lines[0].contains("from 192.168.31.10") && lines[0].contains("{ 192.168.10.100, 192.168.10.101 } round-robin"), "源池只轮询一次")
    try require(lines[1].contains("route-to (feth100 192.168.10.1)") && lines[1].contains("from 192.168.10.100"), "首出口地址与接口配对")
    try require(lines[2].contains("route-to (feth102 192.168.10.1)") && lines[2].contains("from 192.168.10.101"), "次出口地址与接口配对")
    try require(lines.dropFirst().allSatisfy { $0.contains("flags S/SA") && $0.contains("tagged \"\(plan.packetTag)\"") && $0.contains("keep state (floating, max 128,") }, "只由SYN建有标记的浮动状态")
    for option in ["tcp.first 30", "tcp.opening 15", "tcp.established 15", "tcp.closing 3", "tcp.finwait 3", "tcp.closed 3"] {
        try require(lines.dropFirst().allSatisfy { $0.contains(option) }, "每条状态必须设置短空闲超时 \(option)")
    }
}
check("anchor 标签仅由规范 UUID 派生") {
    let plan = try PFTestPlan(configuration: sample())
    try require(plan.anchorName == "com.apple/000.CampusLink.2e69a793-3a68-47a1-95e6-5ee1c44e175b", "固定 anchor 路径")
    try require(plan.ruleLabels.count == 2 && plan.ruleLabels[0] != plan.ruleLabels[1], "出口标签区分")
    try require(plan.packetTag.utf8.count < 64 && plan.ruleLabels.allSatisfy { $0.utf8.count < 64 }, "标记长度")
    let second = PFTestConfiguration(targetAddress: "1.1.1.1", originalInterface: "en0", originalAddress: "192.168.31.10", netmask: "255.255.255.0", gateway: "192.168.10.1", exits: sample().exits)
    let secondPlan = try PFTestPlan(configuration: second)
    try require(secondPlan.anchorName != plan.anchorName, "独立会话不得共享anchor")
}
check("拒绝接口、地址与规则注入") {
    for text in ["en0;id", "en0\npass all", "en0 #", "utun0", "en", "en123456789", "en0\"", "-en0"] {
        try rejects { _ = try PFTestPlan(configuration: sample(originalInterface: text)) }
    }
    for text in ["1.1.1.1\npass all", "1.1.1.1;id", "1.1.1.1/24", "example.org", " 1.1.1.1", "1.01.1.1", "1.1.1.1 port 22", "1.1.1.1\"", "::1"] {
        try rejects { _ = try PFTestPlan(configuration: sample(target: text)) }
        try rejects { _ = try PFTestPlan(configuration: sample(originalAddress: text)) }
        try rejects { _ = try PFTestPlan(configuration: sample(gateway: text)) }
    }
}
check("拒绝本机、网关、出口、网络与广播目标") {
    for target in ["127.0.0.1", "127.2.3.4", "169.254.1.1", "0.0.0.0", "0.2.3.4", "224.0.0.1", "255.255.255.255", "192.168.31.10", "192.168.10.1", "192.168.10.100", "192.168.10.101", "192.168.10.0", "192.168.10.255"] {
        try rejects { _ = try PFTestPlan(configuration: sample(target: target)) }
    }
    try rejects { _ = try PFTestPlan(configuration: sample(target: "10.37.129.2"), localAddresses: ["10.37.129.2"]) }
}
check("恰好两个不重名的专用出口") {
    let exits = sample().exits
    for value in [[], Array(exits.prefix(1)), exits + [FlowExit(interfaceName: "feth104", address: "192.168.10.102")], [exits[0], exits[0]], [exits[0], FlowExit(interfaceName: "feth102", address: exits[0].address)]] {
        try rejects { _ = try PFTestPlan(configuration: sample(exits: value)) }
    }
    for name in ["en0", "feth101", ExitConfiguration.interfaceName(for: CampusConstants.maxExitCount), "feth100\npass all", "feth100;id", "feth100\""] {
        try rejects { _ = try PFTestPlan(configuration: sample(exits: [exits[0], FlowExit(interfaceName: name, address: "192.168.10.101")])) }
    }
    _ = try PFTestPlan(configuration: sample(exits: [FlowExit(interfaceName: ExitConfiguration.interfaceName(for: CampusConstants.maxExitCount - 2), address: "192.168.10.100"),
                                                  FlowExit(interfaceName: ExitConfiguration.interfaceName(for: CampusConstants.maxExitCount - 1), address: "192.168.10.101")]))
}
check("出口必须位于同一网关子网的可用地址") {
    for address in ["192.168.11.101", "192.168.10.0", "192.168.10.255", "192.168.10.1", "169.254.1.1", "127.0.0.1", "192.168.10.101\npass all"] {
        try rejects { _ = try PFTestPlan(configuration: sample(exits: [sample().exits[0], FlowExit(interfaceName: "feth102", address: address)])) }
    }
    for mask in ["255.0.255.0", "0.0.0.0", "255.255.255.254", "255.255.255.0\npass all"] {
        try rejects { _ = try PFTestPlan(configuration: sample(netmask: mask)) }
    }
    for original in ["192.168.10.1", "192.168.10.100", "192.168.10.101"] {
        try rejects { _ = try PFTestPlan(configuration: sample(originalAddress: original)) }
    }
}
check("请求 Codable 往返及 UUID 拒绝任意 anchor 文本") {
    let original = sample()
    let data = try JSONEncoder().encode(original)
    let restored = try JSONDecoder().decode(PFTestConfiguration.self, from: data)
    try require(restored == original, "请求往返")
    var invalid = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    invalid["sessionID"] = "../../com.apple/pass-all"
    let invalidData = try JSONSerialization.data(withJSONObject: invalid)
    try rejects { _ = try JSONDecoder().decode(PFTestConfiguration.self, from: invalidData) }
}
check("只接受根规则中的精确无条件 Apple 挂点") {
    let nat = "nat-anchor \"com.apple/*\" all\nrdr-anchor \"com.apple/*\" all\n"
    let filter = "anchor \"com.apple/*\" all\n"
    try require(PFTestInspection.hasRequiredAnchors(nat: nat, filter: filter), "系统默认挂点")
    try require(PFTestInspection.hasRequiredAnchors(nat: "  nat-anchor \"com.apple/*\"  \n", filter: "\tanchor \"com.apple/*\"\n"), "允许等价空白及省略all")
    for invalid in ["", "# nat-anchor \"com.apple/*\" all", "nat-anchor \"com.apple/*/nested\" all", "nat-anchor \"com.apple/other\" all", "nat-anchor \"com.apple/*\" on en0 all", "nat-anchor \"com.apple/*\" inet proto udp all", "nat-anchor \"com.apple/*\" all extra"] {
        try require(!PFTestInspection.hasRequiredAnchors(nat: invalid, filter: filter), "错误NAT挂点不得接受")
    }
    for invalid in ["", "# anchor \"com.apple/*\" all", "anchor \"com.apple/other\" all", "anchor \"com.apple/*\" on en0 all", "anchor \"com.apple/*\" proto udp all", "nat-anchor \"com.apple/*\" all"] {
        try require(!PFTestInspection.hasRequiredAnchors(nat: nat, filter: invalid), "错误filter挂点不得接受")
    }
}
check("实际目标路由仅接受唯一 en 接口") {
    let route = "   route to: 1.1.1.1\ndestination: default\n    gateway: 192.168.31.1\n  interface: en16\n      flags: <UP,GATEWAY,DONE>\n"
    let actual = try PFTestInspection.routeInterface(output: route)
    try require(actual == "en16", "提取实际出站网卡")
    for invalid in ["", "route: not in table", " interface: utun4\n", "interface: lo0\n", "interface: en\n", "interface: en123456789\n", "interface: en0;id\n", "interface: en0 extra\n", "interface: en0\ninterface: en1\n", "interface: en0\ninterface: utun4\n"] {
        try rejects { _ = try PFTestInspection.routeInterface(output: invalid) }
    }
}
check("IPv4 精确匹配含 PF 和 netstat 端口形式") {
    for text in ["1.1.1.1", "all tcp 192.168.31.10:45678 -> 1.1.1.1:443 ESTABLISHED:ESTABLISHED", "tcp4 0 0 192.168.31.10.45678 1.1.1.1.443 ESTABLISHED", "(1.1.1.1:443)", "[1.1.1.1]:443", "::ffff:1.1.1.1.443", "1.1.1.1.*"] {
        try require(PFTestInspection.containsAddress(in: text, address: "1.1.1.1"), "应识别端点 \(text)")
    }
    for text in ["11.1.1.1:443", "1.1.1.10.443", "1.1.1.1.example.org", "host1.1.1.1", "1.1.1.1x", "1.1.1.1.443.5", "1.1.1.1:443x", ""] {
        try require(!PFTestInspection.containsAddress(in: text, address: "1.1.1.1"), "不得匹配地址片段 \(text)")
    }
    try require(!PFTestInspection.containsAddress(in: "1.1.1.1", address: "1.1.1.1\npass all"), "拒绝无效待查地址")
}
check("停止检查保守等待所有相关 NAT 前后状态") {
    let plan = try PFTestPlan(configuration: sample())
    let states = [
        "all tcp 192.168.31.10:50101 (192.168.10.100:50101) -> 1.1.1.1:443 ESTABLISHED:ESTABLISHED",
        "all tcp 192.168.10.101:50102 -> 1.1.1.1:80 FIN_WAIT_2:FIN_WAIT_2",
        "all tcp 1.1.1.1:443 <- 192.168.31.10:50103 ESTABLISHED:ESTABLISHED",
        "all udp 192.168.31.10:50104 -> 1.1.1.1:53 MULTIPLE:MULTIPLE"
    ]
    for state in states {
        try require(PFTestInspection.hasRelatedStates(output: state, plan: plan), "不得误报相关状态已清空")
    }
    for unrelated in ["", "all tcp 192.168.31.100:50101 -> 1.1.1.1:443 ESTABLISHED:ESTABLISHED", "all tcp 192.168.31.10:50101 -> 11.1.1.1:443 ESTABLISHED:ESTABLISHED", "all tcp 192.168.10.100:50101 -> 8.8.8.8:443 ESTABLISHED:ESTABLISHED"] {
        try require(!PFTestInspection.hasRelatedStates(output: unrelated, plan: plan), "不应等待无关状态")
    }
}
check("启动前发现各类既有目标 TCP 状态") {
    for state in ["ESTABLISHED", "SYN_SENT", "FIN_WAIT_1", "TIME_WAIT", "CLOSED"] {
        let output = "Active Internet connections (including servers)\nProto Recv-Q Send-Q Local Address Foreign Address (state)\ntcp4 0 0 192.168.31.10.50101 1.1.1.1.443 \(state)\n"
        try require(PFTestInspection.hasTCPConnections(output: output, target: "1.1.1.1"), "保守发现既有TCP \(state)")
    }
    try require(PFTestInspection.hasTCPConnections(output: "tcp6 0 0 ::ffff:192.168.31.10.50101 ::ffff:1.1.1.1.443 ESTABLISHED", target: "1.1.1.1"), "IPv4映射TCP也必须检查")
    try require(PFTestInspection.hasTCPConnections(output: "tcp4 0 0 1.1.1.1.80 *.* LISTEN", target: "1.1.1.1"), "检查所有端点，避免依赖固定列宽")
    for unrelated in ["", "tcp4 0 0 192.168.31.10.50101 11.1.1.1.443 ESTABLISHED", "udp4 0 0 192.168.31.10.50101 1.1.1.1.53", "example 1.1.1.1:443", "Proto Recv-Q Send-Q Local Address Foreign Address (state)"] {
        try require(!PFTestInspection.hasTCPConnections(output: unrelated, target: "1.1.1.1"), "非目标TCP不得误判")
    }
}
check("PF enable Token 只接受唯一完整 UInt64") {
    for (output, expected) in [("pf enabled\nToken : 18446744073709551615\n", UInt64.max), ("Token: 42", UInt64(42)), ("Token : 0", UInt64(0))] {
        let actual = try PFTestInspection.enableToken(output: output)
        try require(actual == String(expected), "完整提取启用引用")
    }
    for invalid in ["", "pf enabled", "Token :", "Token: -1", "Token: 18446744073709551616", "Token: 42 trailing", "Token: abc", "Token: 42\nToken: 43", "Token: 42\nToken: invalid", "Token 42", "Some Token: 42"] {
        try rejects { _ = try PFTestInspection.enableToken(output: invalid) }
    }
}
check("PF 启停命令 Codable 往返及未知动作拒绝") {
    for action in [PFTestCommand.Action.start, .stop] {
        let value = PFTestCommand(id: identifier, action: action, targetAddress: action == .start ? "1.1.1.1" : nil)
        let data = try JSONEncoder().encode(value)
        let restored = try JSONDecoder().decode(PFTestCommand.self, from: data)
        try require(restored.id == value.id && restored.action == value.action && restored.targetAddress == value.targetAddress, "命令字段不得在IPC中丢失")
    }
    let invalid = Data("{\"id\":\"\(identifier.uuidString)\",\"action\":\"flush-global\",\"targetAddress\":\"1.1.1.1\"}".utf8)
    try rejects { _ = try JSONDecoder().decode(PFTestCommand.self, from: invalid) }
}
check("PF 状态 Codable 保留失败时的资源占用状态") {
    for phase in [PFTestPhase.idle, .starting, .running, .stopping, .stopped, .failed] {
        let value = PFTestSnapshot(phase: phase, commandID: identifier, isActive: phase != .idle && phase != .stopped,
                                   targetAddress: "1.1.1.1", exits: sample().exits, detail: "测试状态：\(phase.label)")
        let data = try JSONEncoder().encode(value)
        let restored = try JSONDecoder().decode(PFTestSnapshot.self, from: data)
        try require(restored.phase == value.phase && restored.commandID == value.commandID && restored.isActive == value.isActive,
                    "phase/command/active必须独立保留，failed也可持有资源")
        try require(restored.targetAddress == value.targetAddress && restored.exits == value.exits && restored.detail == value.detail,
                    "状态展示字段往返")
    }
}
check("兼容缺少 PF 字段的旧 worker 事件并支持新状态") {
    let legacy = Data(#"{"phase":"running","message":"虚拟出口已创建","pid":123,"cleanupWarnings":[],"exits":[{"index":0,"status":"ready","address":"192.168.10.100","detail":""}]}"#.utf8)
    let decoded = try JSONDecoder().decode(WorkerEvent.self, from: legacy)
    try require(decoded.phase == .running && decoded.pfTest == nil && decoded.exits.count == 1, "旧事件没有pfTest仍应可读")
    let pf = PFTestSnapshot(phase: .failed, commandID: identifier, isActive: true, targetAddress: "1.1.1.1", exits: sample().exits, detail: "保留出口重试")
    let event = WorkerEvent(phase: .stopping, message: "等待状态结束", pid: 456, cleanupWarnings: ["恢复记录已保留"], exits: decoded.exits, pfTest: pf)
    let restored = try JSONDecoder().decode(WorkerEvent.self, from: JSONEncoder().encode(event))
    try require(restored.phase == event.phase && restored.message == event.message && restored.pid == event.pid && restored.exits == event.exits && restored.cleanupWarnings == event.cleanupWarnings, "原worker事件字段不得受影响")
    try require(restored.pfTest?.phase == .failed && restored.pfTest?.isActive == true && restored.pfTest?.commandID == identifier && restored.pfTest?.exits == pf.exits, "新增PF状态随事件完整传递")
}

print("PF validation: \(passed) passed; \(failed) failed")
exit(failed == 0 ? 0 : 1)
