import CampusNetwork
import Foundation
import Network
import NetworkExtension

struct ProviderConfiguration {
    let exits: [FlowExit]
    let owner: ProcessStamp
    let worker: ProcessStamp

    init(protocolConfiguration: NEVPNProtocol) throws {
        guard let configuration = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration else {
            throw NetworkError("系统分流缺少运行配置。")
        }
        func decode<T: Decodable>(_ key: String, as: T.Type) throws -> T {
            guard let data = configuration[key] as? Data, !data.isEmpty, data.count <= 16_384 else {
                throw NetworkError("系统分流的 \(key) 配置必须是大小受限的 JSON 数据。")
            }
            return try JSONDecoder().decode(T.self, from: data)
        }
        exits = try decode("exits", as: [FlowExit].self)
        try FlowExit.validate(exits)
        owner = try decode("owner", as: ProcessStamp.self)
        worker = try decode("worker", as: ProcessStamp.self)
        guard owner.pid != worker.pid, owner.userID != 0, worker.userID == 0,
              owner.isAlive, worker.isAlive else {
            throw NetworkError("界面或网络工作进程的身份已失效，请重新创建出口。")
        }
    }

    var processesAreAlive: Bool { owner.isAlive && worker.isAlive }
}

enum FlowPolicy {
    /// This phase handles only direct, ordinary IPv4 TCP. In particular, do
    /// not interfere with local proxy listeners, DNS, LAN discovery, explicit
    /// interface bindings, or the extension's own outbound connections.
    static func destination(for flow: NEAppProxyFlow) -> NWHostEndpoint? {
        guard let tcp = flow as? NEAppProxyTCPFlow, !flow.isBound,
              flow.metaData.sourceAppSigningIdentifier != CampusConstants.providerBundleID,
              let endpoint = tcp.remoteEndpoint as? NWHostEndpoint,
              let port = UInt16(endpoint.port), port != 0, port != 53,
              shouldAggregate(host: endpoint.hostname) else { return nil }
        return endpoint
    }

    static func shouldAggregate(host: String) -> Bool {
        if let address = try? NetworkValidation.ipv4(host) { return shouldAggregate(address: address) }
        // URLSession/Network.framework flows can carry the DNS name here;
        // socket-based flows usually carry an address. Accept ordinary DNS
        // names so browser connections do not silently bypass aggregation.
        let name = host.lowercased().hasSuffix(".") ? String(host.lowercased().dropLast()) : host.lowercased()
        guard name.count <= 253, name.contains("."),
              name != "localhost", !name.hasSuffix(".localhost"),
              !name.hasSuffix(".local"), name != "home.arpa", !name.hasSuffix(".home.arpa"),
              !name.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard !label.isEmpty, label.count <= 63, label.first != "-", label.last != "-" else { return false }
            return label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    static func shouldAggregate(address: UInt32) -> Bool {
        let first = address >> 24
        // IPv4 multicast, unspecified, loopback, limited broadcast and
        // link-local traffic keep their normal system path. Private unicast
        // destinations remain eligible (for example campus intranet servers).
        return first > 0 && first < 224 && first != 127 && address >> 16 != 0xA9FE
    }
}

struct ProviderStatus: Encodable {
    let tcpOnly = true
    let activeFlows: Int
    let availableExits: [String]
    let missingExits: [String]
    let acceptedFlows: UInt64
    let rejectedFlows: UInt64
    let lastError: String?
}
