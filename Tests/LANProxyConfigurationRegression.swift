import Foundation

private struct RegressionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Exercises the production settings decoder, subnet validation and generated
/// JSON. No socket, subprocess, core, interface enumeration or route is used.
@main
private enum LANProxyConfigurationRegression {
    private static var passed = 0
    private static var failed = 0
    private static let secret = String(repeating: "a", count: 32)
    private static let exits = [
        FlowExit(interfaceName: "feth100", address: "10.10.2.2"),
        FlowExit(interfaceName: "feth102", address: "10.10.2.3")
    ]
    private static let dnsServers = ["1.1.1.1", "8.8.8.8"]

    private static func settings() -> LANProxySettings {
        LANProxySettings(interfaceName: "en16", listenAddress: "10.10.2.20", password: "correct:horse:battery")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw RegressionFailure(message: message) }
    }

    private static func check(_ name: String, _ operation: () throws -> Void) {
        do { try operation(); passed += 1; print("PASS \(name)") }
        catch { failed += 1; print("FAIL \(name): \(error.localizedDescription)") }
    }

    private static func reject(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch { return }
        throw RegressionFailure(message: "无效输入被接受")
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RegressionFailure(message: "配置不是 JSON 对象")
        }
        return value
    }

    private static func dictionary(_ key: String, in object: [String: Any]) throws -> [String: Any] {
        guard let result = object[key] as? [String: Any] else {
            throw RegressionFailure(message: "缺少对象字段 \(key)")
        }
        return result
    }

    private static func lan(_ settings: LANProxySettings = settings(), expose: Bool = true,
                            cidr: String = "10.10.2.0/24", exits: [FlowExit] = exits,
                            mode: AggregationMode = .standard) throws -> [String: Any] {
        try object(TunConfiguration.buildLANProxy(exits: exits, physicalInterface: "en16", dnsServers: dnsServers,
                                                 controllerPath: "/private/var/run/campuslink-test/control.sock",
                                                 secret: secret, settings: settings, bindingCIDR: cidr,
                                                 exposeLAN: expose, aggregationMode: mode))
    }

    private static func tun(mode: AggregationMode = .standard, enabled: Bool = true) throws -> [String: Any] {
        try object(TunConfiguration.build(exits: exits, physicalInterface: "en16", tunInterface: "utun4",
                                         tunAddress: "198.18.0.1", bypassCIDRs: ["10.10.2.0/24"],
                                         dnsServers: dnsServers,
                                         controllerPath: "/private/var/run/campuslink-test/control.sock",
                                         secret: secret, tunEnabled: enabled, aggregationMode: mode))
    }

    private static func testSchema() {
        check("默认 LAN 参数与独立随机密码") {
            let first = LANProxySettings(), second = LANProxySettings()
            try require(first.interfaceName.isEmpty && first.listenAddress.isEmpty && first.port == 18_798,
                        "默认绑定或端口变化")
            try require(first.authenticationEnabled && first.username == "campuslink"
                        && first.password.count == 32 && first.password != second.password,
                        "默认认证或独立密码错误")
        }
        check("空 LAN 设置对象兼容新增字段") {
            let value = try JSONDecoder().decode(LANProxySettings.self, from: Data("{}".utf8))
            try require(value.port == 18_798 && value.authenticationEnabled && value.password.count == 32,
                        "缺字段的默认值错误")
        }
        check("含冒号密码的 LAN 设置 JSON 往返") {
            let original = settings()
            let restored = try JSONDecoder().decode(LANProxySettings.self, from: JSONEncoder().encode(original))
            try require(original == restored, "账号密码或地址在编解码中丢失")
        }
        check("旧 NetworkSettings 没有 LAN 字段仍可读取") {
            let json = #"{"physicalInterface":"en16","netmask":"255.255.255.0","gateway":"10.10.2.1","addressA":"10.10.2.2","addressB":"10.10.2.3"}"#
            let value = try JSONDecoder().decode(NetworkSettings.self, from: Data(json.utf8))
            try require(value.exits.count == 10 && value.exits[0].address == "10.10.2.2"
                        && value.exits[1].address == "10.10.2.3" && value.lanProxy.authenticationEnabled,
                        "历史出口或新增 LAN 默认值错误")
        }
        check("NetworkSettings 带 LAN 字段往返") {
            let original = NetworkSettings(physicalInterface: "en16", lanProxy: settings())
            let value = try JSONDecoder().decode(NetworkSettings.self, from: JSONEncoder().encode(original))
            try require(value == original, "完整网络设置往返错误")
        }
        check("旧 WorkerEvent 缺 LAN 与统计字段兼容") {
            let json = #"{"phase":"running","message":"ok","pid":42,"cleanupWarnings":[],"exits":[]}"#
            let value = try JSONDecoder().decode(WorkerEvent.self, from: Data(json.utf8))
            try require(value.phase == .running && value.lanProxy == nil && value.sampleUptime == nil
                        && value.tun == nil && value.discovery == nil, "旧事件可选字段错误")
        }
        check("LAN 状态独立于系统接管状态") {
            let snapshot = LANProxySnapshot(phase: .running, isActive: true, listenAddress: "10.10.2.20",
                                            port: 18_798, exitCount: 2, detail: "ready")
            let event = WorkerEvent(phase: .running, message: "ready", pid: 42, lanProxy: snapshot)
            let decoded = try JSONDecoder().decode(WorkerEvent.self, from: JSONEncoder().encode(event))
            try require(decoded.lanProxy == snapshot && decoded.tun == nil, "LAN 误报为 TUN 接管")
        }
        check("新增 WorkerOperation IPC 往返") {
            let request = WorkerRequest(ownerPID: 42, settings: NetworkSettings(physicalInterface: "en16"), operation: .startLANProxy)
            let decoded = try JSONDecoder().decode(WorkerRequest.self, from: JSONEncoder().encode(request))
            try require(decoded.operation == .startLANProxy && decoded.ownerPID == 42, "LAN 操作未保存")
        }
    }

    private static func testGeneratedConfiguration() {
        check("探测阶段只监听固定 IPv4 回环端口") {
            let value = try lan(expose: false)
            try require(value["mixed-port"] as? Int == TunConfiguration.proxyPort
                        && value["bind-address"] as? String == "127.0.0.1"
                        && value["allow-lan"] as? Bool == false && value["listeners"] == nil,
                        "探测阶段提前暴露 LAN 监听")
            try require(value["authentication"] as? [String] == [], "内部 HTTPS 探测被外部认证阻断")
        }
        check("最终只开放一个 TCP mixed LAN listener") {
            let value = try lan()
            guard let listeners = value["listeners"] as? [[String: Any]], listeners.count == 1 else {
                throw RegressionFailure(message: "LAN listener 数量错误")
            }
            let listener = listeners[0]
            try require(value["mixed-port"] as? Int == 0 && value["allow-lan"] as? Bool == true
                        && listener["listen"] as? String == "10.10.2.20" && listener["port"] as? Int == 18_798
                        && listener["type"] as? String == "mixed" && listener["udp"] as? Bool == false,
                        "LAN 监听地址、协议或 UDP 开关错误")
            try require(listener["users"] == nil, "空 users 会覆盖顶层认证")
        }
        check("最终认证保留密码内的冒号") {
            let value = try lan()
            try require(value["authentication"] as? [String] == ["campuslink:correct:horse:battery"], "用户名密码拼接错误")
            try require(value["skip-auth-prefixes"] as? [String] == [], "存在未经审核的免认证来源")
        }
        check("关闭认证显式生成空认证且不覆盖 listener users") {
            var config = settings(); config.authenticationEnabled = false; config.username = ""; config.password = ""
            let value = try lan(config)
            let listeners = value["listeners"] as? [[String: Any]]
            try require(value["authentication"] as? [String] == [] && listeners?.first?["users"] == nil,
                        "认证开关未生效")
        }
        check("来源 ACL 为实际监听子网且无隐含额外网段") {
            let value = try lan()
            try require(value["lan-allowed-ips"] as? [String] == ["10.10.2.0/24"]
                        && value["lan-disallowed-ips"] as? [String] == [], "ACL 与绑定子网不一致")
        }
        for expose in [false, true] {
            check("\(expose ? "最终" : "探测")配置不启用 TUN 或自动路由") {
                let value = try lan(expose: expose)
                let tun = try dictionary("tun", in: value)
                try require(tun["enable"] as? Bool == false && tun["auto-route"] as? Bool == false
                            && tun["auto-detect-interface"] as? Bool == false && tun["auto-redirect"] as? Bool == false
                            && tun["device"] == nil && tun["dns-hijack"] == nil, "LAN 配置意外接管本机")
            }
            check("\(expose ? "最终" : "探测")配置关闭额外端口与 TCP 控制器") {
                let value = try lan(expose: expose)
                for port in ["port", "socks-port", "redir-port", "tproxy-port"] {
                    try require(value[port] as? Int == 0, "额外端口 \(port) 未关闭")
                }
                try require(value["external-controller"] as? String == ""
                            && value["external-controller-tls"] as? String == ""
                            && value["external-controller-unix"] as? String == "/private/var/run/campuslink-test/control.sock",
                            "控制端点暴露错误")
                try require(try dictionary("dns", in: value)["listen"] as? String == "", "开启了 DNS 监听端口")
            }
        }
        check("生成配置没有远程订阅、规则库或 UI 下载") {
            let value = try lan()
            try require(value["geo-auto-update"] as? Bool == false && value["geodata-mode"] as? Bool == false
                        && value["proxy-providers"] == nil && value["rule-providers"] == nil
                        && value["external-ui-url"] as? String == "" && value["external-ui"] as? String == "",
                        "配置包含远程更新入口")
            let urls = try dictionary("geox-url", in: value)
            try require(urls.count == 4 && urls.values.allSatisfy { $0 as? String == "" }, "保留了数据库下载 URL")
            let rules = value["rules"] as? [String] ?? []
            try require(!rules.isEmpty && rules.allSatisfy { $0.hasPrefix("IP-CIDR,") || $0 == "MATCH,CampusLink" },
                        "存在依赖在线数据库或订阅的规则")
        }
        check("代理出口均为接口绑定的 DIRECT 且新连接轮询") {
            let value = try lan()
            guard let proxies = value["proxies"] as? [[String: Any]],
                  let groups = value["proxy-groups"] as? [[String: Any]], groups.count == 1 else {
                throw RegressionFailure(message: "缺少出口或聚合组")
            }
            for exit in exits {
                guard let proxy = proxies.first(where: { $0["name"] as? String == "Exit-\(exit.interfaceName)" }) else {
                    throw RegressionFailure(message: "出口未生成")
                }
                try require(proxy["type"] as? String == "direct" && proxy["interface-name"] as? String == exit.interfaceName
                            && proxy["ip-version"] as? String == "ipv4", "出口未绑定真实接口直连")
            }
            try require(proxies.count == exits.count + 2
                        && proxies.allSatisfy { ["direct", "reject"].contains($0["type"] as? String ?? "") },
                        "出现远程代理或额外出口")
            try require(groups[0]["type"] as? String == "load-balance"
                        && groups[0]["strategy"] as? String == "round-robin"
                        && groups[0]["proxies"] as? [String] == ["Exit-feth100", "Exit-feth102"]
                        && groups[0]["empty-fallback"] as? String == "Reject", "轮询或无出口回退规则错误")
        }
        check("私网目的绕行保留，公网规则归聚合组") {
            let value = try lan()
            let rules = value["rules"] as? [String] ?? []
            try require(rules.contains("IP-CIDR,10.0.0.0/8,Original,no-resolve")
                        && rules.contains("IP-CIDR,172.16.0.0/12,Original,no-resolve")
                        && rules.contains("IP-CIDR,192.168.0.0/16,Original,no-resolve")
                        && rules.last == "MATCH,CampusLink", "私网或最终规则错误")
        }
        check("DNS 上游绑定每个可用出口") {
            let dns = try dictionary("dns", in: lan())
            let expected = ["1.1.1.1#feth100", "8.8.8.8#feth100", "1.1.1.1#feth102", "8.8.8.8#feth102"]
            try require(dns["nameserver"] as? [String] == expected
                        && dns["default-nameserver"] as? [String] == expected
                        && dns["direct-nameserver"] as? [String] == expected, "DNS 未随出口绑定")
        }
        check("监听地址与端口的用户修改进入最终配置") {
            var config = settings(); config.interfaceName = "bridge20"; config.listenAddress = "192.168.50.2"; config.port = 23_456
            let value = try lan(config, cidr: "192.168.50.0/24")
            let listener = (value["listeners"] as? [[String: Any]])?.first
            try require(listener?["listen"] as? String == config.listenAddress && listener?["port"] as? Int == config.port
                        && value["lan-allowed-ips"] as? [String] == ["192.168.50.0/24"], "用户配置未采用")
        }
    }

    private static func testValidation() {
        let validSubnets = [
            ("10.10.2.20", "255.255.255.0", "10.10.2.0/24"),
            ("10.10.2.20", "255.0.0.0", "10.0.0.0/8"),
            ("172.31.8.9", "255.240.0.0", "172.16.0.0/12"),
            ("192.168.50.2", "255.255.0.0", "192.168.0.0/16"),
            ("192.168.50.2", "255.255.255.252", "192.168.50.0/30")
        ]
        for (address, mask, expected) in validSubnets {
            check("接受私有子网 \(address) \(mask)") {
                try require(try LANProxyAddress.subnet(address: address, netmask: mask) == expected, "子网计算错误")
            }
        }
        let invalidSubnets = [
            ("8.8.8.8", "255.255.255.0"), ("127.0.0.1", "255.0.0.0"),
            ("169.254.1.2", "255.255.0.0"), ("172.32.0.2", "255.255.0.0"),
            ("100.64.1.2", "255.255.255.0"), ("10.10.2.20", "128.0.0.0"),
            ("172.16.2.20", "255.0.0.0"), ("192.168.2.20", "255.0.0.0"),
            ("10.10.2.20", "255.0.255.0"), ("10.10.2.20", "0.0.0.0"),
            ("10.10.2.20", "255.255.255.254"), ("10.10.2.20", "255.255.255.255"),
            ("10.10.2.0", "255.255.255.0"), ("10.10.2.255", "255.255.255.0"),
            ("010.10.2.20", "255.255.255.0"), ("10.10.2.20", "255.255.255.999")
        ]
        for (address, mask) in invalidSubnets {
            check("拒绝非法地址或掩码 \(address) \(mask)") {
                try reject { _ = try LANProxyAddress.subnet(address: address, netmask: mask) }
            }
        }
        for port in [0, 80, 1_023, 18_797, 65_536] {
            check("拒绝非法或保留端口 \(port)") {
                var value = settings(); value.port = port
                try reject { try value.validate() }
            }
        }
        for port in [1_024, 18_798, 65_535] {
            check("接受有效端口 \(port)") {
                var value = settings(); value.port = port; try value.validate()
            }
        }
        for name in ["", "lo0", "utun4", "feth100", "../en16", "en16\n"] {
            check("拒绝无效监听接口 \(name.debugDescription)") {
                var value = settings(); value.interfaceName = name
                try reject { try value.validate() }
            }
        }
        check("允许真实网桥的静态设置") {
            var value = settings(); value.interfaceName = "bridge20"; try value.validate()
        }
        let invalidCredentials = [
            ("", "password"), ("campuslink", ""), ("user:name", "password"),
            ("user name", "password"), ("user\nname", "password"), ("campuslink", "pass\rword"),
            ("campuslink", "pass\u{0}word"), ("用户名", "password"), ("campuslink", "密码"),
            (String(repeating: "u", count: 256), "password"), ("campuslink", String(repeating: "p", count: 256))
        ]
        for (index, credentials) in invalidCredentials.enumerated() {
            check("拒绝非法认证输入 \(index + 1)") {
                var value = settings(); value.username = credentials.0; value.password = credentials.1
                try reject { try value.validate() }
            }
        }
        check("接受 SOCKS5 单字节长度上界与密码冒号") {
            var value = settings(); value.username = String(repeating: "u", count: 255); value.password = String(repeating: ":", count: 255)
            try value.validate()
        }
        check("关闭认证不要求填写账号密码") {
            var value = settings(); value.authenticationEnabled = false; value.username = ""; value.password = ""; try value.validate()
        }
        for cidr in ["0.0.0.0/1", "10.0.0.0/7", "10.10.3.0/24", "10.10.2.1/24", "10.10.2.20/31", "10.10.2.20/32", "10.10.2.0/024", "bad"] {
            check("配置生成拒绝无效或不匹配 ACL \(cidr)") {
                try reject { _ = try lan(cidr: cidr) }
            }
        }
        for (mode, count, accepted) in [(AggregationMode.lowPower, 10, true), (.lowPower, 11, false),
                                        (.standard, 32, true), (.standard, 33, false),
                                        (.aggressive, 128, true), (.aggressive, 129, false)] {
            check("\(mode.rawValue) \(count) 出口容量边界") {
                let pool = (0..<count).map { FlowExit(interfaceName: ExitConfiguration.interfaceName(for: $0), address: "10.10.2.\($0 + 2)") }
                if accepted { _ = try lan(exits: pool, mode: mode) }
                else { try reject { _ = try lan(exits: pool, mode: mode) } }
            }
        }
    }

    private static func testExistingTUNSemantics() {
        for (mode, stack) in [(AggregationMode.lowPower, "gvisor"), (.standard, "gvisor"), (.aggressive, "mixed")] {
            check("原 TUN \(mode.rawValue) 协议栈与手工路由语义保留") {
                let value = try tun(mode: mode)
                let config = try dictionary("tun", in: value)
                try require(config["enable"] as? Bool == true && config["device"] as? String == "utun4"
                            && config["stack"] as? String == stack && config["auto-route"] as? Bool == false
                            && config["auto-redirect"] as? Bool == false && config["inet6-address"] as? [String] == [],
                            "原 TUN 字段变化")
                try require(value["listeners"] == nil && value["allow-lan"] as? Bool == false
                            && value["mixed-port"] as? Int == 18_797 && value["authentication"] == nil,
                            "LAN 字段泄漏到系统聚合")
            }
        }
        check("原 TUN 关闭阶段与 DNS 地址派生保留") {
            let value = try tun(enabled: false)
            try require(try dictionary("tun", in: value)["enable"] as? Bool == false, "探测时提前启用 TUN")
            try require(try dictionary("dns", in: value)["fake-ip-range"] as? String == "198.18.0.1/30", "TUN 地址派生变化")
            try require((value["rules"] as? [String])?.contains("IP-CIDR,10.10.2.0/24,Original,no-resolve") == true,
                        "原用户绕行规则丢失")
        }
    }

    static func main() {
        testSchema()
        testGeneratedConfiguration()
        testValidation()
        testExistingTUNSemantics()
        print("LAN proxy configuration regression: \(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
