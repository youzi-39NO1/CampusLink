import CampusNetwork
import Foundation
import XCTest

final class AddressDiscoveryTests: XCTestCase {
    func testDiscoveryPlansOnlyEmptyEnabledExitsAndReservesDisabledAddresses() throws {
        let settings = NetworkSettings(physicalInterface: "en16", netmask: "255.255.255.248", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0),
                                               ExitConfiguration(index: 1, isEnabled: false, address: "192.168.1.2"),
                                               ExitConfiguration(index: 2, address: "192.168.1.3")])
        let before = settings
        let candidates = try NetworkValidation.addressDiscoveryCandidates(settings: settings, excluding: ["192.168.1.4"])
        XCTAssertEqual(candidates, ["192.168.1.5", "192.168.1.6"])
        XCTAssertEqual(settings, before)
        XCTAssertEqual(settings.exits[0].addressMode, .manual)
        XCTAssertTrue(settings.exits[0].address.isEmpty)
    }

    func testDiscoveryRejectsMissingTargetsLargeSubnetsAndInsufficientCapacity() throws {
        var settings = NetworkSettings(physicalInterface: "en16", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0, address: "192.168.1.2")])
        XCTAssertThrowsError(try NetworkValidation.addressDiscoveryCandidates(settings: settings))
        settings.exits[0].address = ""
        settings.netmask = "255.255.248.0"
        XCTAssertThrowsError(try NetworkValidation.addressDiscoveryCandidates(settings: settings))
        settings.netmask = "255.255.255.252"
        settings.exits.append(ExitConfiguration(index: 1, isEnabled: false, address: "192.168.1.2"))
        XCTAssertThrowsError(try NetworkValidation.addressDiscoveryCandidates(settings: settings))
    }

    func testBothDiscoveryPathsReserveAddressesStoredByModeDownshift() throws {
        var settings = NetworkSettings(physicalInterface: "en16", netmask: "255.255.255.248", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0)],
                                       reservedExits: [ExitConfiguration(index: 1, address: "192.168.1.2"),
                                                       ExitConfiguration(index: 2, isEnabled: false, address: "192.168.1.3")])
        let before = settings
        XCTAssertEqual(try NetworkValidation.addressDiscoveryCandidates(settings: settings, excluding: ["192.168.1.4"]),
                       ["192.168.1.5", "192.168.1.6"])
        XCTAssertEqual(settings, before)
        settings.exits[0].addressMode = .automatic
        XCTAssertEqual(try NetworkValidation.automaticCandidates(settings: settings, excluding: ["192.168.1.4"]),
                       ["192.168.1.5", "192.168.1.6"])
    }

    func testReservedAddressesCanExhaustDiscoveryCapacity() {
        var settings = NetworkSettings(physicalInterface: "en16", netmask: "255.255.255.252", gateway: "192.168.1.1",
                                       exits: [ExitConfiguration(index: 0)],
                                       reservedExits: [ExitConfiguration(index: 1, address: "192.168.1.2")])
        XCTAssertThrowsError(try NetworkValidation.addressDiscoveryCandidates(settings: settings))
        settings.exits[0].addressMode = .automatic
        XCTAssertThrowsError(try NetworkValidation.automaticCandidates(settings: settings, excluding: []))
    }

    func testRequestOperationDefaultsForOldJSONAndRoundTripsDiscovery() throws {
        let request = WorkerRequest(ownerPID: 42, settings: NetworkSettings(physicalInterface: "en16"), operation: .discoverAddresses)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(WorkerRequest.self, from: data).operation, .discoverAddresses)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "operation")
        let oldData = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(WorkerRequest.self, from: oldData).operation, .createExits)
        object["operation"] = "unknown"
        XCTAssertThrowsError(try JSONDecoder().decode(WorkerRequest.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    func testEventsSupportOldSamplesAndCompleteDiscoveryResults() throws {
        let legacy = WorkerEvent(phase: .running, message: "legacy", pid: 42, sampleUptime: nil)
        let oldEvent = try JSONDecoder().decode(WorkerEvent.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(oldEvent.sampleUptime)
        XCTAssertNil(oldEvent.discovery)
        let result = AddressDiscoveryResult(assignments: [DiscoveredAddress(index: 0, address: "192.168.1.20")])
        let event = WorkerEvent(phase: .stopped, message: "complete", pid: 42, discovery: result, sampleUptime: 123.5)
        let decoded = try JSONDecoder().decode(WorkerEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded.discovery, result)
        XCTAssertEqual(decoded.sampleUptime, 123.5)
    }
}
