import CampusNetwork
import Foundation

/// Fixtures model the pinned core's runtime API and lsof field output; the
/// harness never contacts a controller or executes lsof.
@main
private enum LANProxyReadinessRegression {
    static func main() throws {
        var passed = 0
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw NSError(domain: "LANProxyReadinessRegression", code: 1,
                                                  userInfo: [NSLocalizedDescriptionKey: name]) }
            passed += 1
        }
        let settings = LANProxySettings(interfaceName: "en0", listenAddress: "192.168.31.2",
                                        username: "campuslink", password: "example:password")
        let cidr = "192.168.31.0/24"
        func runtime(_ exposed: Bool, auth: Bool = true) -> [String: Any] {
            ["tun": ["enable": false, "auto-route": false],
             "mixed-port": exposed ? 0 : TunConfiguration.proxyPort,
             "port": 0, "socks-port": 0, "redir-port": 0, "tproxy-port": 0,
             "allow-lan": exposed, "lan-allowed-ips": [cidr],
             "skip-auth-prefixes": [String](), "lan-disallowed-ips": [String](),
             // /configs returns usernames only, rather than user:password.
             "authentication": exposed && auth ? [settings.username] : [String]()]
        }
        func matches(_ value: [String: Any], exposed: Bool = true, options: LANProxySettings? = nil,
                     binding: String? = nil) -> Bool {
            LANProxyReadiness.configurationMatches(value, settings: options ?? settings,
                                                    bindingCIDR: binding ?? cidr, exposed: exposed)
        }
        try check(matches(runtime(true)), "合法正式运行配置应通过")
        try check(matches(runtime(false), exposed: false), "合法回环预检配置应通过")
        let json = try JSONSerialization.data(withJSONObject: runtime(true))
        try check(matches(try JSONSerialization.jsonObject(with: json) as! [String: Any]),
                  "真实JSON类型转换应通过")
        var noAuth = settings
        noAuth.authenticationEnabled = false
        try check(matches(runtime(true, auth: false), options: noAuth), "明确关闭认证应通过")
        try check(!matches(runtime(true, auth: false)), "默认认证不可丢失")
        try check(!matches(runtime(true), options: noAuth), "关闭认证时不接受意外凭据")
        for key in runtime(true).keys.sorted() {
            var missing = runtime(true)
            missing.removeValue(forKey: key)
            try check(!matches(missing), "缺少运行字段应拒绝：\(key)")
        }
        for key in ["port", "socks-port", "redir-port", "tproxy-port", "mixed-port"] {
            var changed = runtime(true)
            changed[key] = 18_800
            try check(!matches(changed), "不应接受额外顶层监听：\(key)")
        }
        let mutations: [(String, Any)] = [
            ("tun", ["enable": true, "auto-route": false]),
            ("tun", ["enable": false, "auto-route": true]),
            ("tun", ["enable": false]),
            ("allow-lan", false),
            ("lan-allowed-ips", ["0.0.0.0/0"]),
            ("lan-allowed-ips", [cidr, "10.0.0.0/8"]),
            ("skip-auth-prefixes", ["192.168.31.0/24"]),
            ("lan-disallowed-ips", [cidr]),
            ("authentication", ["other"]),
            ("authentication", ["campuslink:example:password"]),
            ("authentication", ["campuslink", "other"]),
            ("authentication", "campuslink")
        ]
        for (index, mutation) in mutations.enumerated() {
            var changed = runtime(true)
            changed[mutation.0] = mutation.1
            try check(!matches(changed), "异常运行配置应拒绝：\(index)")
        }
        var nullLists = runtime(false)
        for key in ["authentication", "skip-auth-prefixes", "lan-disallowed-ips"] { nullLists[key] = NSNull() }
        try check(matches(nullLists, exposed: false), "预检可接受核心null空列表")
        try check(!matches(nullLists), "正式认证模式不可将null当作已认证")
        try check(!matches(runtime(false)), "回环配置不能冒充正式服务")
        try check(!matches(runtime(true), exposed: false), "正式配置不能冒充预检")
        var invalidSettings = settings
        invalidSettings.password = ""
        try check(!matches(runtime(true), options: invalidSettings), "非法凭据不能通过就绪检查")
        for invalidCIDR in ["0.0.0.0/0", "192.168.31.0/024", "192.168.31.0/31", "192.168.31.0/32",
                            "192.168.32.0/24", "192.168.31.1/24", "192.168.31.0/24/extra"] {
            var changed = runtime(true)
            changed["lan-allowed-ips"] = [invalidCIDR]
            try check(!matches(changed, binding: invalidCIDR), "非法绑定网段不能通过就绪检查：\(invalidCIDR)")
        }

        func owns(_ output: String, pid: Int32 = 4242, address: String = "192.168.31.2", port: Int = 18_798) -> Bool {
            LANProxyReadiness.ownsListener(output: output, pid: pid, address: address, port: port)
        }
        let record = "p4242\nf11\nn192.168.31.2:18798\n"
        try check(owns(record), "本轮精确监听应通过")
        try check(owns("p4242\nn192.168.31.2:18798\n"), "无可选FD字段应通过")
        let invalidRecords = [
            "", "p4242\n", "n192.168.31.2:18798\n", "p4243\nf11\nn192.168.31.2:18798\n",
            "p4242\nf11\nn*:18798\n", "p4242\nf11\nn0.0.0.0:18798\n",
            "p4242\nf11\nn192.168.31.3:18798\n", "p4242\nf11\nn192.168.31.2:18799\n",
            record + "p4243\nn192.168.31.2:18798\n", record + "n192.168.31.2:18798\n",
            record + "n192.168.31.3:18798\n", record + "cother\n",
            "p4242\nf\nn192.168.31.2:18798\n", "p4242\nf11u\nn192.168.31.2:18798\n",
            "p4242\nf11\nn192.168.31.2:18798->192.168.31.4:80\n",
            "p4242\nf11\nn192.168.31.2:1879\n"
        ]
        for (index, output) in invalidRecords.enumerated() {
            try check(!owns(output), "无法确认监听归属应拒绝：\(index)")
        }
        try check(!owns(record, pid: 1), "拒绝无效PID")
        try check(!owns(record, address: "::1"), "拒绝IPv6监听归属")
        try check(!owns(record, port: 80), "拒绝无效配置端口")
        print("LAN proxy readiness regression: \(passed)/\(passed) passed (offline)")
    }
}
