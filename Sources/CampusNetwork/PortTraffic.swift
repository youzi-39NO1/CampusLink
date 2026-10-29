import Foundation

public struct PortTrafficRate: Equatable, Sendable {
    public let receivedBytesPerSecond: Double
    public let sentBytesPerSecond: Double
    public let sampleUptime: TimeInterval

    public init(receivedBytesPerSecond: Double, sentBytesPerSecond: Double, sampleUptime: TimeInterval) {
        self.receivedBytesPerSecond = receivedBytesPerSecond
        self.sentBytesPerSecond = sentBytesPerSecond
        self.sampleUptime = sampleUptime
    }

    /// Both worker and UI use the same machine's monotonic system uptime.
    /// Unknown, future, and three-second-old samples cannot animate traffic.
    public func isFresh(at uptime: TimeInterval) -> Bool {
        let age = uptime - sampleUptime
        return uptime.isFinite && sampleUptime.isFinite && sampleUptime >= 0
            && age >= 0 && age < 3
            && receivedBytesPerSecond.isFinite && receivedBytesPerSecond >= 0
            && sentBytesPerSecond.isFinite && sentBytesPerSecond >= 0
    }
}

/// Calculates rates from consecutive worker counter samples. An absent entry
/// means unknown, while a measured idle interval returns an explicit zero.
/// Sampling never sends packets or uses the UI's animation clock as data.
public struct PortTrafficSampler: Sendable {
    private struct Identity: Equatable, Sendable {
        let interfaceName: String
        let mac: String
        let address: String
    }

    private struct Sample: Sendable {
        let identity: Identity
        let received: UInt64
        let sent: UInt64
        let uptime: TimeInterval
    }

    private var previous: [Int: Sample] = [:]
    private var lastSampleUptime: TimeInterval?

    public init() {}

    public mutating func reset() {
        previous.removeAll()
        lastSampleUptime = nil
    }

    /// Missing/changed identity, down interfaces and counter rollback reset
    /// only that port. Late, duplicate or reordered events reset the sample
    /// sequence. A gap beyond the chosen sampling interval, or an interval
    /// below 100 ms, establishes a new baseline. Low-power UI polling can
    /// skip a two-second event; its latest event must still be fresh (<3s).
    public mutating func consume(exits: [ExitSnapshot], sampleUptime: TimeInterval,
                                 receivedAtUptime: TimeInterval,
                                 maximumSampleInterval: TimeInterval = 3) -> [Int: PortTrafficRate] {
        let age = receivedAtUptime - sampleUptime
        guard sampleUptime.isFinite, sampleUptime >= 0, receivedAtUptime.isFinite,
              maximumSampleInterval.isFinite, maximumSampleInterval >= 0.1,
              age >= 0, age < 3,
              lastSampleUptime.map({ sampleUptime > $0 }) ?? true,
              Set(exits.map(\.index)).count == exits.count else {
            // Retain the watermark so a sequence of old files cannot turn
            // a rejected older event back into a usable counter baseline.
            previous.removeAll()
            return [:]
        }
        lastSampleUptime = sampleUptime
        var next: [Int: Sample] = [:]
        var rates: [Int: PortTrafficRate] = [:]
        for exit in exits {
            guard exit.status == .ready, exit.isUp == true,
                  let mac = exit.mac, !mac.isEmpty, let address = exit.address, !address.isEmpty,
                  let received = exit.receivedBytes, let sent = exit.sentBytes else { continue }
            let identity = Identity(interfaceName: exit.interfaceName, mac: mac, address: address)
            let current = Sample(identity: identity, received: received, sent: sent, uptime: sampleUptime)
            next[exit.index] = current
            guard let old = previous[exit.index], old.identity == identity,
                  received >= old.received, sent >= old.sent else { continue }
            let interval = sampleUptime - old.uptime
            guard interval >= 0.1, interval <= maximumSampleInterval else { continue }
            rates[exit.index] = PortTrafficRate(
                receivedBytesPerSecond: Double(received - old.received) / interval,
                sentBytesPerSecond: Double(sent - old.sent) / interval,
                sampleUptime: sampleUptime)
        }
        previous = next
        return rates
    }
}
