import Foundation

private struct RegressionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct UnexpectedCommand: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class ScriptedRoutes {
    struct Command {
        let arguments: [String]
        let quiet: Bool
        let result: Result<String, RegressionFailure>
    }

    var commands: [Command]
    var indices: [UInt32]
    private(set) var calls = 0
    private(set) var indexCalls = 0

    init(_ commands: [Command], indices: [UInt32] = [42, 42]) {
        self.commands = commands
        self.indices = indices
    }

    func run(_ path: String, _ arguments: [String], _ quiet: Bool) throws -> String {
        guard path == "/sbin/route", calls < commands.count else {
            throw UnexpectedCommand(message: "出现未预期的命令：\(path) \(arguments)")
        }
        let command = commands[calls]
        calls += 1
        guard arguments == command.arguments, quiet == command.quiet else {
            throw UnexpectedCommand(message: "命令参数或 quiet 错误：\(arguments)，quiet=\(quiet)")
        }
        return try command.result.get()
    }

    func interfaceIndex(_ name: String) -> UInt32 {
        precondition(name == "utun4", "只能查询本轮 TUN 的 index")
        defer { indexCalls += 1 }
        return indexCalls < indices.count ? indices[indexCalls] : 42
    }

    var ownership: TUNRouteOwnership {
        TUNRouteOwnership(run: run, interfaceIndex: interfaceIndex)
    }
}

@main
private enum TUNRouteOwnershipRegression {
    private static let low = "0.0.0.0/1"
    private static let high = "128.0.0.0/1"
    private static let absent = "route: writing to routing socket: not in table\n"

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw RegressionFailure(message: message) }
    }

    private static func reject(_ operation: () throws -> Void) throws -> String {
        do {
            try operation()
        } catch let error as UnexpectedCommand {
            // An attempted unsafe delete must fail the test, rather than be
            // mistaken for the expected production refusal.
            throw error
        } catch {
            return error.localizedDescription
        }
        throw RegressionFailure(message: "应拒绝未确认的路由状态，实际却成功")
    }

    /// These fixtures model route(8) replies; the harness never executes route.
    private static func reply(routeTo: String = "default", destination: String = "default",
                              mask: String = "128.0.0.0", interface: String = "utun4",
                              flags: String = "UP,DONE,STATIC,PRCLONING,GLOBAL") -> String {
        """
           route to: \(routeTo)
        destination: \(destination)
               mask: \(mask)
          interface: \(interface)
              flags: <\(flags)>
         recvpipe  sendpipe  ssthresh  rtt,msec    rttvar  hopcount      mtu     expire
                0         0         0         0         0         0      1500         0

        """
    }

    private static func get(_ cidr: String = low, _ output: String, quiet: Bool = false) -> ScriptedRoutes.Command {
        .init(arguments: ["-n", "get", "-inet", "-net", cidr], quiet: quiet, result: .success(output))
    }

    private static func failure(_ cidr: String = low, _ message: String, quiet: Bool = false) -> ScriptedRoutes.Command {
        .init(arguments: ["-n", "get", "-inet", "-net", cidr], quiet: quiet,
              result: .failure(RegressionFailure(message: message)))
    }

    private static func delete(_ cidr: String = low, failure message: String? = nil) -> ScriptedRoutes.Command {
        .init(arguments: ["-n", "delete", "-net", cidr, "-interface", "utun4"], quiet: false,
              result: message.map { .failure(RegressionFailure(message: $0)) } ?? .success("delete net \(cidr)\n"))
    }

    private static func verified(_ cidr: String = low, _ output: String, quiet: Bool = false) throws {
        let script = ScriptedRoutes([get(cidr, output, quiet: quiet)])
        try script.ownership.verify(cidr, tunName: "utun4", index: 42, quiet: quiet)
        try require(script.calls == 1 && script.indexCalls == 2,
                    "校验应只做一次精确查询，并在查询前后检查接口 index")
    }

    private static func refused(_ output: String) throws {
        let script = ScriptedRoutes([get(low, output)])
        _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 42) }
        try require(script.calls == 1, "拒绝异常状态时只能进行精确读取")
        let cleanup = ScriptedRoutes([get(low, output, quiet: true)])
        _ = try reject { try cleanup.ownership.withdraw(low, tunName: "utun4", index: 42) }
        try require(cleanup.calls == 1, "异常状态不得触发删除")
    }

    static func main() {
        var tests: [(String, () throws -> Void)] = [
            ("低半 /1 将 destination default 与 /1 掩码结合校验", {
                try verified(low, reply())
            }),
            ("高半 /1 保留独立目的网段", {
                try verified(high, reply(routeTo: "128.0.0.0", destination: "128.0.0.0"))
            }),
            ("显式零地址与 quiet 查询有效", {
                try verified(low, reply(routeTo: "0.0.0.0", destination: "0.0.0.0"), quiet: true)
            }),
            ("not-in-table 不能通过运行期归属校验", {
                let script = ScriptedRoutes([get(low, absent)])
                _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 42) }
                try require(script.calls == 1, "缺失路由仅可查询一次")
            }),
            ("/0 fallback 不能当作本轮 /1", {
                let script = ScriptedRoutes([get(low, reply(mask: "0.0.0.0", interface: "en16",
                                                          flags: "UP,GATEWAY,DONE,STATIC"))])
                _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 42) }
                try require(script.calls == 1, "fallback 不得继续查全表")
            }),
            ("高半查询的 /0 fallback 也不能冒充 /1", {
                let script = ScriptedRoutes([get(high, reply(routeTo: "128.0.0.0", mask: "0.0.0.0",
                                                           interface: "en16", flags: "UP,GATEWAY,DONE,STATIC"))])
                _ = try reject { try script.ownership.verify(high, tunName: "utun4", index: 42) }
            }),
            ("其他 TUN 归属不得删除", {
                try refused(reply(interface: "utun8"))
            }),
            ("相同接口但 GATEWAY 路由不属于接口直连 /1", {
                try refused(reply(flags: "UP,GATEWAY,DONE,STATIC"))
            }),
            ("更具体的 /2 不授权删除", {
                try refused(reply(mask: "192.0.0.0"))
            }),
            ("不连续掩码不授权删除", {
                try refused(reply(mask: "128.0.255.0"))
            }),
            ("错误目的网段不授权删除", {
                try refused(reply(destination: "128.0.0.0"))
            }),
            ("查询目标与请求不一致不授权删除", {
                try refused(reply(routeTo: "128.0.0.0"))
            }),
            ("重复 flags 不授权删除", {
                try refused(reply(flags: "UP,DONE,UP"))
            }),
            ("缺少 UP 标记不授权删除", {
                try refused(reply(flags: "DONE,STATIC"))
            }),
            ("接口名称含额外内容不授权删除", {
                try refused(reply(interface: "utun4 en16"))
            }),
            ("合法回复混入 route 错误不授权删除", {
                try refused(reply() + absent)
            }),
            ("合法回复混入 RTM_GET 错误不授权删除", {
                try refused(reply() + "RTM_GET: No such process\n")
            }),
            ("合法回复混入完整命令路径错误不授权删除", {
                try refused(reply() + "/sbin/route: routing socket: operation timed out\n")
            }),
            ("合法回复混入未知诊断字段不授权删除", {
                try refused(reply() + "warning: routing socket reply truncated\n")
            }),
            ("正常 gateway 和 sockaddrs 字段不影响直连归属", {
                try verified(low, reply() + "gateway: link#23\nsockaddrs: <DST,GATEWAY,NETMASK>\n")
            }),
            ("重复可选 gateway 字段不授权删除", {
                try refused(reply() + "gateway: link#23\ngateway: link#24\n")
            }),
            ("重复可选 sockaddrs 字段不授权删除", {
                try refused(reply() + "sockaddrs: <DST,GATEWAY,NETMASK>\nsockaddrs: <DST>\n")
            }),
            ("flags 缺少尖括号不授权删除", {
                try refused(reply().replacingOccurrences(of: "<UP,DONE,STATIC,PRCLONING,GLOBAL>",
                                                          with: "UP,DONE,STATIC,PRCLONING,GLOBAL"))
            }),
            ("flags 尖括号不配对不授权删除", {
                try refused(reply().replacingOccurrences(of: "<UP,DONE,STATIC,PRCLONING,GLOBAL>",
                                                          with: "<UP,DONE,STATIC,PRCLONING,GLOBAL"))
            }),
            ("作用域 /0 fallback 不能确认 /1 已缺失", {
                try refused(reply(mask: "0.0.0.0", interface: "en16", flags: "UP,GATEWAY,DONE,IFSCOPE"))
            }),
            ("拒绝 /0 fallback 不能确认 /1 已缺失", {
                try refused(reply(mask: "0.0.0.0", interface: "en16", flags: "UP,GATEWAY,DONE,REJECT"))
            }),
            ("fallback 混入超时诊断不能确认 /1 已缺失", {
                try refused(reply(mask: "0.0.0.0", interface: "en16", flags: "UP,GATEWAY,DONE,STATIC")
                            + "RTM_GET: operation timed out\n")
            }),
            ("not-in-table 混入回复不能判为空", {
                try refused(absent + "destination: default\n")
            }),
            ("空输出不授权删除", {
                try refused("")
            }),
            ("查询超时原样向上传递且不删除", {
                let script = ScriptedRoutes([failure(low, "route 执行超时", quiet: true)])
                let message = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(message == "route 执行超时" && script.calls == 1, "查询超时必须保留失败原因")
            }),
            ("查询命令错误不能当作已不存在", {
                let script = ScriptedRoutes([failure(low, "route exit 1: permission denied", quiet: true)])
                let message = try reject { try script.ownership.withdraw(low, tunName: nil, index: nil) }
                try require(message.contains("permission denied") && script.calls == 1,
                            "命令失败必须阻止确认清理")
            }),
            ("查询前接口 index 改变时不读路由", {
                let script = ScriptedRoutes([], indices: [43])
                _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 42) }
                try require(script.calls == 0 && script.indexCalls == 1, "已替换接口不得继续读取并采用结果")
            }),
            ("查询期间接口 index 改变时拒绝校验", {
                let script = ScriptedRoutes([get(low, reply())], indices: [42, 43])
                _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 42) }
                try require(script.calls == 1 && script.indexCalls == 2, "必须检查查询后的接口 index")
            }),
            ("零 index 不成立且不读路由", {
                let script = ScriptedRoutes([])
                _ = try reject { try script.ownership.verify(low, tunName: "utun4", index: 0) }
                try require(script.calls == 0, "无效 index 不得通过")
            }),
            ("撤销前接口被替换时不删除", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true)], indices: [43])
                _ = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 1 && script.indexCalls == 1, "删除前必须验证仍为原接口")
            }),
            ("有精确路由但缺少 owner 时不删除", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true)])
                _ = try reject { try script.ownership.withdraw(low, tunName: nil, index: nil) }
                try require(script.calls == 1, "缺 owner 不能删除已存在路由")
            }),
            ("中断添加仅留下 journal 意图且查无路由可清理", {
                let script = ScriptedRoutes([get(low, absent, quiet: true)])
                try script.ownership.withdraw(low, tunName: nil, index: nil)
                try require(script.calls == 1 && script.indexCalls == 0,
                            "已证实不存在时无需 owner，不应删除或查询接口")
            }),
            ("中断添加回落 /0 可清理意图", {
                let script = ScriptedRoutes([get(low, reply(mask: "0.0.0.0", interface: "en16",
                                                          flags: "UP,GATEWAY,DONE,STATIC"), quiet: true)])
                try script.ownership.withdraw(low, tunName: nil, index: nil)
                try require(script.calls == 1 && script.indexCalls == 0, "仅 /0 fallback 不应删除")
            }),
            ("正常 /0 fallback 含 gateway 和 sockaddrs 仍可确认 /1 缺失", {
                let fallback = reply(mask: "0.0.0.0", interface: "en16", flags: "UP,GATEWAY,DONE,STATIC")
                    + "gateway: 10.10.2.1\nsockaddrs: <DST,GATEWAY,NETMASK>\n"
                let script = ScriptedRoutes([get(low, fallback, quiet: true)])
                try script.ownership.withdraw(low, tunName: nil, index: nil)
                try require(script.calls == 1 && script.indexCalls == 0,
                            "默认网关属于合法 /0 fallback，不能被当作本轮 /1 删除")
            }),
            ("撤销后 not-in-table 才确认已清理", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(), get(low, absent, quiet: true)])
                try script.ownership.withdraw(low, tunName: "utun4", index: 42)
                try require(script.calls == 3 && script.indexCalls >= 1,
                            "撤销必须精确查询、限定接口删除、再次精确查询")
            }),
            ("撤销后回落 /0 可确认 /1 消失", {
                let fallback = reply(mask: "0.0.0.0", interface: "en16", flags: "UP,GATEWAY,DONE,STATIC")
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(), get(low, fallback, quiet: true)])
                try script.ownership.withdraw(low, tunName: "utun4", index: 42)
                try require(script.calls == 3, "删除后的 /0 fallback 应明确确认为 /1 缺失")
            }),
            ("高半 /1 撤销使用其精确 CIDR", {
                let output = reply(routeTo: "128.0.0.0", destination: "128.0.0.0")
                let script = ScriptedRoutes([get(high, output, quiet: true), delete(high), get(high, absent, quiet: true)])
                try script.ownership.withdraw(high, tunName: "utun4", index: 42)
                try require(script.calls == 3, "高半撤销必须精确使用高半 CIDR")
            }),
            ("删除失败不得宣称清理成功", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(failure: "模拟删除失败")])
                let message = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 2 && message == "模拟删除失败", "删除失败必须向上传递")
            }),
            ("删除后精确路由仍存在应保留恢复记录", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(), get(low, reply(), quiet: true)])
                _ = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 3, "删除后仍在不应自动重复删除")
            }),
            ("删除后精确路由归其他 owner 仍不能宣称清理成功", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(),
                                             get(low, reply(interface: "utun8"), quiet: true)])
                _ = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 3, "重现他人路由不得继续删除")
            }),
            ("删除后查询超时不能宣称清理成功", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(),
                                             failure(low, "删除后查询超时", quiet: true)])
                let message = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 3 && message == "删除后查询超时", "删除后验证错误不能忽略")
            }),
            ("删除后不可解析的回复不能宣称清理成功", {
                let script = ScriptedRoutes([get(low, reply(), quiet: true), delete(), get(low, "", quiet: true)])
                _ = try reject { try script.ownership.withdraw(low, tunName: "utun4", index: 42) }
                try require(script.calls == 3, "删除后无法判定时应保留恢复记录")
            }),
            ("固定 CIDR 白名单拒绝任意网段且不执行命令", {
                for cidr in ["default", "0.0.0.0/0", "1.2.3.4/32", "0.0.0.0/1; echo bad"] {
                    let script = ScriptedRoutes([])
                    _ = try reject { try script.ownership.verify(cidr, tunName: "utun4", index: 42) }
                    _ = try reject { try script.ownership.withdraw(cidr, tunName: "utun4", index: 42) }
                    try require(script.calls == 0, "未授权 CIDR 不得传给 route")
                }
            })
        ]

        for flag in ["IFSCOPE", "HOST", "REJECT", "BLACKHOLE", "CONDEMNED"] {
            tests.append(("\(flag) 路由不授权删除", { try refused(reply(flags: "UP,DONE,STATIC,\(flag)")) }))
        }
        for field in ["route to", "destination", "mask", "interface", "flags"] {
            tests.append(("缺少 \(field) 字段不授权删除", {
                let output = reply().split(separator: "\n").filter {
                    !$0.trimmingCharacters(in: .whitespaces).hasPrefix("\(field):")
                }.joined(separator: "\n")
                try refused(output)
            }))
            tests.append(("重复 \(field) 字段不授权删除", {
                let line = reply().split(separator: "\n").first {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("\(field):")
                }!
                try refused(reply() + "\(line)\n")
            }))
        }
        for address in ["256.0.0.0", "0.0.0", "0.0.0.0.0", "-1.0.0.0", "０.0.0.0"] {
            tests.append(("非法 IPv4 \(address) 不授权删除", { try refused(reply(destination: address)) }))
        }

        var failed = 0
        for (name, operation) in tests {
            do {
                try operation()
                print("PASS \(name)")
            } catch {
                failed += 1
                print("FAIL \(name)：\(error.localizedDescription)")
            }
        }
        print("\n\(tests.count - failed) / \(tests.count) 项精确路由离线回归通过；仅执行注入模拟，无系统路由读取或修改。")
        if failed != 0 { exit(1) }
    }
}
