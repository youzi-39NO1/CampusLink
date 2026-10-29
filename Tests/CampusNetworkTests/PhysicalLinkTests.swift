import CampusNetwork
import XCTest

final class PhysicalLinkTests: XCTestCase {
    func testNegotiatedMediaDistinguishesHundredMegabitAndGigabit() throws {
        for (media, expected) in [("100baseTX", UInt64(100_000_000)), ("1000baseT", UInt64(1_000_000_000)),
                                  ("2.5Gbase-T", UInt64(2_500_000_000)), ("10Gbase-T", UInt64(10_000_000_000))] {
            let status = try XCTUnwrap(PhysicalLinkReader.parse(name: "en16", output:
                "en16: flags=1\n\tmedia: autoselect (\(media) <full-duplex>)\n\tstatus: active\n"))
            XCTAssertTrue(status.isActive)
            XCTAssertEqual(status.speedBitsPerSecond, expected)
        }
    }

    func testInactiveOrUnnegotiatedMediaDoesNotInventSpeed() throws {
        let inactive = try XCTUnwrap(PhysicalLinkReader.parse(name: "en16", output:
            "media: autoselect (1000baseT <full-duplex>)\nstatus: inactive"))
        XCTAssertFalse(inactive.isActive)
        XCTAssertNil(inactive.speedBitsPerSecond)
        let unknown = try XCTUnwrap(PhysicalLinkReader.parse(name: "en16", output:
            "media: autoselect\nstatus: active"))
        XCTAssertNil(unknown.speedBitsPerSecond)
        XCTAssertNil(PhysicalLinkReader.parse(name: "en16", output: "USB 10/100/1000 LAN"))
    }
}
