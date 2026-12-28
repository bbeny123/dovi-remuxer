import Foundation

public struct SRTCue: Identifiable, Equatable, Sendable {
    public let id: Int
    public var start: Int64
    public var end: Int64
    public var text: String

    public init(id: Int, start: Int64, end: Int64, text: String) {
        self.id = id; self.start = start; self.end = end; self.text = text
    }
    package static let topPlacementTag = try? NSRegularExpression(pattern: #"\{[\\/]an8\}"#)
    public var hasTopPlacement: Bool {
        Self.topPlacementTag?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    public var hasItalics: Bool { text.range(of: "<i>", options: .caseInsensitive) != nil }
    public var timeLabel: String { SRTDocument.timestamp(start) + " → " + SRTDocument.timestamp(end) }
}

public struct SRTDocument: Equatable, Sendable {
    public var cues: [SRTCue]
    public init(cues: [SRTCue]) { self.cues = cues }

    public static func frameRate(_ text: String) throws -> Double {
        switch text.trimmingCharacters(in: .whitespaces) {
        case "29.97": 30_000.0 / 1_001.0
        case "59.94": 60_000.0 / 1_001.0
        default: try MediaTime.fps(text)
        }
    }

    public init(_ text: String) throws {
        let text = text.replacingOccurrences(of: "\r\r\n", with: "\n").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
        let lines = text.components(separatedBy: "\n")
        let timing = try NSRegularExpression(pattern: #"^\s*([0-9]{1,4}):([0-9]{2}):([0-9]{2})[,.]([0-9]{3})\s*-->\s*([0-9]{1,4}):([0-9]{2}):([0-9]{2})[,.]([0-9]{3})(?:\s+.*)?$"#)
        func isBlank(_ index: Int) -> Bool { lines[index].trimmingCharacters(in: .whitespaces).isEmpty }
        // A cue continues past a blank line unless a timestamp, with or without its number, comes next.
        func endsCue(at blank: Int) -> Bool {
            guard let next = (blank..<lines.count).first(where: { !isBlank($0) }) else { return true }
            return lines[next].contains("-->")
                || Int(lines[next].trimmingCharacters(in: .whitespaces)) != nil && next + 1 < lines.count && lines[next + 1].contains("-->")
        }
        func isTiming(_ index: Int) -> Bool {
            lines.indices.contains(index) && timing.firstMatch(in: lines[index], range: NSRange(lines[index].startIndex..., in: lines[index])) != nil
        }
        // Some files omit the blank line between cues.
        func startsCue(at index: Int) -> Bool {
            isTiming(index) || Int(lines[index].trimmingCharacters(in: .whitespaces)) != nil && isTiming(index + 1)
        }
        var index = 0, result: [SRTCue] = []
        while index < lines.count {
            if isBlank(index) { index += 1; continue }
            if Int(lines[index].trimmingCharacters(in: .whitespaces)) != nil { index += 1 }
            guard index < lines.count,
                  let match = timing.firstMatch(in: lines[index], range: NSRange(lines[index].startIndex..., in: lines[index])) else {
                throw DoviRemuxerError(localized("Not SRT: expected a timestamp at line \(index + 1)."))
            }
            let value = lines[index] as NSString
            func milliseconds(_ offset: Int) throws -> Int64 {
                let parts = (offset..<(offset + 4)).map { Int64(value.substring(with: match.range(at: $0)))! }
                guard parts[1] < 60, parts[2] < 60 else { throw DoviRemuxerError(localized("Invalid SRT timestamp at line \(index + 1).")) }
                return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * 1000 + parts[3]
            }
            let start = try milliseconds(1), end = try milliseconds(5)
            guard end >= start else { throw DoviRemuxerError(localized("SRT end precedes start at line \(index + 1).")) }
            index += 1
            var content: [String] = []
            while index < lines.count, isBlank(index) ? !endsCue(at: index) : !startsCue(at: index) {
                if !isBlank(index) { content.append(lines[index]) }
                index += 1
            }
            let contentText = content.joined(separator: "\n")
            if !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(SRTCue(id: result.count, start: start, end: end, text: contentText))
            }
        }
        guard !result.isEmpty else { throw DoviRemuxerError(localized("Not SRT: no non-empty subtitle cues.")) }
        cues = result
    }

    public func prepared(inputFPS: Double, targetFPS: Double, shift: Int64, normalization: SubtitleNormalization, keepingEmptyCues: Bool = false) throws -> SRTDocument {
        guard inputFPS.isFinite, targetFPS.isFinite, inputFPS > 0, targetFPS > 0 else { throw DoviRemuxerError(localized("Invalid subtitle FPS.")) }
        let ratio = inputFPS / targetFPS
        func time(_ value: Int64) throws -> Int64 {
            let adjusted = Double(value) * ratio + Double(shift)
            guard adjusted.isFinite, adjusted > -Double(Int64.max), adjusted < Double(Int64.max) else { throw DoviRemuxerError(localized("Subtitle time is out of range.")) }
            return Int64(adjusted.rounded())
        }
        var result: [SRTCue] = []
        for cue in cues {
            let start = try time(cue.start), end = try time(cue.end)
            // Joining italics can leave a line that held only tags blank. Players end a cue there.
            let text = keepingEmptyCues ? normalization.apply(cue.text)
                : Self.withoutBlankLines(normalization.apply(Self.withoutBlankLines(cue.text)))
            if end > 0, keepingEmptyCues || !text.isEmpty {
                result.append(SRTCue(id: cue.id, start: max(0, start), end: end, text: text))
            }
        }
        return SRTDocument(cues: result)
    }

    private static func withoutBlankLines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    public var srt: String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(Self.timestamp(cue.start)) --> \(Self.timestamp(cue.end))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }
    public static func timestamp(_ milliseconds: Int64) -> String {
        let ms = max(0, milliseconds)
        return String(format: "%02lld:%02lld:%02lld,%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
