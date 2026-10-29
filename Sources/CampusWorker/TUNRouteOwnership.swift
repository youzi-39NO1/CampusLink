import Foundation

private struct TUNRouteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Queries only the two unscoped IPv4 networks owned by this worker. A
/// successful `route get` exit status alone does not establish route presence.
/// Command errors and ambiguous output must leave the recovery journal intact.
struct TUNRouteOwnership {
    let run: (String, [String], Bool) throws -> String
    let interfaceIndex: (String) -> UInt32

    func verify(_ cidr: String, tunName: String, index: UInt32, quiet: Bool = false) throws {
        try checkInterface(tunName, index: index)
        guard let route = try lookup(cidr, quiet: quiet), route.interface == tunName,
              !route.flags.contains("GATEWAY") else {
            throw TUNRouteError(message: "\(cidr) 未精确指向本轮拥有的 TUN。")
        }
        try checkInterface(tunName, index: index)
    }

    /// Return only after absence is established, including an interrupted add
    /// that never installed its journaled route. Never delete another owner.
    func withdraw(_ cidr: String, tunName: String?, index: UInt32?) throws {
        guard let route = try lookup(cidr, quiet: true) else { return }
        guard let tunName, let index, route.interface == tunName,
              !route.flags.contains("GATEWAY") else {
            throw TUNRouteError(message: "\(cidr) 或 TUN 的归属已变化，未删除不确定归属的路由。")
        }
        try checkInterface(tunName, index: index)
        _ = try run("/sbin/route", ["-n", "delete", "-net", cidr, "-interface", tunName], false)
        guard try lookup(cidr, quiet: true) == nil else {
            throw TUNRouteError(message: "\(cidr) 撤销后仍存在，未确认恢复。")
        }
    }

    private func checkInterface(_ name: String, index: UInt32) throws {
        guard index != 0, interfaceIndex(name) == index else {
            throw TUNRouteError(message: "TUN 接口已移除或同名接口被替换。")
        }
    }

    private struct Route {
        let interface: String
        let flags: Set<String>
    }

    private func lookup(_ cidr: String, quiet: Bool) throws -> Route? {
        let expected: UInt32
        switch cidr {
        case "0.0.0.0/1": expected = 0
        case "128.0.0.0/1": expected = 0x8000_0000
        default: throw TUNRouteError(message: "拒绝查询未记录的系统接管网段。")
        }
        let output = try run("/sbin/route", ["-n", "get", "-inet", "-net", cidr], quiet)
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // macOS route(8) can report ESRCH in its response and still exit 0.
        if lines == ["route: writing to routing socket: not in table"] { return nil }

        func invalid() -> TUNRouteError {
            TUNRouteError(message: "\(cidr) 精确路由查询返回了无法确认的状态，保留恢复记录。")
        }
        let required = Set(["route to", "destination", "mask", "interface", "flags"])
        let allowed = required.union(["gateway", "sockaddrs"])
        var fields: [String: String] = [:]
        for line in lines {
            let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count == 2 else { continue } // route metrics have no colon.
            // route(8) diagnostics (including RTM_GET errors) must not be
            // accepted alongside an otherwise valid reply.
            guard allowed.contains(pieces[0]) else { throw invalid() }
            guard fields.updateValue(pieces[1], forKey: pieces[0]) == nil else { throw invalid() }
        }
        guard let requested = fields["route to"].flatMap(ipv4), requested == expected,
              let destination = fields["destination"].flatMap(ipv4),
              let mask = fields["mask"].flatMap(ipv4),
              let name = fields["interface"], !name.isEmpty,
              name.range(of: "^[a-zA-Z][a-zA-Z0-9]*$", options: .regularExpression) != nil,
              let flagText = fields["flags"], flagText.first == "<", flagText.last == ">" else {
            throw invalid()
        }
        let flagNames = flagText.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let flags = Set(flagNames)
        guard flags.count == flagNames.count, flags.contains("UP"),
              flagNames.allSatisfy({ $0.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil }),
              flags.isDisjoint(with: ["IFSCOPE", "HOST", "REJECT", "BLACKHOLE", "CONDEMNED"]) else {
            throw invalid()
        }
        if destination == expected, mask == 0x8000_0000 {
            return Route(interface: name, flags: flags)
        }
        // A successful fallback to /0 is not an exact /1. More-specific or
        // unrelated replies are ambiguous and must not authorize cleanup.
        if destination == 0, mask == 0 { return nil }
        throw invalid()
    }

    /// `-n` still prints address zero as "default", including for a /1.
    private func ipv4(_ text: String) -> UInt32? {
        if text == "default" { return 0 }
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return nil }
        var value: UInt32 = 0
        for piece in pieces {
            guard !piece.isEmpty, piece.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let octet = UInt8(piece) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }
}
