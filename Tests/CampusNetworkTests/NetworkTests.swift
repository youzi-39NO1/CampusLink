import CampusNetwork
import Foundation
import XCTest

final class NetworkTests: XCTestCase {
    func testEmptyExitsDoNotGenerateRoutes() throws {
        let settings = NetworkSettings(physicalInterface: "en0")
        XCTAssertEqual(settings.exits.count, CampusConstants.defaultExitCount)
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
        XCTAssertNil(try NetworkValidation.subnet(settings: settings))
    }

    func testVariableExitCountAndAutomaticAddressMode() throws {
        let one = NetworkSettings(physicalInterface: "en0", gateway: "192.168.1.1",
                                  exits: [ExitConfiguration(index: 0, addressMode: .automatic)])
        XCTAssertNoThrow(try NetworkValidation.validate(settings: one))
        XCTAssertEqual(try NetworkValidation.subnet(settings: one), "192.168.1.0/24")
        var maximum = NetworkSettings(physicalInterface: "en0", exits: (0..<CampusConstants.maxExitCount).map { ExitConfiguration(index: $0) },
                                      aggregationMode: .aggressive)
        XCTAssertNoThrow(try NetworkValidation.validate(settings: maximum))
        maximum.exits[0].addressMode = .automatic
        maximum.exits[0].address = "192.168.1.20"
        XCTAssertThrowsError(try NetworkValidation.validate(settings: maximum))
    }

    func testAggregationModesEnforceIndependentExitLimits() throws {
        let limits: [(AggregationMode, Int)] = [(.lowPower, 10), (.standard, 32), (.aggressive, 128)]
        for (mode, limit) in limits {
            var settings = NetworkSettings(physicalInterface: "en0", exits: (0..<limit).map { ExitConfiguration(index: $0) },
                                           aggregationMode: mode)
            XCTAssertNoThrow(try NetworkValidation.validate(settings: settings), mode.rawValue)
            settings.exits.append(ExitConfiguration(index: limit))
            XCTAssertThrowsError(try NetworkValidation.validate(settings: settings), mode.rawValue)
        }
    }

    func testChangingToSmallerModeRequiresRemovingExcessExits() throws {
        var settings = NetworkSettings(physicalInterface: "en0", exits: (0..<128).map { ExitConfiguration(index: $0) },
                                       aggregationMode: .aggressive)
        let originalExits = settings.exits
        settings.aggregationMode = .standard
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
        XCTAssertEqual(settings.exits, originalExits, "A mode change must not silently delete saved exits.")
        settings.exits = Array(settings.exits.prefix(32))
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
        settings.aggregationMode = .lowPower
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
        settings.exits = Array(settings.exits.prefix(10))
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
    }

    func testAggregationModeMigrationAndRoundTripPreserveConfiguration() throws {
        let oldData = Data(#"{"physicalInterface":"en16","netmask":"255.255.255.0","gateway":"10.10.2.1","exits":[{"index":0,"address":"10.10.2.2"}]}"#.utf8)
        let migrated = try JSONDecoder().decode(NetworkSettings.self, from: oldData)
        XCTAssertEqual(migrated.aggregationMode, .standard)
        XCTAssertEqual(migrated.exits.first?.address, "10.10.2.2")
        for mode in [AggregationMode.lowPower, .standard, .aggressive] {
            var settings = migrated
            settings.aggregationMode = mode
            XCTAssertEqual(try JSONDecoder().decode(NetworkSettings.self, from: JSONEncoder().encode(settings)), settings)
        }
    }

    func testRejectsDuplicateAddressesAndInterfaceNames() throws {
        var settings = NetworkSettings(physicalInterface: "en0", gateway: "192.168.1.1")
        settings.exits[0].address = "192.168.1.100"
        settings.exits[1].address = "192.168.1.100"
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
        settings.exits[1].address = "192.168.1.101"
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
        settings.exits[9].index = 0
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
    }

    func testAutomaticCandidatesExcludeAllLocalAndManualAddresses() throws {
        let settings = NetworkSettings(physicalInterface: "en0", netmask: "255.255.255.248", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0, addressMode: .automatic),
                                               ExitConfiguration(index: 1, address: "192.168.1.3")])
        XCTAssertEqual(try NetworkValidation.automaticCandidates(settings: settings, excluding: ["192.168.1.2", "192.168.1.4"]),
                       ["192.168.1.5", "192.168.1.6"])
        XCTAssertThrowsError(try NetworkValidation.automaticCandidates(settings: settings, excluding: Set((2...6).map { "192.168.1.\($0)" })))
    }

    func testAutomaticScanBoundsAndCapacity() throws {
        var settings = NetworkSettings(physicalInterface: "en0", netmask: "255.255.255.252", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0, addressMode: .automatic)])
        XCTAssertEqual(try NetworkValidation.automaticCandidates(settings: settings, excluding: []), ["192.168.1.2"])
        settings.exits.append(ExitConfiguration(index: 1, addressMode: .automatic))
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
        settings.exits.removeLast()
        settings.netmask = "255.255.252.0"
        XCTAssertEqual(try NetworkValidation.automaticCandidates(settings: settings, excluding: []).count, 1_021)
        settings.netmask = "255.255.248.0"
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
        settings.exits[0].addressMode = .manual
        settings.exits[0].address = "192.168.1.20"
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
    }

    func testFlowConfigurationRequiresDedicatedInterface() throws {
        XCTAssertNoThrow(try FlowExit.validate([FlowExit(interfaceName: "feth100", address: "192.168.1.100")]))
        XCTAssertThrowsError(try FlowExit.validate([FlowExit(interfaceName: "en0", address: "192.168.1.100")]))
        XCTAssertThrowsError(try FlowExit.validate([FlowExit(interfaceName: "feth100", address: "169.254.1.2")]))
    }

    func testFlowConfigurationAccepts128DistinctExitsButRejectsThe129th() throws {
        let exits = (0..<128).map { FlowExit(interfaceName: ExitConfiguration.interfaceName(for: $0), address: "192.168.1.\($0 + 2)") }
        XCTAssertNoThrow(try FlowExit.validate(exits))
        let outside = FlowExit(interfaceName: ExitConfiguration.interfaceName(for: 128), address: "192.168.1.130")
        XCTAssertThrowsError(try FlowExit.validate([outside]), "The 129th reserved interface is invalid even in a small pool.")
        XCTAssertThrowsError(try FlowExit.validate(exits + [outside]))
    }
}
