import Foundation
import XCTest
@testable import CampusNetwork

final class TunHealthTests: XCTestCase {
    private func proxy(name: String = "Exit-feth100", alive: Bool, url: String = TunHealthProbe.url) -> [String: Any] {
        ["name": name, "extra": [url: ["alive": alive]]]
    }

    func testUnexpectedUpstreamStatusCannotPassFromDelayHTTP200Alone() {
        let delay: [String: Any] = ["delay": 15]
        XCTAssertFalse(TunHealthProbe.passed(delay: delay, proxy: proxy(alive: false), name: "Exit-feth100"))
        XCTAssertTrue(TunHealthProbe.passed(delay: delay, proxy: proxy(alive: true), name: "Exit-feth100"))
    }

    func testWrongExitOrDifferentURLCannotSupplyCachedPassingState() {
        let delay: [String: Any] = ["delay": 15]
        XCTAssertFalse(TunHealthProbe.passed(delay: delay, proxy: proxy(name: "Exit-feth102", alive: true), name: "Exit-feth100"))
        XCTAssertFalse(TunHealthProbe.passed(delay: delay, proxy: proxy(alive: true, url: "http://127.0.0.1:18797/"), name: "Exit-feth100"))
        XCTAssertFalse(TunHealthProbe.passed(delay: [:], proxy: proxy(alive: true), name: "Exit-feth100"))
        XCTAssertFalse(TunHealthProbe.passed(delay: ["delay": 0], proxy: proxy(alive: true), name: "Exit-feth100"))
    }

    func testOnlyTwoConsecutiveCompletelyFailedRoundsWithdrawRoutes() {
        var state = TunHealthState()
        XCTAssertFalse(state.record(passingExitCount: 0))
        XCTAssertEqual(state.consecutiveFailedRounds, 1)
        XCTAssertFalse(state.record(passingExitCount: 1))
        XCTAssertEqual(state.consecutiveFailedRounds, 0)
        XCTAssertFalse(state.record(passingExitCount: 0))
        XCTAssertTrue(state.record(passingExitCount: 0))
    }
}
