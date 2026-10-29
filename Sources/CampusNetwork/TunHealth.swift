import Foundation

/// A fixed HTTPS check measures reachability to this target, not whether the
/// whole Internet is available. The worker owns cancellation and networking.
public enum TunHealthProbe {
    public static let url = "https://www.baidu.com/"
    public static let expectedStatus = "200-399"
    public static let timeoutMilliseconds = 2_500
    public static let interval: TimeInterval = 30

    /// In the pinned core a /delay HTTP 200 can still mean an unexpected
    /// upstream status. Its per-URL alive state is the authoritative result.
    public static func passed(delay: [String: Any], proxy: [String: Any], name: String) -> Bool {
        guard let milliseconds = delay["delay"] as? Int, milliseconds > 0,
              proxy["name"] as? String == name,
              let extra = proxy["extra"] as? [String: Any],
              let state = extra[url] as? [String: Any],
              state["alive"] as? Bool == true else { return false }
        return true
    }
}

/// Requires two complete failed rounds; one passing exit resets the streak.
public struct TunHealthState {
    public private(set) var consecutiveFailedRounds = 0

    public init() {}

    @discardableResult public mutating func record(passingExitCount: Int) -> Bool {
        if passingExitCount > 0 { consecutiveFailedRounds = 0 }
        else { consecutiveFailedRounds += 1 }
        return consecutiveFailedRounds >= 2
    }
}
