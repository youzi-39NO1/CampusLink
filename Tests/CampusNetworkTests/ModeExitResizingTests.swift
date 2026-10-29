import CampusNetwork
import Foundation
import XCTest

final class ModeExitResizingTests: XCTestCase {
    func testStandardToLowPowerAndBackRestoresEverySavedExit() throws {
        let original = configuredExits(count: 32)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: original)

        settings.setAggregationMode(.lowPower)
        XCTAssertEqual(settings.aggregationMode, .lowPower)
        XCTAssertEqual(settings.exits, Array(original.prefix(10)))
        XCTAssertEqual(settings.reservedExits, Array(original.dropFirst(10)))
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))

        settings.setAggregationMode(.standard)
        XCTAssertEqual(settings.exits, original)
        XCTAssertTrue(settings.reservedExits.isEmpty)
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
    }

    func testRepeatedDownshiftsKeepReservedExitsInTheirOriginalOrder() throws {
        let original = configuredExits(count: 128)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: original,
                                       aggregationMode: .aggressive)

        settings.setAggregationMode(.standard)
        XCTAssertEqual(settings.exits, Array(original.prefix(32)))
        XCTAssertEqual(settings.reservedExits, Array(original.dropFirst(32)))
        settings.setAggregationMode(.lowPower)
        XCTAssertEqual(settings.exits, Array(original.prefix(10)))
        XCTAssertEqual(settings.reservedExits, Array(original.dropFirst(10)))
        settings.setAggregationMode(.aggressive)
        XCTAssertEqual(settings.exits, original)
        XCTAssertTrue(settings.reservedExits.isEmpty)
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
    }

    func testReservedConfigurationsSurviveSavingAndRestartingWithoutResizing() throws {
        let original = configuredExits(count: 32)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: original)
        settings.setAggregationMode(.lowPower)

        var reloaded = try JSONDecoder().decode(NetworkSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(reloaded, settings)
        XCTAssertEqual(reloaded.exits.count, 10)
        reloaded.setAggregationMode(.standard)
        XCTAssertEqual(reloaded.exits, original)

        let legacy = Data(#"{"physicalInterface":"en16","exits":[{"index":0,"address":"10.10.2.2"}]}"#.utf8)
        let migrated = try JSONDecoder().decode(NetworkSettings.self, from: legacy)
        XCTAssertEqual(migrated.aggregationMode, .standard)
        XCTAssertEqual(migrated.exits.count, 1, "Reading an old configuration must not expand it.")
        XCTAssertTrue(migrated.reservedExits.isEmpty)
    }

    func testDefaultsAndSelectingCurrentModeDoNotExpandExistingConfiguration() throws {
        var settings = NetworkSettings(physicalInterface: "en16")
        XCTAssertEqual(settings.aggregationMode, .standard)
        XCTAssertEqual(settings.exits.count, 10)
        XCTAssertTrue(settings.reservedExits.isEmpty)
        let original = settings

        settings.setAggregationMode(.standard)
        XCTAssertEqual(settings, original)
        XCTAssertEqual(try JSONDecoder().decode(NetworkSettings.self, from: JSONEncoder().encode(settings)), original)

        settings.setAggregationMode(.aggressive)
        XCTAssertEqual(settings.exits.count, 128)
        XCTAssertTrue(settings.exits.allSatisfy { $0.isEnabled && $0.addressMode == .manual && $0.address.isEmpty })
        XCTAssertEqual(settings.exits.map(\.index), Array(0..<128))
        let expanded = settings
        settings.setAggregationMode(.aggressive)
        XCTAssertEqual(settings, expanded)
    }

    func testManualAddRestoresReservedConfigurationBeforeCreatingAnEmptyExit() {
        let original = configuredExits(count: 32)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: original)
        settings.setAggregationMode(.lowPower)
        settings.exits.removeLast()

        settings.addExit()
        XCTAssertEqual(settings.exits.count, 10)
        XCTAssertEqual(settings.exits.last?.address, original[10].address)
        XCTAssertEqual(settings.exits.last?.isEnabled, original[10].isEnabled)
        XCTAssertEqual(settings.exits.last?.addressMode, original[10].addressMode)
        XCTAssertEqual(settings.exits.last?.index, 9)
        XCTAssertEqual(settings.reservedExits.map(\.address), original.dropFirst(11).map(\.address))

        let atLimit = settings
        settings.addExit()
        XCTAssertEqual(settings, atLimit, "Adding at the current mode limit must preserve both lists.")

        var fresh = NetworkSettings(physicalInterface: "en16", exits: [ExitConfiguration(index: 0, isEnabled: false)])
        fresh.addExit()
        XCTAssertEqual(fresh.exits.last, ExitConfiguration(index: 1))
    }

    func testExplicitlyDeletedExitIsNotRecoveredByFutureModeChanges() throws {
        let original = configuredExits(count: 32)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: original)
        settings.setAggregationMode(.lowPower)
        let deletedAddress = try XCTUnwrap(settings.exits.last?.address)
        settings.exits.removeLast() // The UI's explicit delete only removes active entries.

        settings.setAggregationMode(.standard)
        XCTAssertEqual(settings.exits.count, 32)
        XCTAssertFalse(settings.exits.contains { $0.address == deletedAddress })
        XCTAssertEqual(settings.exits.map(\.address),
                       Array(original.prefix(9)).map(\.address) + Array(original.dropFirst(10)).map(\.address) + [""])
        XCTAssertEqual(settings.exits.last, ExitConfiguration(index: 31))
        XCTAssertEqual(settings.exits.map(\.index), Array(0..<32))
        settings.setAggregationMode(.lowPower)
        settings.setAggregationMode(.standard)
        XCTAssertFalse(settings.exits.contains { $0.address == deletedAddress })
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
    }

    func testRestoringReservedAddressConflictingWithAnActiveEditFailsValidation() throws {
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1",
                                       exits: configuredExits(count: 32))
        settings.setAggregationMode(.lowPower)
        settings.exits[0].address = try XCTUnwrap(settings.reservedExits.first?.address)
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings), "Inactive saved addresses are not active routes.")

        settings.setAggregationMode(.standard)
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings), "A restored duplicate must not reach the worker.")
    }

    func testActiveAndReservedConfigurationTogetherCannotExceedAbsoluteLimit() throws {
        let original = configuredExits(count: 128)
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "10.10.2.1", exits: Array(original.prefix(10)),
                                       aggregationMode: .lowPower, reservedExits: Array(original.dropFirst(10)))
        XCTAssertNoThrow(try NetworkValidation.validate(settings: settings))
        settings.reservedExits.append(ExitConfiguration(index: 128))
        XCTAssertThrowsError(try NetworkValidation.validate(settings: settings))
    }

    private func configuredExits(count: Int) -> [ExitConfiguration] {
        (0..<count).map { index in
            ExitConfiguration(index: index, isEnabled: index % 5 != 2, address: "10.10.2.\(index + 2)")
        }
    }
}
