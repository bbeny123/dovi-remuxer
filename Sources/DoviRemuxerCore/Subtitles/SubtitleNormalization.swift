import Foundation

public enum EllipsisStyle: String, Codable, CaseIterable, Sendable {
    case off, dots, character
    public var title: String {
        switch self { case .off: localized("Keep original"); case .dots: "..."; case .character: "…" }
    }
}
public enum SubtitleItalicsStyle: String, Codable, CaseIterable, Sendable {
    case off, cue, line
    public var title: String {
        switch self { case .off: localized("Keep original"); case .cue: localized("Whole cue"); case .line: localized("Each line") }
    }
}
public struct SubtitleNormalization: Codable, Equatable, Sendable {
    public var ellipsis = EllipsisStyle.dots
    public var italics = SubtitleItalicsStyle.cue
    public init() {}
    public init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ellipsis = try values.decodeIfPresent(EllipsisStyle.self, forKey: .ellipsis) ?? ellipsis
        italics = try values.decodeIfPresent(SubtitleItalicsStyle.self, forKey: .italics) ?? italics
    }
    enum CodingKeys: String, CodingKey { case ellipsis, italics }
    public func apply(_ value: String) -> String {
        let text: String
        switch ellipsis {
        case .off: text = value
        case .dots: text = value.replacingOccurrences(of: "…", with: "...")
        case .character: text = value.replacingOccurrences(of: "...", with: "…")
        }
        return Self.normalizeItalics(text, style: italics)
    }
    package static let italicTags = try? NSRegularExpression(pattern: "</?i>", options: .caseInsensitive)

    public static func isFullyItalic(_ text: String) -> Bool {
        guard let content = italicContent(text) else { return false }
        return isFullyItalic(content.characters)
    }

    public static func settingItalics(_ enabled: Bool, in text: String) -> String {
        guard let italicTags else { return text }
        let stripped = italicTags.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        guard enabled else { return stripped }
        let prefix = placementPrefix(stripped as NSString)
        let content = stripped.dropFirst(prefix.count)
        guard content.contains(where: { !$0.isWhitespace }) else { return text }
        return prefix + "<i>" + content + "</i>"
    }

    public static func normalizeItalics(_ text: String, style: SubtitleItalicsStyle) -> String {
        guard style != .off, let (prefix, characters) = italicContent(text) else { return text }
        if style == .cue {
            guard isFullyItalic(characters) else { return text }
            return prefix + "<i>" + String(characters.map(\.0)) + "</i>"
        }
        var result = prefix, opened = false
        for (character, italic) in characters {
            let needsItalics = italic && character != "\n"
            if opened != needsItalics { result += needsItalics ? "<i>" : "</i>"; opened = needsItalics }
            result.append(character)
        }
        if opened { result += "</i>" }
        return result
    }

    private static func placementPrefix(_ source: NSString) -> String {
        // Keep placement tags outside the italic wrapper.
        let range = source.range(of: #"^(?:\{[^}]*\})+"#, options: .regularExpression)
        return range.location == 0 ? source.substring(with: range) : ""
    }

    private static func isFullyItalic(_ characters: [(Character, Bool)]) -> Bool {
        var hasText = false
        for (character, italic) in characters where !character.isWhitespace {
            guard italic else { return false }
            hasText = true
        }
        return hasText
    }

    private static func italicContent(_ text: String) -> (prefix: String, characters: [(Character, Bool)])? {
        guard let italicTags else { return nil }
        let source = text as NSString
        let matches = italicTags.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return nil }
        let prefix = placementPrefix(source)
        var characters: [(Character, Bool)] = [], depth = 0, offset = (prefix as NSString).length
        for match in matches {
            guard match.range.location >= offset else { return nil }
            characters += source.substring(with: NSRange(location: offset, length: match.range.location - offset)).map { ($0, depth > 0) }
            if source.substring(with: match.range).hasPrefix("</") { depth -= 1 } else { depth += 1 }
            guard depth >= 0 else { return nil }
            offset = NSMaxRange(match.range)
        }
        guard depth == 0 else { return nil }
        characters += source.substring(from: offset).map { ($0, false) }
        return (prefix, characters)
    }
}

public struct SubtitleCompareOptions: Codable, Equatable, Sendable {
    public var ignoreItalics = false
    public var ignorePosition = false
    public var ignoreDashes = true
    public var ignoreEllipsis = true
    public init() {}
    public init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ignoreItalics = try values.decodeIfPresent(Bool.self, forKey: .ignoreItalics) ?? ignoreItalics
        ignorePosition = try values.decodeIfPresent(Bool.self, forKey: .ignorePosition) ?? ignorePosition
        ignoreDashes = try values.decodeIfPresent(Bool.self, forKey: .ignoreDashes) ?? ignoreDashes
        ignoreEllipsis = try values.decodeIfPresent(Bool.self, forKey: .ignoreEllipsis) ?? ignoreEllipsis
    }
    enum CodingKeys: String, CodingKey {
        case ignoreItalics = "ignore_italics", ignorePosition = "ignore_position"
        case ignoreDashes = "ignore_dashes", ignoreEllipsis = "ignore_ellipsis"
    }
    var punctuationReplacements: [(source: String, target: String)] {
        var result: [(String, String)] = []
        if ignoreDashes { result.append(("–", "-")) }
        if ignoreEllipsis { result.append(("…", "...")) }
        return result
    }
    public func text(_ text: String) -> String {
        var result = SubtitleNormalization.normalizeItalics(text, style: .cue)
        if ignoreItalics { result = result.replacingOccurrences(of: "</?i>", with: "", options: [.regularExpression, .caseInsensitive]) }
        if ignorePosition { result = result.replacingOccurrences(of: #"\{[\\/]an[1-9]\}"#, with: "", options: .regularExpression) }
        for replacement in punctuationReplacements {
            result = result.replacingOccurrences(of: replacement.source, with: replacement.target)
        }
        return result
    }
}

public struct SubtitleFingerprint: Sendable {
    public let text: String
    private let shingles: Set<String>
    public init(cues: [SRTCue]) {
        let plain = cues.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: #"<[^>]*>|\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "…", with: "...").lowercased()
        let words = plain.split(whereSeparator: \.isWhitespace).map(String.init)
        text = words.joined(separator: " ")
        let size = min(3, words.count)
        shingles = size == 0 ? [] : Set((0...(words.count - size)).map { words[$0..<($0 + size)].joined(separator: " ") })
    }
    public func similarity(to other: SubtitleFingerprint) -> Double {
        if text == other.text { return 1 }
        let count = shingles.count + other.shingles.count
        return count == 0 ? 0 : Double(2 * shingles.intersection(other.shingles).count) / Double(count)
    }
}
