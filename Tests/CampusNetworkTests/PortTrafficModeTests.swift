import CampusNetwork
import Darwin
import XCTest

final class PortTrafficModeTests: XCTestCase {
    private func exit(received: UInt64) -> ExitSnapshot {
        ExitSnapshot(index: 0, status: .ready, mac: "02:00:00:00:00:01", address: "10.10.2.2",
                     receivedBytes: received, sentBytes: 0, flags: UInt32(IFF_UP))
    }

    func testLowPowerCanSkipOneEventWithoutLosingFreshCounterAverage() throws {
        var sampler = PortTrafficSampler()
        let interval = AggregationMode.lowPower.statisticsInterval * 3
        XCTAssertTrue(sampler.consume(exits: [exit(received: 100)], sampleUptime: 100,
                                      receivedAtUptime: 100, maximumSampleInterval: interval).isEmpty)
        let rates = sampler.consume(exits: [exit(received: 900)], sampleUptime: 104,
                                    receivedAtUptime: 104.5, maximumSampleInterval: interval)
        XCTAssertEqual(try XCTUnwrap(rates[0]).receivedBytesPerSecond, 200)

        var standard = PortTrafficSampler()
        _ = standard.consume(exits: [exit(received: 100)], sampleUptime: 100, receivedAtUptime: 100)
        XCTAssertTrue(standard.consume(exits: [exit(received: 900)], sampleUptime: 104, receivedAtUptime: 104.5).isEmpty)
    }

    func testLowPowerStillRejectsStaleLatestEvent() {
        var sampler = PortTrafficSampler()
        _ = sampler.consume(exits: [exit(received: 100)], sampleUptime: 100, receivedAtUptime: 100,
                            maximumSampleInterval: 6)
        XCTAssertTrue(sampler.consume(exits: [exit(received: 900)], sampleUptime: 104,
                                      receivedAtUptime: 107.1, maximumSampleInterval: 6).isEmpty)
    }
}
