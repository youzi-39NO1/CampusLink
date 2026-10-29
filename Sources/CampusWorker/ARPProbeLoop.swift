import Foundation

struct ARPProbeStatistics {
    let probesSent: Int
    let probesExpected: Int
    let sendingDuration: TimeInterval
    let listeningDuration: TimeInterval

    var summary: String {
        "已发送 \(probesSent) / \(probesExpected) 次，发送耗时 \(String(format: "%.2f", sendingDuration)) 秒，末包后监听 \(String(format: "%.2f", listeningDuration)) 秒"
    }
}

enum ARPProbeError: LocalizedError {
    case message(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .cancelled: return "ARP 探测已取消。"
        }
    }
}

/// Runs the same bounded timing loop for discovery and final conflict checks.
/// The clock and I/O closures allow offline regression without sending ARP.
enum ARPProbeLoop {
    static let minimumSendInterval: TimeInterval = 0.02
    static let listeningInterval: TimeInterval = 2

    static func run(schedule: [TimeInterval], started: TimeInterval,
                    shouldStop: () -> Bool, sendProbe: (Int) throws -> Void,
                    receivePackets: () throws -> Void,
                    now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) throws -> ARPProbeStatistics {
        guard let lastPlannedSend = schedule.last else {
            throw ARPProbeError.message("没有需要探测的 IPv4 地址。")
        }
        // Include the random per-address probe spacing as well as rate limiting.
        // Scheduling/I/O overhead may use the grace period, but cannot run forever.
        let sendBudget = max(4, max(lastPlannedSend - started,
                                    Double(schedule.count) * minimumSendInterval) + 5)
        let sendDeadline = started + sendBudget
        var sent = 0
        var nextSendAt = started
        var lastSentAt: TimeInterval?

        do {
            while true {
                if shouldStop() { throw ARPProbeError.cancelled }
                var current = now()
                if sent < schedule.count {
                    guard current < sendDeadline else {
                        throw ARPProbeError.message("ARP 探测未完整发送：发送阶段超过 \(String(format: "%.2f", sendBudget)) 秒上限。")
                    }
                    if current >= max(schedule[sent], nextSendAt) {
                        try sendProbe(sent)
                        sent += 1
                        current = now()
                        lastSentAt = current
                        // Never catch up with a burst when the planned times slip.
                        nextSendAt = current + minimumSendInterval
                        guard current < sendDeadline else {
                            throw ARPProbeError.message("ARP 发送阶段超过 \(String(format: "%.2f", sendBudget)) 秒上限，探测结果未采用。")
                        }
                    }
                } else if let lastSentAt, current >= lastSentAt + listeningInterval {
                    // Drain once more at the end of the full listening window.
                    try receivePackets()
                    if shouldStop() { throw ARPProbeError.cancelled }
                    return ARPProbeStatistics(probesSent: sent, probesExpected: schedule.count,
                                              sendingDuration: lastSentAt - started,
                                              listeningDuration: now() - lastSentAt)
                }

                try receivePackets()
                if shouldStop() { throw ARPProbeError.cancelled }
                current = now()
                let nextActionAt = sent < schedule.count
                    ? min(sendDeadline, max(schedule[sent], nextSendAt))
                    : lastSentAt! + listeningInterval
                // Wake for the next send instead of accumulating a fixed sleep
                // on top of packet processing and heartbeat overhead.
                let delay = min(0.01, nextActionAt - current)
                if delay > 0 { sleep(delay) }
            }
        } catch ARPProbeError.cancelled {
            throw ARPProbeError.cancelled
        } catch {
            let sendFinishedAt = (sent == schedule.count ? lastSentAt : nil) ?? now()
            let progress = "已发送 \(sent) / \(schedule.count) 次，发送耗时 \(String(format: "%.2f", max(0, sendFinishedAt - started))) 秒"
            throw ARPProbeError.message("\(error.localizedDescription)（\(progress)）")
        }
    }
}
