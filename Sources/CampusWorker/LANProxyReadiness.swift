import CampusNetwork
import Foundation

/// Pure checks for the pinned core's /configs and lsof field output. Neither
/// a successful controller connection nor an unrelated listener proves that
/// this worker's LAN service is ready.
enum LANProxyReadiness {
    static func configurationMatches(_ configuration: [String: Any], settings: LANProxySettings,
                                     bindingCIDR: String, exposed: Bool) -> Bool {
        let parts = bindingCIDR.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), (1...30).contains(prefix),
              String(prefix) == parts[1],
              let actualCIDR = try? LANProxyAddress.subnet(
                address: settings.listenAddress, netmask: NetworkValidation.text(UInt32.max << (32 - prefix))),
              actualCIDR == bindingCIDR else { return false }
        guard (try? settings.validate()) != nil,
              let tun = configuration["tun"] as? [String: Any],
              tun["enable"] as? Bool == false,
              tun["auto-route"] as? Bool == false,
              configuration["mixed-port"] as? Int == (exposed ? 0 : TunConfiguration.proxyPort),
              configuration["port"] as? Int == 0,
              configuration["socks-port"] as? Int == 0,
              configuration["redir-port"] as? Int == 0,
              configuration["tproxy-port"] as? Int == 0,
              configuration["allow-lan"] as? Bool == exposed,
              configuration["lan-allowed-ips"] as? [String] == [bindingCIDR],
              let skip = optionalStringArray(configuration["skip-auth-prefixes"]), skip.isEmpty,
              let disallowed = optionalStringArray(configuration["lan-disallowed-ips"]), disallowed.isEmpty,
              let authentication = optionalStringArray(configuration["authentication"]) else { return false }
        // GetGeneral returns Authenticator.Users(), which contains usernames
        // only. Passwords are intentionally absent from the response.
        return authentication == (exposed && settings.authenticationEnabled ? [settings.username] : [])
    }

    static func ownsListener(output: String, pid: Int32, address: String, port: Int) -> Bool {
        guard pid > 1, (1_024...65_535).contains(port),
              let value = try? NetworkValidation.ipv4(address), NetworkValidation.text(value) == address else { return false }
        let fields = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard fields.first == "p\(pid)" else { return false }
        var endpoints = 0
        for field in fields.dropFirst() {
            if field == "n\(address):\(port)" {
                endpoints += 1
            } else if field.first == "f" {
                let descriptor = field.dropFirst()
                guard !descriptor.isEmpty, descriptor.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
            } else {
                // Includes additional PIDs, wildcard/foreign endpoints,
                // unexpected lsof fields, and malformed/truncated records.
                return false
            }
        }
        return endpoints == 1
    }

    private static func optionalStringArray(_ value: Any?) -> [String]? {
        if value is NSNull { return [] }
        return value as? [String]
    }
}
