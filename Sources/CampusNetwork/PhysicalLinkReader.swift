import Foundation

public struct PhysicalLinkStatus: Equatable, Sendable {
    public let interfaceName: String
    public let isActive: Bool
    public let speedBitsPerSecond: UInt64?
    public let media: String
}

/// Reads the currently negotiated media, not the adapter's advertised model
/// or maximum capability. Call off the main thread: ifconfig is read-only.
public enum PhysicalLinkReader {
    public static func read(name: String) -> PhysicalLinkStatus? {
        guard let range = name.range(of: "^en[0-9]{1,8}$", options: .regularExpression),
              range == name.startIndex..<name.endIndex else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = [name]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.count <= 64 * 1_024,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return parse(name: name, output: text)
    }

    public static func parse(name: String, output: String) -> PhysicalLinkStatus? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let mediaLine = lines.first(where: { $0.hasPrefix("media:") }),
              let statusLine = lines.first(where: { $0.hasPrefix("status:") }) else { return nil }
        let active = statusLine == "status: active"
        let media = String(mediaLine.dropFirst("media:".count)).trimmingCharacters(in: .whitespaces)
        // With autoselect, only the parenthesized result is negotiated media.
        // Never infer a speed from an adapter label such as 10/100/1000 LAN.
        let negotiated: String
        if media.hasPrefix("autoselect") {
            negotiated = media.firstIndex(of: "(").map { String(media[media.index(after: $0)...]) } ?? ""
        } else { negotiated = media }
        let pattern = "^([0-9]+(?:\\.[0-9]+)?)([GM]?)base"
        var speed: UInt64?
        if active, let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
           let match = expression.firstMatch(in: negotiated, range: NSRange(negotiated.startIndex..., in: negotiated)),
           let numberRange = Range(match.range(at: 1), in: negotiated),
           let suffixRange = Range(match.range(at: 2), in: negotiated),
           let number = Double(negotiated[numberRange]) {
            let multiplier: Double = negotiated[suffixRange].uppercased() == "G" ? 1_000_000_000 : 1_000_000
            let bits = number * multiplier
            if bits.isFinite, bits > 0, bits < Double(UInt64.max) { speed = UInt64(bits) }
        }
        return PhysicalLinkStatus(interfaceName: name, isActive: active, speedBitsPerSecond: speed, media: media)
    }
}
