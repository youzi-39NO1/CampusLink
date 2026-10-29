import Foundation

/// Builds only the locally generated, direct-only configuration for the pinned
/// mihomo v1.19.33 core. This type never changes interfaces, routes or system DNS.
public enum TunConfiguration {
    public static let proxyPort = 18_797
    public static let groupName = "CampusLink"
    public static let originalName = "Original"

    /// The worker must create the controller's parent directory as root with
    /// mode 0700 before launching the core. The pinned core does not authenticate
    /// Unix controller requests, so directory ownership is the access boundary.
    /// `tunAddress` is a canonical IPv4 host address at offset 1 in a /30.
    /// DNS inputs are literal IPv4 servers. The worker starts with TUN disabled
    /// to check each outbound before generating the final, filtered TUN pool.
    public static func build(exits: [FlowExit], physicalInterface: String, tunInterface: String,
                             tunAddress: String, bypassCIDRs: [String], dnsServers: [String],
                             controllerPath: String, secret: String, tunEnabled: Bool = true,
                             aggregationMode: AggregationMode = .standard) throws -> Data {
        try validateCommon(exits: exits, physicalInterface: physicalInterface, bypassCIDRs: bypassCIDRs,
                           dnsServers: dnsServers, controllerPath: controllerPath, secret: secret,
                           aggregationMode: aggregationMode)
        guard matches(tunInterface, "^utun(0|[1-9][0-9]{0,4})$") else {
            throw NetworkError("聚合配置必须使用有效的 en 物理接口和 utun 接管接口。")
        }
        let tunIP = try NetworkValidation.unicast(tunAddress)
        guard tunIP & 3 == 1 else {
            throw NetworkError("TUN 地址必须是 /30 子网内的第一个主机地址。")
        }
        let tunNetwork = tunIP & 0xFFFF_FFFC
        guard exits.allSatisfy({ ((try? NetworkValidation.ipv4($0.address)) ?? tunIP) & 0xFFFF_FFFC != tunNetwork }) else {
            throw NetworkError("TUN 子网不能与虚拟出口地址重叠。")
        }
        for server in dnsServers {
            let address = try NetworkValidation.unicast(server)
            guard address & 0xFFFF_FFFC != tunNetwork, !exits.contains(where: { $0.address == server }) else {
                throw NetworkError("DNS 上游不能指向本次创建的 TUN 或虚拟出口地址。")
            }
        }
        let tun: [String: Any] = [
            "enable": tunEnabled, "device": tunInterface, "stack": aggregationMode.tunStack, "mtu": 1500,
            "auto-route": false, "auto-detect-interface": false, "auto-redirect": false,
            "dns-mode": "disabled", "dns-hijack": ["0.0.0.0:53"],
            "inet6-address": [String](), "strict-route": false, "disable-icmp-forwarding": true
        ]
        let configuration = configuration(exits: exits, physicalInterface: physicalInterface,
                                          bypassCIDRs: bypassCIDRs, dnsServers: dnsServers,
                                          controllerPath: controllerPath, secret: secret,
                                          tun: tun, fakeIPRange: "\(tunAddress)/30")
        return try serialize(configuration)
    }

    /// The worker first verifies the actual binding with validateBinding().
    /// The intermediate configuration exposes only loopback for HTTPS probes;
    /// the final configuration replaces it with an authenticated LAN listener.
    /// Neither stage enables TUN, system routes, or DNS listening sockets.
    public static func buildLANProxy(exits: [FlowExit], physicalInterface: String, dnsServers: [String],
                                     controllerPath: String, secret: String, settings: LANProxySettings,
                                     bindingCIDR: String, exposeLAN: Bool,
                                     aggregationMode: AggregationMode = .standard) throws -> Data {
        try validateCommon(exits: exits, physicalInterface: physicalInterface, bypassCIDRs: [],
                           dnsServers: dnsServers, controllerPath: controllerPath, secret: secret,
                           aggregationMode: aggregationMode)
        try settings.validate()
        try validateCIDR(bindingCIDR)
        let parts = bindingCIDR.split(separator: "/")
        guard let prefix = Int(parts[1]), (1...30).contains(prefix) else {
            throw NetworkError("局域网代理需要 /1 至 /30 的本地子网。")
        }
        let mask = NetworkValidation.text(UInt32.max << (32 - prefix))
        guard try LANProxyAddress.subnet(address: settings.listenAddress, netmask: mask) == bindingCIDR else {
            throw NetworkError("代理允许网段必须与所选监听地址的实际子网一致。")
        }
        for server in dnsServers where exits.contains(where: { $0.address == server }) {
            throw NetworkError("DNS 上游不能指向本次创建的虚拟出口地址。")
        }
        var configuration = configuration(exits: exits, physicalInterface: physicalInterface,
                                          bypassCIDRs: [], dnsServers: dnsServers,
                                          controllerPath: controllerPath, secret: secret,
                                          tun: ["enable": false, "auto-route": false,
                                                "auto-detect-interface": false, "auto-redirect": false],
                                          fakeIPRange: "198.18.0.1/30")
        configuration["authentication"] = exposeLAN && settings.authenticationEnabled
            ? ["\(settings.username):\(settings.password)"] : [String]()
        configuration["skip-auth-prefixes"] = [String]()
        configuration["lan-allowed-ips"] = [bindingCIDR]
        configuration["lan-disallowed-ips"] = [String]()
        if exposeLAN {
            configuration["mixed-port"] = 0
            configuration["allow-lan"] = true
            // No `users` override: nil uses the top-level authenticator. An
            // explicit empty users array disables authentication in mihomo.
            configuration["listeners"] = [[
                "name": "CampusLink-LAN", "type": "mixed", "listen": settings.listenAddress,
                "port": settings.port, "udp": false
            ]]
        }
        return try serialize(configuration)
    }

    private static func validateCommon(exits: [FlowExit], physicalInterface: String, bypassCIDRs: [String],
                                       dnsServers: [String], controllerPath: String, secret: String,
                                       aggregationMode: AggregationMode) throws {
        try FlowExit.validate(exits)
        guard exits.count <= aggregationMode.maxExitCount else {
            throw NetworkError("\(aggregationMode.title)模式最多允许 \(aggregationMode.maxExitCount) 个出口参与分流。")
        }
        guard matches(physicalInterface, "^en(0|[1-9][0-9]{0,7})$") else {
            throw NetworkError("聚合配置必须使用有效的 en 物理接口。")
        }
        try validateControllerPath(controllerPath)
        guard matches(secret, "^[A-Za-z0-9_-]{32,128}$") else {
            throw NetworkError("核心控制密钥必须是 32 至 128 位字母、数字、下划线或连字符。")
        }
        guard (1...8).contains(dnsServers.count), Set(dnsServers).count == dnsServers.count else {
            throw NetworkError("请提供 1 至 8 个不同的 IPv4 DNS 服务器。")
        }
        for server in dnsServers { _ = try NetworkValidation.unicast(server) }
        guard bypassCIDRs.count <= 256 else { throw NetworkError("本地绕行网段不能超过 256 项。") }
        for cidr in bypassCIDRs { try validateCIDR(cidr) }
    }

    private static func configuration(exits: [FlowExit], physicalInterface: String, bypassCIDRs: [String],
                                      dnsServers: [String], controllerPath: String, secret: String,
                                      tun: [String: Any], fakeIPRange: String) -> [String: Any] {
        // These destinations must not participate in Internet exit rotation.
        // Explicit CIDRs avoid GeoIP/GeoSite databases and their downloads.
        let localCIDRs = [
            "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16",
            "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4"
        ]
        var seen = Set<String>()
        let bypass = (localCIDRs + bypassCIDRs).filter { seen.insert($0).inserted }
        let exitNames = exits.map { "Exit-\($0.interfaceName)" }
        let proxies: [[String: Any]] = zip(exits, exitNames).map { exit, name in
            ["name": name, "type": "direct", "interface-name": exit.interfaceName, "ip-version": "ipv4"]
        } + [["name": originalName, "type": "direct", "interface-name": physicalInterface, "ip-version": "ipv4"],
             ["name": "Reject", "type": "reject"]]
        // A bridge member can have only a link-local IPv4 while its feth
        // exits carry the usable addresses and scoped default routes. DNS
        // must use those exits too; binding it to the physical member would
        // make a valid multi-MAC network fail every hostname-based probe.
        let upstreams = exits.flatMap { exit in dnsServers.map { "\($0)#\(exit.interfaceName)" } }
        let rules = bypass.map { "IP-CIDR,\($0),\(originalName),no-resolve" } + ["MATCH,\(groupName)"]
        let configuration: [String: Any] = [
            // No IPv6 TUN addresses or routes are installed. Keep DNS AAAA
            // responses intact so system IPv6 can follow its original path;
            // every outbound defined here independently requires IPv4.
            "mode": "rule", "log-level": "warning", "ipv6": true,
            "interface-name": physicalInterface, "find-process-mode": "off",
            "mixed-port": proxyPort, "bind-address": "127.0.0.1", "allow-lan": false,
            "port": 0, "socks-port": 0, "redir-port": 0, "tproxy-port": 0,
            "external-controller": "", "external-controller-tls": "", "external-controller-unix": controllerPath,
            "external-ui": "", "external-ui-url": "", "secret": secret,
            "geo-auto-update": false, "geodata-mode": false,
            "geox-url": ["geoip": "", "mmdb": "", "asn": "", "geosite": ""],
            "profile": ["store-selected": false, "store-fake-ip": false],
            "sniffer": ["enable": false], "ntp": ["enable": false, "write-to-system": false],
            "tun": tun,
            "dns": [
                "enable": true, "listen": "", "enhanced-mode": "redir-host",
                // parseTun in v1.19.33 derives Inet4Address from this value even
                // in redir-host mode; RawTun.inet4-address is not supported.
                "fake-ip-range": fakeIPRange, "fake-ip-range6": "",
                "ipv6": true, "prefer-h3": false, "respect-rules": false,
                "use-hosts": true, "use-system-hosts": true,
                "nameserver": upstreams, "default-nameserver": upstreams,
                "direct-nameserver": upstreams, "fallback": [String](),
                "fallback-filter": ["geoip": false, "geosite": [String](), "ipcidr": [String](), "domain": [String]()]
            ],
            "proxies": proxies,
            "proxy-groups": [[
                "name": groupName, "type": "load-balance", "strategy": "round-robin",
                "proxies": exitNames, "disable-udp": false, "empty-fallback": "Reject",
                // Use the same real HTTPS target as the worker. Loopback
                // bypasses interface binding on Darwin and cannot test exits.
                // The worker separately withdraws routes after two failed
                // rounds; mihomo's all-unhealthy fallback is not a safeguard.
                "url": TunHealthProbe.url, "interval": Int(TunHealthProbe.interval),
                "expected-status": TunHealthProbe.expectedStatus, "lazy": true
            ]],
            "rules": rules
        ]
        return configuration
    }

    private static func serialize(_ configuration: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: configuration, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        // `$` can match before a trailing newline; require the match to cover
        // every UTF-16 code unit as well as satisfying the anchored expression.
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == (value.startIndex..<value.endIndex)
    }

    private static func validateControllerPath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.utf8.count < 104, parts.count >= 3, parts.first == "",
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              matches(path, "^/[A-Za-z0-9_./-]+$") else {
            throw NetworkError("控制套接字必须是长度小于 104 字节且不含相对路径的绝对路径。")
        }
    }

    private static func validateCIDR(_ cidr: String) throws {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), (1...32).contains(prefix),
              String(prefix) == parts[1] else { throw NetworkError("绕行网段必须是标准 IPv4 CIDR，前缀为 /1 至 /32。") }
        let address = try NetworkValidation.ipv4(String(parts[0]))
        let mask = UInt32.max << (32 - prefix)
        guard address & mask == address else { throw NetworkError("绕行 CIDR 必须填写子网的网络地址。") }
    }
}
