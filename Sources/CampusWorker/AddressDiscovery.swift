import CampusNetwork
import Darwin
import Foundation

/// One-shot discovery only captures/sends ARP on the selected physical
/// interface. It never creates an interface, assigns an address, or adds a route.
enum AddressDiscovery {
    static func run(settings: NetworkSettings, shouldStop: () -> Bool,
                    progress: (String) throws -> Void) throws -> AddressDiscoveryResult {
        let localAddresses = try InterfaceReader.ipv4Addresses()
        let candidates = try NetworkValidation.addressDiscoveryCandidates(settings: settings, excluding: localAddresses)
        let targets = settings.exits.filter { $0.isEnabled && $0.address.isEmpty }
        guard candidates.count <= CampusConstants.maxAutomaticHostCount else {
            throw NetworkError("自动探测的候选地址超过上限，未开始扫描。")
        }
        let interface = settings.physicalInterface
        let interfaceIndex = if_nametoindex(interface)
        let initial = try readPhysicalInterface(interface)
        guard interfaceIndex != 0 else { throw NetworkError("所选物理网卡不存在。") }

        func checkInterface() throws {
            guard if_nametoindex(interface) == interfaceIndex,
                  try readPhysicalInterface(interface).mac == initial.mac else {
                throw NetworkError("探测期间物理网卡被移除、替换或硬件地址发生变化，请重新探测。")
            }
        }

        func probe(_ addresses: [String], fast: Bool, message: String) throws -> ARPProbeResult {
            if shouldStop() { throw ARPProbeError.cancelled }
            try checkInterface()
            try progress(message)
            var callbackError: Error?
            var lastProgress = ProcessInfo.processInfo.systemUptime
            func cancellationRequested() -> Bool {
                if shouldStop() { return true }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastProgress >= 1 else { return false }
                do {
                    try checkInterface()
                    try progress(message)
                    lastProgress = now
                    return false
                } catch {
                    callbackError = error
                    return true
                }
            }
            do {
                let result: ARPProbeResult
                if fast {
                    result = try ARPProbe.runFast(interface: interface, targets: addresses, shouldStop: cancellationRequested)
                } else {
                    result = try ARPProbe.run(interface: interface, targets: addresses, shouldStop: cancellationRequested)
                }
                try progress("ARP 探测\(result.statistics.summary)。")
                return result
            } catch ARPProbeError.cancelled {
                if let callbackError { throw callbackError }
                throw ARPProbeError.cancelled
            }
        }

        let firstPass = try probe(candidates, fast: true,
                                  message: "正在探测 \(candidates.count) 个同子网候选地址……")
        let conflicts = Set(firstPass.conflicts.map(\.address))
        let selected = Array(candidates.filter { !conflicts.contains($0) }.prefix(targets.count))
        guard selected.count == targets.count else {
            throw NetworkError("只找到 \(selected.count) 个未发现冲突的地址，需要 \(targets.count) 个；原配置未修改。")
        }
        let finalPass = try probe(selected, fast: false,
                                  message: "正在复核 \(selected.count) 个地址，完成后填入设置……")
        guard finalPass.conflicts.isEmpty else {
            throw NetworkError("最终复核发现地址冲突，未返回任何地址，请重新探测。")
        }
        if shouldStop() { throw ARPProbeError.cancelled }
        try checkInterface()
        let currentLocalAddresses = try InterfaceReader.ipv4Addresses()
        guard Set(selected).isDisjoint(with: currentLocalAddresses) else {
            throw NetworkError("探测期间候选地址已被本机使用，未返回任何地址，请重新探测。")
        }
        return AddressDiscoveryResult(assignments: zip(targets, selected).map {
            DiscoveredAddress(index: $0.0.index, address: $0.1)
        })
    }

    private static func readPhysicalInterface(_ name: String) throws -> InterfaceObservation {
        guard let observation = InterfaceReader.read(name: name), observation.isUp,
              observation.flags & UInt32(IFF_RUNNING) != 0, observation.mac != nil else {
            throw NetworkError("所选有线网卡未连接或没有以太网硬件地址，请连接后重新探测。")
        }
        return observation
    }
}
