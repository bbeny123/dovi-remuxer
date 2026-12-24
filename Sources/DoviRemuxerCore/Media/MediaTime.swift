import Foundation

public enum MediaTime {
    public static let defaultFPS = 24_000.0 / 1_001.0
    public static func timestamp(_ seconds: Double) throws -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 10_000_000_000 else { throw DoviRemuxerError(localized("Invalid time in seconds.")) }
        let milliseconds = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", milliseconds / 3_600_000,
                      milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
    public static func seconds(_ text: String) throws -> Double {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { throw DoviRemuxerError(localized("Invalid time: \(text)")) }
        var result = 0.0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0,
                  index == 0 || value < 60 else { throw DoviRemuxerError(localized("Invalid time: \(text)")) }
            result = result * 60 + value
        }
        guard result.isFinite, result < 10_000_000_000 else { throw DoviRemuxerError(localized("Time is out of range.")) }
        return result
    }
    /// Start time of a stream, or of the whole format, in an ffprobe report.
    static func start(of entry: [String: Any]) -> Double? {
        (entry["start_time"] as? String).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
    }
    public static func fps(_ text: String) throws -> Double {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "23.976" { return defaultFPS }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let numerator = Double(parts[0]), numerator.isFinite, numerator > 0 else {
            throw DoviRemuxerError(localized("Invalid FPS: \(text)"))
        }
        let denominator = parts.count == 2 ? Double(parts[1]) : 1
        guard let denominator, denominator.isFinite, denominator > 0 else { throw DoviRemuxerError(localized("Invalid FPS: \(text)")) }
        let result = numerator / denominator
        guard result.isFinite, result > 0 else { throw DoviRemuxerError(localized("FPS is out of range.")) }
        return result
    }

    public static func fpsArgument(_ text: String) throws -> String {
        _ = try fps(text)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "23.976" ? "24000/1001" : value
    }
}
