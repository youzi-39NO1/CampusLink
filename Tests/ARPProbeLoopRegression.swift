import Foundation

private struct RegressionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class VirtualClock {
    var time: TimeInterval
    var sleepOverhead: TimeInterval = 0
    private(set) var sleeps: [TimeInterval] = []

    init(_ time: TimeInterval = 100) { self.time = time }

    func sleep(_ duration: TimeInterval) {
        precondition(duration > 0 && duration <= 0.010_001)
        sleeps.append(duration)
        time += duration + sleepOverhead
    }
}

@main
private enum ARPProbeLoopRegression {
    private static let tolerance: TimeInterval = 0.000_001

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw RegressionFailure(message: message) }
    }

    private static func rejection(_ operation: () throws -> ARPProbeStatistics) throws -> String {
        do {
            _ = try operation()
        } catch ARPProbeError.message(let message) {
            return message
        } catch {
            throw RegressionFailure(message: "应报告有进度的失败，实际为：\(error.localizedDescription)")
        }
        throw RegressionFailure(message: "应拒绝采用探测结果，实际却成功")
    }

    private static func cancellation(_ operation: () throws -> ARPProbeStatistics) throws {
        do {
            _ = try operation()
        } catch ARPProbeError.cancelled {
            return
        } catch {
            throw RegressionFailure(message: "取消应保留 cancelled 错误，实际为：\(error.localizedDescription)")
        }
        throw RegressionFailure(message: "应取消，实际却成功")
    }

    private static func requireProgress(_ message: String, sent: Int, expected: Int,
                                        duration: TimeInterval, reason: String) throws {
        try require(message.contains("已发送 \(sent) / \(expected) 次"), "错误缺少准确发送计数：\(message)")
        let elapsed = String(format: "%.2f", duration)
        try require(message.contains("发送耗时 \(elapsed) 秒"), "错误缺少准确发送耗时：\(message)")
        try require(message.contains(reason), "错误缺少原始失败原因：\(message)")
    }

    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("384 包在抓包和调度延迟下完整发送，末包后完整监听", bulkWithOverhead),
            ("发包完成后至少间隔 20 毫秒，无追赶突发", rateLimit),
            ("发送预算耗尽时拒绝并保留准确计数", incompleteDeadline),
            ("最后一包执行超过预算也拒绝采用", finalSendExceedsDeadline),
            ("发包底层错误包含成功计数和原因", sendFailure),
            ("抓包底层错误包含成功计数和原因", receiveFailure),
            ("末尾抓包失败不能返回成功", finalReceiveFailure),
            ("发送阶段及时取消并保留取消类型", cancelDuringSend),
            ("监听阶段及时取消并保留取消类型", cancelDuringListening),
            ("单地址三轮慢计划使用计划时间预算", slowThreeProbeSchedule)
        ]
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
        print("\n\(tests.count - failed) / \(tests.count) 项离线回归通过；未发送网络报文，未修改网络配置。")
        if failed != 0 { exit(1) }
    }

    private static func bulkWithOverhead() throws {
        let clock = VirtualClock()
        let started = clock.time
        clock.sleepOverhead = 0.002
        let schedule = (0..<384).map { started + Double($0) * 0.02 }
        var completions: [TimeInterval] = []
        var receiveTimes: [TimeInterval] = []
        let statistics = try ARPProbeLoop.run(schedule: schedule, started: started, shouldStop: { false },
                                              sendProbe: { index in
            try require(index == completions.count, "发送索引必须连续")
            try require(clock.time + tolerance >= schedule[index], "不能早于计划发送")
            clock.time += 0.003
            completions.append(clock.time)
        }, receivePackets: {
            receiveTimes.append(clock.time)
            clock.time += 0.007
        }, now: { clock.time }, sleep: clock.sleep)
        try require(completions.count == 384 && statistics.probesSent == 384
                    && statistics.probesExpected == 384, "128 个地址的 384 次探测应完整发送")
        let lastSentAt = try unwrap(completions.last, "没有完成发送")
        let finalReceiveAt = try unwrap(receiveTimes.last, "没有执行监听")
        let oldDeadline = max(started + 4, schedule.last! + 2)
        try require(lastSentAt > oldDeadline, "回归场景必须复现旧实现尚未发完就超时的条件")
        try require(abs(statistics.sendingDuration - (lastSentAt - started)) < tolerance,
                    "发送耗时应按实际末包完成时间统计")
        try require(statistics.listeningDuration >= 2 && finalReceiveAt + tolerance >= lastSentAt + 2,
                    "实际末包后必须继续抓包满 2 秒")
        try require(abs(statistics.listeningDuration - (clock.time - lastSentAt)) < tolerance,
                    "监听统计应包含末尾抓包耗时")
        try require(statistics.summary.contains("384 / 384"), "成功日志应包含发送进度")
    }

    private static func rateLimit() throws {
        let clock = VirtualClock()
        let started = clock.time
        var starts: [TimeInterval] = []
        var completions: [TimeInterval] = []
        // A late first send must not trigger a burst to catch the old schedule.
        clock.time += 0.4
        let statistics = try ARPProbeLoop.run(schedule: (0..<100).map { started + Double($0) * 0.02 },
                                              started: started, shouldStop: { false }, sendProbe: { _ in
            starts.append(clock.time)
            clock.time += 0.003
            completions.append(clock.time)
        }, receivePackets: { clock.time += 0.001 }, now: { clock.time }, sleep: clock.sleep)
        try require(statistics.probesSent == 100, "应发送全部报文")
        for index in 1..<starts.count {
            try require(starts[index] - completions[index - 1] + tolerance >= 0.02,
                        "第 \(index + 1) 包早于前一包完成后 20 毫秒")
        }
    }

    private static func incompleteDeadline() throws {
        let clock = VirtualClock()
        let started = clock.time
        var sent = 0
        let message = try rejection {
            try ARPProbeLoop.run(schedule: (0..<384).map { started + Double($0) * 0.02 }, started: started,
                                 shouldStop: { false }, sendProbe: { _ in sent += 1 },
                                 receivePackets: { clock.time += 0.5 }, now: { clock.time }, sleep: clock.sleep)
        }
        try require(sent > 0 && sent < 384, "应在报文未发完时耗尽预算")
        try require(clock.time - started < 13.2, "发送阶段必须有时间上限")
        try requireProgress(message, sent: sent, expected: 384, duration: clock.time - started, reason: "超过")
    }

    private static func finalSendExceedsDeadline() throws {
        let clock = VirtualClock()
        let started = clock.time
        let message = try rejection {
            try ARPProbeLoop.run(schedule: [started], started: started, shouldStop: { false }, sendProbe: { _ in
                clock.time += 5.03
            }, receivePackets: {}, now: { clock.time }, sleep: clock.sleep)
        }
        try requireProgress(message, sent: 1, expected: 1, duration: 5.03, reason: "未采用")
    }

    private static func sendFailure() throws {
        let clock = VirtualClock()
        let started = clock.time
        var sent = 0
        let message = try rejection {
            try ARPProbeLoop.run(schedule: (0..<4).map { started + Double($0) * 0.02 }, started: started,
                                 shouldStop: { false }, sendProbe: { index in
                if index == 2 { throw RegressionFailure(message: "模拟发包写入失败") }
                sent += 1
                clock.time += 0.001
            }, receivePackets: {}, now: { clock.time }, sleep: clock.sleep)
        }
        try require(sent == 2, "失败包不能计入已发送")
        try requireProgress(message, sent: 2, expected: 4, duration: clock.time - started, reason: "模拟发包写入失败")
    }

    private static func receiveFailure() throws {
        let clock = VirtualClock()
        let started = clock.time
        var sent = 0
        var receives = 0
        let message = try rejection {
            try ARPProbeLoop.run(schedule: (0..<4).map { started + Double($0) * 0.2 }, started: started,
                                 shouldStop: { false }, sendProbe: { _ in sent += 1 }, receivePackets: {
                receives += 1
                if receives == 3 { throw RegressionFailure(message: "模拟抓包读取失败") }
                clock.time += 0.001
            }, now: { clock.time }, sleep: clock.sleep)
        }
        try require(sent == 1, "应在后续计划发包前模拟抓包失败")
        try requireProgress(message, sent: 1, expected: 4, duration: clock.time - started, reason: "模拟抓包读取失败")
    }

    private static func finalReceiveFailure() throws {
        let clock = VirtualClock()
        let started = clock.time
        let message = try rejection {
            try ARPProbeLoop.run(schedule: [started], started: started, shouldStop: { false }, sendProbe: { _ in },
                                 receivePackets: {
                if clock.time + tolerance >= started + 2 { throw RegressionFailure(message: "模拟末尾抓包失败") }
            }, now: { clock.time }, sleep: clock.sleep)
        }
        try require(clock.time + tolerance >= started + 2, "应在完整监听窗口末尾失败")
        try requireProgress(message, sent: 1, expected: 1, duration: 0, reason: "模拟末尾抓包失败")
    }

    private static func cancelDuringSend() throws {
        let clock = VirtualClock()
        let started = clock.time
        var sent = 0
        try cancellation {
            try ARPProbeLoop.run(schedule: (0..<384).map { started + Double($0) * 0.02 }, started: started,
                                 shouldStop: { sent == 5 }, sendProbe: { _ in sent += 1 }, receivePackets: {},
                                 now: { clock.time }, sleep: clock.sleep)
        }
        try require(sent == 5 && clock.time - started < 0.11, "发送中取消后不能继续发送或等待完整预算")
    }

    private static func cancelDuringListening() throws {
        let clock = VirtualClock()
        let started = clock.time
        var lastSentAt: TimeInterval?
        try cancellation {
            try ARPProbeLoop.run(schedule: [started], started: started, shouldStop: {
                guard let lastSentAt else { return false }
                return clock.time >= lastSentAt + 0.5
            }, sendProbe: { _ in lastSentAt = clock.time }, receivePackets: {},
                                 now: { clock.time }, sleep: clock.sleep)
        }
        try require(clock.time - started >= 0.5 && clock.time - started < 0.52,
                    "监听中取消应及时退出，不能等完整 2 秒")
    }

    private static func slowThreeProbeSchedule() throws {
        let clock = VirtualClock()
        let started = clock.time
        let schedule = [0.95, 2.85, 4.75].map { started + $0 }
        var starts: [TimeInterval] = []
        let statistics = try ARPProbeLoop.run(schedule: schedule, started: started, shouldStop: { false }, sendProbe: { _ in
            starts.append(clock.time)
            clock.time += 0.5
        }, receivePackets: { clock.time += 0.001 }, now: { clock.time }, sleep: clock.sleep)
        try require(statistics.probesSent == 3, "单地址三轮探测必须完整发送")
        try require(statistics.sendingDuration > Double(schedule.count) * 0.02 + 5,
                    "场景必须超过仅按包数估算的错误预算")
        for index in starts.indices {
            try require(starts[index] + tolerance >= schedule[index], "随机轮次间隔不能被压缩")
        }
        try require(statistics.listeningDuration >= 2, "少量目标也须完整监听 2 秒")
    }

    private static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw RegressionFailure(message: message) }
        return value
    }
}
