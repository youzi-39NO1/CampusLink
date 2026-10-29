import CampusNetwork
import Darwin
import Foundation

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
    try require(rejected, "应拒绝无效输入")
}
func configured() -> NetworkSettings {
    var value = NetworkSettings(physicalInterface: "en0", gateway: "192.168.10.1")
    for index in value.exits.indices { value.exits[index].address = "192.168.10.\(100 + index)" }
    return value
}

check("十出口默认值和互不重名的二十个接口") {
    let value = NetworkSettings(physicalInterface: "en0")
    try require(value.exits.count == 10 && value.exits.allSatisfy { $0.isEnabled && $0.address.isEmpty }, "默认值")
    try require(CampusConstants.bridgeNameCandidates.count == 100
                && CampusConstants.bridgeNameCandidates.first == "bridge100"
                && CampusConstants.bridgeNameCandidates.last == "bridge199"
                && Set(CampusConstants.bridgeNameCandidates).count == 100, "网桥候选名")
    let names = value.exits.flatMap { [$0.interfaceName, $0.peerName] }
    try require(Set(names).count == 20 && names.first == "feth100" && names.last == "feth119", "接口命名")
    try NetworkValidation.validate(settings: value)
    let subnet = try NetworkValidation.subnet(settings: value)
    try require(subnet == nil, "无地址不得生成路由")
}
check("可变出口数量和自动地址模式") {
    let one = NetworkSettings(physicalInterface: "en0", gateway: "192.168.10.1",
                              exits: [ExitConfiguration(index: 0, addressMode: .automatic)])
    try NetworkValidation.validate(settings: one)
    let oneSubnet = try NetworkValidation.subnet(settings: one)
    try require(oneSubnet == "192.168.10.0/24", "自动模式子网")
    var maximum = NetworkSettings(physicalInterface: "en0", exits: (0..<CampusConstants.maxExitCount).map { ExitConfiguration(index: $0) },
                                  aggregationMode: .aggressive)
    try NetworkValidation.validate(settings: maximum)
    maximum.exits[0].addressMode = .automatic
    maximum.exits[0].address = "192.168.10.20"
    try rejects { try NetworkValidation.validate(settings: maximum) }
}
check("各聚合档位严格验证10/32/128出口容量") {
    let limits: [(AggregationMode, Int)] = [(.lowPower, 10), (.standard, 32), (.aggressive, 128)]
    for (mode, limit) in limits {
        var settings = NetworkSettings(physicalInterface: "en0", exits: (0..<limit).map { ExitConfiguration(index: $0) },
                                       aggregationMode: mode)
        try NetworkValidation.validate(settings: settings)
        settings.exits.append(ExitConfiguration(index: limit))
        try rejects { try NetworkValidation.validate(settings: settings) }
    }
    var settings = NetworkSettings(physicalInterface: "en0", exits: (0..<128).map { ExitConfiguration(index: $0) },
                                   aggregationMode: .aggressive)
    let savedExits = settings.exits
    settings.aggregationMode = .standard
    try rejects { try NetworkValidation.validate(settings: settings) }
    try require(settings.exits == savedExits, "切换档位不能静默删除出口")
    settings.exits = Array(settings.exits.prefix(32))
    try NetworkValidation.validate(settings: settings)
    settings.aggregationMode = .lowPower
    try rejects { try NetworkValidation.validate(settings: settings) }
    settings.exits = Array(settings.exits.prefix(10))
    try NetworkValidation.validate(settings: settings)
}
check("十个静态地址与scope子网") {
    try NetworkValidation.validate(settings: configured())
    let subnet = try NetworkValidation.subnet(settings: configured())
    try require(subnet == "192.168.10.0/24", "子网计算")
}
check("自动候选排除边界、手动和全部本机地址") {
    var settings = NetworkSettings(physicalInterface: "en0", netmask: "255.255.255.248", gateway: "192.168.10.1",
                                   exits: [ExitConfiguration(index: 0, addressMode: .automatic),
                                           ExitConfiguration(index: 1, address: "192.168.10.3")])
    let candidates = try NetworkValidation.automaticCandidates(settings: settings, excluding: ["192.168.10.2", "192.168.10.4", "127.0.0.1"])
    try require(candidates == ["192.168.10.5", "192.168.10.6"], "排除网络、广播、网关、手动及所有本机地址，保持确定顺序")
    settings.exits[1].isEnabled = false
    let disabledManual = try NetworkValidation.automaticCandidates(settings: settings, excluding: ["192.168.10.2", "192.168.10.4"])
    try require(disabledManual == ["192.168.10.3", "192.168.10.5", "192.168.10.6"], "禁用的手动地址可作为候选")
    try rejects { _ = try NetworkValidation.automaticCandidates(settings: settings, excluding: Set((2...6).map { "192.168.10.\($0)" })) }
}
check("自动扫描规模和候选不足在启动前拒绝") {
    var settings = NetworkSettings(physicalInterface: "en0", netmask: "255.255.255.252", gateway: "192.168.10.1",
                                   exits: [ExitConfiguration(index: 0, addressMode: .automatic)])
    let candidates = try NetworkValidation.automaticCandidates(settings: settings, excluding: [])
    try require(candidates == ["192.168.10.2"], "/30 仅一个候选")
    settings.exits.append(ExitConfiguration(index: 1, addressMode: .automatic))
    try rejects { try NetworkValidation.validate(settings: settings) }
    settings.exits.removeLast()
    settings.netmask = "255.255.252.0"
    let large = try NetworkValidation.automaticCandidates(settings: settings, excluding: [])
    try require(large.count == 1_021, "/22 扣除网关后1021个候选")
    settings.netmask = "255.255.248.0"
    try rejects { try NetworkValidation.validate(settings: settings) }
    settings.exits[0].addressMode = .manual
    settings.exits[0].address = "192.168.10.20"
    try NetworkValidation.validate(settings: settings)
    let manual = try NetworkValidation.automaticCandidates(settings: settings, excluding: [])
    try require(manual.isEmpty, "手动模式不生成扫描候选，允许更大子网")
}
check("拒绝接口注入和错误出口结构") {
    for name in ["", "en0; echo injected", "utun0", "en123456789"] {
        var value = configured(); value.physicalInterface = name
        try rejects { try NetworkValidation.validate(settings: value) }
    }
    var value = configured(); value.exits.removeAll()
    try rejects { try NetworkValidation.validate(settings: value) }
    value = configured()
    for index in 10...CampusConstants.maxExitCount { value.exits.append(ExitConfiguration(index: index)) }
    try rejects { try NetworkValidation.validate(settings: value) }
    value = configured(); value.exits[9].index = 0
    try rejects { try NetworkValidation.validate(settings: value) }
    value = configured(); value.exits.swapAt(0, 1)
    try rejects { try NetworkValidation.validate(settings: value) }
    value = configured()
    for index in value.exits.indices { value.exits[index].isEnabled = false }
    try rejects { try NetworkValidation.validate(settings: value) }
}
check("拒绝地址冲突、跨子网及非法单播") {
    for invalid in ["192.168.10.101", "192.168.10.0", "192.168.10.255", "192.168.10.1", "192.168.11.100", "192.168.010.100", "192.168.10.256", "192.168.10", " 192.168.10.100", "0.1.2.3", "127.0.0.1", "224.0.0.1", "169.254.1.2"] {
        var value = configured(); value.exits[0].address = invalid
        try rejects { try NetworkValidation.validate(settings: value) }
    }
    for mask in ["255.0.255.0", "0.0.0.0", "255.255.255.254", "255.255.255.255"] {
        var value = configured(); value.netmask = mask
        try rejects { try NetworkValidation.validate(settings: value) }
    }
}
check("空地址与禁用出口不伪造路由") {
    var value = configured(); value.exits[1].address = ""; value.exits[2].isEnabled = false
    try NetworkValidation.validate(settings: value)
    for index in value.exits.indices { value.exits[index].address = "" }
    value.gateway = ""
    let subnet = try NetworkValidation.subnet(settings: value)
    try require(subnet == nil, "无地址不得生成路由")
}
check("迁移旧双IP设置但不推断额外地址") {
    let data = Data(#"{"physicalInterface":"en0","addressA":"192.168.10.20","addressB":"192.168.10.21","netmask":"255.255.255.0","gateway":"192.168.10.1","port":18797}"#.utf8)
    let value = try JSONDecoder().decode(NetworkSettings.self, from: data)
    try require(value.aggregationMode == .standard, "旧设置迁移为标准模式")
    try require(value.exits.count == 10 && value.exits[0].address == "192.168.10.20" && value.exits[1].address == "192.168.10.21", "地址迁移")
    try require(value.exits.dropFirst(2).allSatisfy { $0.address.isEmpty }, "额外地址为空")
    let encoded = try JSONEncoder().encode(value)
    let text = String(decoding: encoded, as: UTF8.self)
    try require(!text.contains("port") && !text.contains("addressA"), "去除代理字段")
    let restored = try JSONDecoder().decode(NetworkSettings.self, from: encoded)
    try require(restored == value, "序列化一致")
}
check("旧出口列表默认标准模式且各档位持久化不丢配置") {
    let data = Data(#"{"physicalInterface":"en16","netmask":"255.255.255.0","gateway":"10.10.2.1","exits":[{"index":0,"address":"10.10.2.2"}]}"#.utf8)
    let value = try JSONDecoder().decode(NetworkSettings.self, from: data)
    try require(value.aggregationMode == .standard && value.exits.first?.address == "10.10.2.2", "旧列表迁移保留手动IP")
    for mode in [AggregationMode.lowPower, .standard, .aggressive] {
        var updated = value
        updated.aggregationMode = mode
        let restored = try JSONDecoder().decode(NetworkSettings.self, from: JSONEncoder().encode(updated))
        try require(restored == updated, "模式及地址往返保持一致")
    }
}
check("网络扩展仅接受专用出口和有效地址") {
    let valid = [FlowExit(interfaceName: "feth100", address: "192.168.10.100"), FlowExit(interfaceName: "feth102", address: "192.168.10.101")]
    try FlowExit.validate(valid)
    let invalid: [[FlowExit]] = [[], [valid[0], valid[0]], [FlowExit(interfaceName: "en0", address: "192.168.10.100")], [FlowExit(interfaceName: "feth101", address: "192.168.10.100")], [FlowExit(interfaceName: "feth100", address: "127.0.0.1")]]
    for entries in invalid { try rejects { try FlowExit.validate(entries) } }
    let maximum = (0..<CampusConstants.maxExitCount).map { FlowExit(interfaceName: ExitConfiguration.interfaceName(for: $0), address: "192.168.10.\(100 + $0)") }
    try FlowExit.validate(maximum)
    let outside = FlowExit(interfaceName: ExitConfiguration.interfaceName(for: CampusConstants.maxExitCount),
                           address: "192.168.10.\(100 + CampusConstants.maxExitCount)")
    try rejects { try FlowExit.validate([outside]) }
    try rejects { try FlowExit.validate(maximum + [outside]) }
}
check("预检和正式配置均遵循档位协议栈与容量") {
    let modes: [(AggregationMode, Int, String)] = [(.lowPower, 10, "gvisor"), (.standard, 32, "gvisor"), (.aggressive, 128, "mixed")]
    for (mode, limit, stack) in modes {
        let pool = (0..<limit).map { FlowExit(interfaceName: ExitConfiguration.interfaceName(for: $0), address: "192.168.10.\($0 + 2)") }
        func build(_ exits: [FlowExit], enabled: Bool) throws -> [String: Any] {
            let data = try TunConfiguration.build(exits: exits, physicalInterface: "en16", tunInterface: "utun42",
                                                  tunAddress: "198.18.0.1", bypassCIDRs: ["192.168.10.0/24"],
                                                  dnsServers: ["223.5.5.5"], controllerPath: "/private/tmp/campuslink-test/control.sock",
                                                  secret: String(repeating: "a", count: 32), tunEnabled: enabled, aggregationMode: mode)
            guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NetworkError("配置必须为JSON对象") }
            return config
        }
        for enabled in [false, true] {
            let config = try build(pool, enabled: enabled)
            let tun = config["tun"] as? [String: Any]
            try require(tun?["enable"] as? Bool == enabled && tun?["stack"] as? String == stack, "预检/正式协议栈一致")
            let count = ((config["proxy-groups"] as? [[String: Any]])?.first?["proxies"] as? [String])?.count
            try require(count == limit, "最大容量池完整写入配置")
            let extra = FlowExit(interfaceName: ExitConfiguration.interfaceName(for: limit), address: "192.168.10.\(limit + 2)")
            try rejects { _ = try build(pool + [extra], enabled: enabled) }
        }
    }
}
check("每出口实际状态及缺失数据可往返") {
    let exits = [ExitSnapshot(index: 0, status: .unconfigured, detail: "未配置地址"), ExitSnapshot(index: 1, status: .conflict, address: "192.168.10.101", detail: "ARP冲突")]
    let event = WorkerEvent(phase: .running, message: "仅创建接口", pid: Int(getpid()), exits: exits)
    let roundtrip = try JSONDecoder().decode(WorkerEvent.self, from: JSONEncoder().encode(event))
    try require(roundtrip.exits == exits && roundtrip.exits[0].address == nil && roundtrip.exits[0].receivedBytes == nil, "不得伪造地址/流量")
}
check("只读接口观察不创建网络") {
    let observation = InterfaceReader.read(name: "lo0")
    try require(observation?.isUp == true && observation?.address == "127.0.0.1", "回环快照")
    try require(observation?.receivedBytes != nil && observation?.sentBytes != nil, "只读 64 位接口计数可用")
    try require(InterfaceReader.read(name: "campuslink-does-not-exist") == nil, "缺失网卡")
    let localAddresses = try InterfaceReader.ipv4Addresses()
    try require(localAddresses.contains("127.0.0.1"), "全本机地址集合包含回环地址")
}
func trafficExit(index: Int = 0, received: UInt64 = 5_000_000_000, sent: UInt64 = 6_000_000_000) -> ExitSnapshot {
    ExitSnapshot(index: index, status: .ready, mac: "02:00:00:00:00:01", address: "192.168.10.100",
                 receivedBytes: received, sentBytes: sent, flags: UInt32(IFF_UP))
}
check("端口速率使用 64 位差值并区分未知和零流量") {
    var sampler = PortTrafficSampler()
    let first = sampler.consume(exits: [trafficExit()], sampleUptime: 100, receivedAtUptime: 100.1)
    try require(first.isEmpty, "首次只能建立基线")
    let rates = sampler.consume(exits: [trafficExit(received: 5_000_002_000, sent: 6_000_001_000)],
                                sampleUptime: 102, receivedAtUptime: 102.2)
    try require(rates[0]?.receivedBytesPerSecond == 1_000 && rates[0]?.sentBytesPerSecond == 500, "使用 worker 两次采样间隔")
    let idle = sampler.consume(exits: [trafficExit(received: 5_000_002_000, sent: 6_000_001_000)],
                              sampleUptime: 103, receivedAtUptime: 103)
    try require(idle[0]?.receivedBytesPerSecond == 0 && idle[0]?.sentBytesPerSecond == 0, "确实无字节变化应显示 0")
    try require(idle[0]?.isFresh(at: 105.99) == true && idle[0]?.isFresh(at: 106) == false,
                "采样后三秒过期")
    try require(idle[0]?.isFresh(at: 102.99) == false && idle[0]?.isFresh(at: .nan) == false, "拒绝未来或无效时钟")
}
check("端口身份变化、停用和删除均重设流量基线") {
    var sampler = PortTrafficSampler()
    _ = sampler.consume(exits: [trafficExit()], sampleUptime: 100, receivedAtUptime: 100)
    var changed = trafficExit(received: 5_000_000_100)
    changed.address = "192.168.10.101"
    try require(sampler.consume(exits: [changed], sampleUptime: 101, receivedAtUptime: 101).isEmpty, "IP 变化不混算")
    changed.mac = "02:00:00:00:00:02"
    try require(sampler.consume(exits: [changed], sampleUptime: 102, receivedAtUptime: 102).isEmpty, "MAC 变化不混算")
    changed.status = .failed
    try require(sampler.consume(exits: [changed], sampleUptime: 103, receivedAtUptime: 103).isEmpty, "异常出口不计算")
    changed.status = .ready
    try require(sampler.consume(exits: [changed], sampleUptime: 104, receivedAtUptime: 104).isEmpty, "恢复后重新建立基线")
    changed.flags = 0
    try require(sampler.consume(exits: [changed], sampleUptime: 105, receivedAtUptime: 105).isEmpty, "接口 down 不计算")
    changed.flags = UInt32(IFF_UP)
    try require(sampler.consume(exits: [changed], sampleUptime: 106, receivedAtUptime: 106).isEmpty, "接口 up 后重新建立基线")
    _ = sampler.consume(exits: [], sampleUptime: 107, receivedAtUptime: 107)
    try require(sampler.consume(exits: [changed], sampleUptime: 108, receivedAtUptime: 108).isEmpty, "删除再出现不保留旧基线")
    try require(sampler.consume(exits: [trafficExit(index: 1)], sampleUptime: 109, receivedAtUptime: 109).isEmpty,
                "出口序号和接口变化不复用原端口基线")
}
check("计数回退和缺失不会产生虚假速率") {
    var sampler = PortTrafficSampler()
    _ = sampler.consume(exits: [trafficExit()], sampleUptime: 100, receivedAtUptime: 100)
    try require(sampler.consume(exits: [trafficExit(received: 10, sent: 20)], sampleUptime: 101, receivedAtUptime: 101).isEmpty,
                "内核计数重置时不做无符号下溢")
    let resumed = sampler.consume(exits: [trafficExit(received: 30, sent: 30)], sampleUptime: 102, receivedAtUptime: 102)
    try require(resumed[0]?.receivedBytesPerSecond == 20 && resumed[0]?.sentBytesPerSecond == 10, "回退后下一次正常采样恢复")
    var missing = trafficExit(received: 40, sent: 40); missing.sentBytes = nil
    try require(sampler.consume(exits: [missing], sampleUptime: 103, receivedAtUptime: 103).isEmpty, "缺计数时保持未知")
    try require(sampler.consume(exits: [trafficExit(received: 50, sent: 50)], sampleUptime: 104, receivedAtUptime: 104).isEmpty,
                "计数恢复后首帧不混算")
    sampler.reset()
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 105, receivedAtUptime: 105).isEmpty, "重启会话可清除基线")
}
check("流量采样拒绝迟到、重复、逆序和异常间隔") {
    var sampler = PortTrafficSampler()
    _ = sampler.consume(exits: [trafficExit()], sampleUptime: 100, receivedAtUptime: 100)
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 101, receivedAtUptime: 104).isEmpty, "已过期事件不成为基线")
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 105, receivedAtUptime: 105).isEmpty, "迟到事件后先建立基线")
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 105, receivedAtUptime: 105.1).isEmpty, "重复事件不能除以零")
    _ = sampler.consume(exits: [trafficExit()], sampleUptime: 110, receivedAtUptime: 110)
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 109, receivedAtUptime: 110).isEmpty, "拒绝逆序事件")
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 109.5, receivedAtUptime: 110).isEmpty,
                "连续旧事件也不能重建较新基线")
    _ = sampler.consume(exits: [trafficExit()], sampleUptime: 120, receivedAtUptime: 120)
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 120.01, receivedAtUptime: 120.01).isEmpty, "极短间隔重新建立基线")
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 124, receivedAtUptime: 124).isEmpty, "暂停后的长间隔不显示平均旧速率")
    let resumed = sampler.consume(exits: [trafficExit()], sampleUptime: 125, receivedAtUptime: 125)
    try require(resumed[0]?.receivedBytesPerSecond == 0, "长间隔后正常采样可恢复")
    for invalid in [Double.nan, Double.infinity, -1] {
        try require(sampler.consume(exits: [trafficExit()], sampleUptime: invalid, receivedAtUptime: 130).isEmpty, "拒绝无效采样时间")
    }
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 131, receivedAtUptime: 130).isEmpty, "拒绝来自未来的事件")
    try require(sampler.consume(exits: [trafficExit()], sampleUptime: 131, receivedAtUptime: .infinity).isEmpty, "拒绝无效接收时间")
    try require(sampler.consume(exits: [trafficExit(), trafficExit()], sampleUptime: 132, receivedAtUptime: 132).isEmpty, "重复端口不能形成多份速率")
}
check("进程身份包含出生时间防止PID复用") {
    guard let stamp = ProcessStamp(pid: getpid()) else { throw NetworkError("读取进程失败") }
    try require(stamp.isAlive && stamp.userID == getuid(), "当前身份")
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stamp)) as! [String: Any]
    object["startedSeconds"] = 0
    let forged = try JSONDecoder().decode(ProcessStamp.self, from: JSONSerialization.data(withJSONObject: object))
    try require(!forged.isAlive, "拒绝伪造出生时间")
    try require(ProcessStamp(pid: 0) == nil && ProcessStamp(pid: 1) == nil, "拒绝特殊PID")
}
print("\n\(passed) groups passed; \(failed) failed. No network configuration was changed.")
exit(failed == 0 ? 0 : 1)
