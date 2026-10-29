import CampusNetwork
import Foundation
import XCTest

final class TunConfigurationTests: XCTestCase {
    private let exits = [FlowExit(interfaceName: "feth100", address: "192.168.1.20"),
                         FlowExit(interfaceName: "feth102", address: "192.168.1.21")]
    private let secret = "0123456789abcdef0123456789abcdef"

    private func build(exits: [FlowExit]? = nil, physical: String = "en16", tun: String = "utun42",
                       address: String = "198.18.0.1", bypass: [String] = ["192.168.1.0/24", "203.1.2.3/32"],
                       dns: [String] = ["192.168.1.1", "223.5.5.5"],
                       controller: String = "/private/tmp/campuslink-tun.ab1234/controller.sock",
                       secret: String? = nil, tunEnabled: Bool = true,
                       aggregationMode: AggregationMode = .standard) throws -> Data {
        try TunConfiguration.build(exits: exits ?? self.exits, physicalInterface: physical, tunInterface: tun,
                                   tunAddress: address, bypassCIDRs: bypass, dnsServers: dns,
                                   controllerPath: controller, secret: secret ?? self.secret,
                                   tunEnabled: tunEnabled, aggregationMode: aggregationMode)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testRoutesAndSystemDNSRemainOwnedByWorkerAndIPv6IsNotCaptured() throws {
        let config = try object(build())
        let tun = try XCTUnwrap(config["tun"] as? [String: Any])
        XCTAssertEqual(tun["enable"] as? Bool, true)
        XCTAssertEqual(tun["device"] as? String, "utun42")
        XCTAssertEqual(tun["stack"] as? String, "gvisor")
        XCTAssertEqual(tun["mtu"] as? Int, 1500)
        for key in ["auto-route", "auto-redirect", "auto-detect-interface", "strict-route"] {
            XCTAssertEqual(tun[key] as? Bool, false, key)
        }
        XCTAssertEqual(tun["dns-mode"] as? String, "disabled")
        XCTAssertEqual(tun["dns-hijack"] as? [String], ["0.0.0.0:53"])
        XCTAssertEqual(tun["inet6-address"] as? [String], [])
        XCTAssertNil(tun["inet4-address"], "Pinned RawTun ignores this key; its IPv4 comes from dns.fake-ip-range.")
        XCTAssertEqual(config["ipv6"] as? Bool, true, "Required to preserve real AAAA replies for IPv6 bypass.")
        let dns = try XCTUnwrap(config["dns"] as? [String: Any])
        XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/30")
        XCTAssertEqual(dns["enhanced-mode"] as? String, "redir-host")
        // DNS can still return real AAAA records for the system's IPv6 bypass.
        XCTAssertEqual(dns["ipv6"] as? Bool, true)
    }

    func testTCPAndUDPRotateOnlyAcrossExplicitlyBoundDirectExits() throws {
        let config = try object(build())
        let proxies = try XCTUnwrap(config["proxies"] as? [[String: Any]])
        XCTAssertEqual(proxies.count, 4)
        XCTAssertTrue(proxies.prefix(3).allSatisfy { $0["type"] as? String == "direct" })
        XCTAssertEqual(proxies.last?["name"] as? String, "Reject")
        XCTAssertEqual(proxies.compactMap { $0["interface-name"] as? String }, ["feth100", "feth102", "en16"])
        XCTAssertEqual(proxies[2]["name"] as? String, TunConfiguration.originalName)
        let groups = try XCTUnwrap(config["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group["name"] as? String, TunConfiguration.groupName)
        XCTAssertEqual(group["type"] as? String, "load-balance")
        XCTAssertEqual(group["strategy"] as? String, "round-robin")
        XCTAssertEqual(group["disable-udp"] as? Bool, false)
        XCTAssertEqual(group["proxies"] as? [String], ["Exit-feth100", "Exit-feth102"])
        XCTAssertEqual(group["empty-fallback"] as? String, "Reject")
        XCTAssertEqual(group["interval"] as? Int, 30)
        XCTAssertEqual(group["url"] as? String, TunHealthProbe.url)
        XCTAssertEqual(group["expected-status"] as? String, "200-399")
    }

    func testDNSUpstreamsUseVirtualExitRoutesWhenPhysicalHasNoUsableIPv4() throws {
        let data = try build()
        let config = try object(data)
        let dns = try XCTUnwrap(config["dns"] as? [String: Any])
        for key in ["nameserver", "default-nameserver", "direct-nameserver"] {
            XCTAssertEqual(dns[key] as? [String], ["192.168.1.1#feth100", "223.5.5.5#feth100",
                                                 "192.168.1.1#feth102", "223.5.5.5#feth102"], key)
        }
        XCTAssertEqual(dns["listen"] as? String, "")
        XCTAssertEqual(dns["fallback"] as? [String], [])
        let filter = try XCTUnwrap(dns["fallback-filter"] as? [String: Any])
        XCTAssertEqual(filter["geoip"] as? Bool, false)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("http://example.com"))
        XCTAssertTrue(text.contains(TunHealthProbe.url))
        XCTAssertFalse(text.contains("GEOIP,"))
        XCTAssertFalse(text.contains("GEOSITE,"))
        XCTAssertFalse(text.contains("geosite:"))
        XCTAssertFalse(text.contains("http://127.0.0.1:18797/"))
        XCTAssertFalse(text.contains("#en16"))
        XCTAssertFalse(text.contains("\\/"), "JSON paths must retain literal slashes.")
    }

    func testProbeConfigurationDoesNotCreateTUNAndFinalPoolExcludesFailedExits() throws {
        let probe = try object(TunConfiguration.build(
            exits: exits, physicalInterface: "en16", tunInterface: "utun42", tunAddress: "198.18.0.1",
            bypassCIDRs: ["192.168.1.0/24"], dnsServers: ["223.5.5.5"],
            controllerPath: "/private/tmp/campuslink-tun.ab1234/controller.sock", secret: secret,
            tunEnabled: false))
        XCTAssertEqual((probe["tun"] as? [String: Any])?["enable"] as? Bool, false)

        let final = try object(build(exits: [exits[1]]))
        let groups = try XCTUnwrap(final["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(groups.first?["proxies"] as? [String], ["Exit-feth102"])
        let dns = try XCTUnwrap(final["dns"] as? [String: Any])
        XCTAssertEqual(dns["nameserver"] as? [String], ["192.168.1.1#feth102", "223.5.5.5#feth102"])
        let proxies = try XCTUnwrap(final["proxies"] as? [[String: Any]])
        XCTAssertFalse(proxies.contains { $0["name"] as? String == "Exit-feth100" })
    }

    func testAggregationStackMatchesDuringProbeAndFinalStartup() throws {
        let stacks: [(AggregationMode, String)] = [(.lowPower, "gvisor"), (.standard, "gvisor"), (.aggressive, "mixed")]
        for (mode, stack) in stacks {
            let probe = try object(build(tunEnabled: false, aggregationMode: mode))
            let final = try object(build(exits: [exits[1]], aggregationMode: mode))
            XCTAssertEqual((probe["tun"] as? [String: Any])?["enable"] as? Bool, false)
            XCTAssertEqual((final["tun"] as? [String: Any])?["enable"] as? Bool, true)
            XCTAssertEqual((probe["tun"] as? [String: Any])?["stack"] as? String, stack)
            XCTAssertEqual((final["tun"] as? [String: Any])?["stack"] as? String, stack)
            XCTAssertEqual((final["proxy-groups"] as? [[String: Any]])?.first?["proxies"] as? [String], ["Exit-feth102"])
        }
    }

    func testCoreConfigurationRejectsPoolsAboveSelectedModeCapacity() throws {
        let limits: [(AggregationMode, Int)] = [(.lowPower, 10), (.standard, 32), (.aggressive, 128)]
        for (mode, limit) in limits {
            let exits = (0..<limit).map { FlowExit(interfaceName: ExitConfiguration.interfaceName(for: $0), address: "192.168.1.\($0 + 2)") }
            for tunEnabled in [false, true] {
                let config = try object(build(exits: exits, tunEnabled: tunEnabled, aggregationMode: mode))
                XCTAssertEqual(((config["proxy-groups"] as? [[String: Any]])?.first?["proxies"] as? [String])?.count, limit)
                let extra = FlowExit(interfaceName: ExitConfiguration.interfaceName(for: limit), address: "192.168.1.\(limit + 2)")
                XCTAssertThrowsError(try build(exits: exits + [extra], tunEnabled: tunEnabled, aggregationMode: mode))
            }
        }
    }

    func testLocalRulesPrecedeInternetRotationAndKeepOriginalInterface() throws {
        let config = try object(build(bypass: ["192.168.0.0/16", "203.1.2.3/32"]))
        let rules = try XCTUnwrap(config["rules"] as? [String])
        XCTAssertEqual(rules.last, "MATCH,CampusLink")
        XCTAssertTrue(rules.contains("IP-CIDR,192.168.0.0/16,Original,no-resolve"))
        XCTAssertTrue(rules.contains("IP-CIDR,203.1.2.3/32,Original,no-resolve"))
        XCTAssertTrue(rules.contains("IP-CIDR,127.0.0.0/8,Original,no-resolve"))
        XCTAssertTrue(rules.contains("IP-CIDR,224.0.0.0/4,Original,no-resolve"))
        XCTAssertEqual(rules.filter { $0 == "IP-CIDR,192.168.0.0/16,Original,no-resolve" }.count, 1)
        XCTAssertTrue(rules.dropLast().allSatisfy { $0.hasSuffix(",Original,no-resolve") })
    }

    func testLocalListenersAndOptionalFeaturesAreExplicit() throws {
        let config = try object(build())
        XCTAssertEqual(config["mixed-port"] as? Int, 18_797)
        XCTAssertEqual(config["bind-address"] as? String, "127.0.0.1")
        XCTAssertEqual(config["allow-lan"] as? Bool, false)
        XCTAssertEqual(config["external-controller"] as? String, "")
        XCTAssertEqual(config["external-controller-tls"] as? String, "")
        XCTAssertEqual(config["external-controller-unix"] as? String, "/private/tmp/campuslink-tun.ab1234/controller.sock")
        XCTAssertEqual(config["secret"] as? String, secret)
        XCTAssertEqual(config["geo-auto-update"] as? Bool, false)
        let profile = try XCTUnwrap(config["profile"] as? [String: Bool])
        XCTAssertEqual(profile, ["store-selected": false, "store-fake-ip": false])
        XCTAssertEqual((config["sniffer"] as? [String: Bool])?["enable"], false)
        XCTAssertEqual((config["ntp"] as? [String: Bool])?["enable"], false)
        XCTAssertNil(config["proxy-providers"])
        XCTAssertNil(config["rule-providers"])
    }

    func testRejectsInvalidAndAmbiguousInterfacesAndAddresses() throws {
        for physical in ["", "en01", "en16\n", "utun42", "en0;route"] {
            XCTAssertThrowsError(try build(physical: physical), physical)
        }
        for tun in ["utun", "utun01", "utun42\n", "en16", "utun100000", "utun1/2"] {
            XCTAssertThrowsError(try build(tun: tun), tun)
        }
        for address in ["198.18.0.0", "198.18.0.2", "198.18.0.3", "198.18.00.1", "127.0.0.1", "198.18.0.1/30"] {
            XCTAssertThrowsError(try build(address: address), address)
        }
        XCTAssertThrowsError(try build(exits: []))
        XCTAssertThrowsError(try build(exits: [exits[0], exits[0]]))
        XCTAssertThrowsError(try build(exits: [FlowExit(interfaceName: "en0", address: "192.168.1.20")]))
        XCTAssertThrowsError(try build(exits: [FlowExit(interfaceName: "feth100", address: "198.18.0.2")]))
        XCTAssertThrowsError(try build(exits: [FlowExit(interfaceName: "feth100", address: "192.168.01.20")]))
    }

    func testRejectsDNSLoopsCIDRInjectionAndUnsafeControllerPaths() throws {
        for dns in [[], ["system"], ["example.com"], ["127.0.0.1"], ["198.18.0.2"], ["192.168.1.20"],
                    ["223.5.5.5#utun42"], ["223.5.5.5", "223.5.5.5"], Array(repeating: "223.5.5.5", count: 9)] {
            XCTAssertThrowsError(try build(dns: dns), String(describing: dns))
        }
        for cidr in ["0.0.0.0/0", "10.0.0.1/24", "10.0.0.0/033", "10.0.0.0/33", "10.0.0.0/08", "10.0.0.0/8,REJECT", "::/0"] {
            XCTAssertThrowsError(try build(bypass: [cidr]), cidr)
        }
        XCTAssertThrowsError(try build(bypass: Array(repeating: "10.0.0.0/8", count: 257)))
        for path in ["controller.sock", "/controller.sock", "/private/tmp/../controller.sock", "/private//controller.sock",
                     "/private/tmp/controller.sock\n", "/private/tmp/controller.sock/", "/" + String(repeating: "a", count: 104)] {
            XCTAssertThrowsError(try build(controller: path), path)
        }
        for token in ["", "short", String(repeating: "a", count: 129), secret + "\n", secret + "$"] {
            XCTAssertThrowsError(try build(secret: token))
        }
    }

    func testAggregationProtocolRoundTripsAndDecodesOldEvents() throws {
        let snapshot = TunSnapshot(phase: .running, isActive: true, interfaceName: "utun42", exitCount: 10,
                                   detail: "IPv4 接管已开启；不代表出口已通过联网测试。")
        XCTAssertEqual(snapshot.proxyPort, 18_797)
        let event = WorkerEvent(phase: .running, message: "ready", pid: 42, tun: snapshot)
        let encoded = try JSONEncoder().encode(event)
        XCTAssertEqual(try JSONDecoder().decode(WorkerEvent.self, from: encoded).tun, snapshot)
        var legacy = try object(encoded)
        legacy.removeValue(forKey: "tun")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(WorkerEvent.self, from: legacyData).tun)
        let request = WorkerRequest(ownerPID: 42, settings: NetworkSettings(physicalInterface: "en16"), operation: .startAggregation)
        XCTAssertEqual(try JSONDecoder().decode(WorkerRequest.self, from: JSONEncoder().encode(request)).operation, .startAggregation)
    }
}
