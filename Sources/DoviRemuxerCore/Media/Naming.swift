import Foundation

public struct MediaName: Sendable {
    public let title: String
    public let episode: String?
    public init(_ input: URL) {
        let stem = input.deletingPathExtension().lastPathComponent
        let episodePattern = #"(?i)\bS([0-9]{1,3})E([0-9]{1,3})\b"#
        let dotted = stem.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        if let regex = try? NSRegularExpression(pattern: episodePattern),
           let match = regex.firstMatch(in: dotted, range: NSRange(dotted.startIndex..., in: dotted)),
           let range = Range(match.range, in: dotted),
           let season = Range(match.range(at: 1), in: dotted), let number = Range(match.range(at: 2), in: dotted) {
            let token = String(format: "S%02dE%02d", Int(dotted[season])!, Int(dotted[number])!)
            episode = token
            title = Self.spaces(Self.withoutYear(String(dotted[..<range.lowerBound])) + " " + token)
        } else {
            episode = nil
            title = Self.spaces(Self.withoutYear(dotted))
        }
    }
    private static func withoutYear(_ text: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"(?:^|\s)((?:19|20)[0-9]{2})(?=\s|$)"#)
        guard let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range, in: text), range.lowerBound != text.startIndex else { return text }
        return String(text[..<range.lowerBound])
    }
    private static func spaces(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    public static func safeComponent(_ text: String) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != ".", value != "..", !value.contains("/"), !value.contains(":"), !value.contains("\0") else {
            throw DoviRemuxerError(localized("Invalid file or folder name: \(text)"))
        }
        return value
    }
    /// Keep the complete input name, including its extension, to distinguish editions and containers.
    public static func derivedName(_ input: URL, suffix: String) throws -> String {
        try safeComponent(input.lastPathComponent + "." + suffix)
    }
    public static func matchesSubtitle(_ subtitle: URL, title: String) -> Bool {
        func normalized(_ value: String) -> String {
            spaces(value.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")).lowercased()
        }
        let name = normalized(subtitle.deletingPathExtension().lastPathComponent)
        let base = normalized(title)
        return subtitle.pathExtension.lowercased() == "srt" && (name == base || name.hasPrefix(base + " ") || name.hasPrefix(base + "-"))
    }
}

public enum Subtitles {
    private static let remuxCopies = "remux-subtitle-copies"

    static func recordRemuxCopy(_ stamp: FileStamp, for input: URL) {
        guard let key = remuxCopyKey(stamp),
              let directory = try? AppDataStorage.directory(source: input, kind: remuxCopies, recovery: true) else { return }
        try? Data().write(to: directory.appendingPathComponent(key), options: .atomic)
    }

    private static func remuxCopyKey(_ stamp: FileStamp) -> String? {
        // The staging file keeps this identity when published beside the movie.
        stamp.identity.map { FileStamp.hash("\($0)|\(stamp.size)|\(stamp.modified.timeIntervalSince1970)") }
    }

    public static func track(at url: URL) -> Track {
        var track = Track(source: url.standardizedFileURL.resolvingSymlinksInPath(), index: 0, kind: .subtitles, codec: "subrip")
        track.mkvID = 0
        track.isExternal = true; track.selected = true
        let tokens = url.deletingPathExtension().lastPathComponent.lowercased()
            .components(separatedBy: CharacterSet(charactersIn: ". _-"))
        let flags = Set(["forced", "sdh", "cc", "commentary", "description", "vi", "hi"])
        for token in tokens.dropFirst().reversed() {
            if token == "forced" { track.forced = true; continue }
            if flags.contains(token) || Int(token) != nil { continue }
            let code = Language.canonical(token)
            if track.language == "und", (2...3).contains(token.count), let label = Locale(identifier: "en").localizedString(forLanguageCode: code), label != code {
                track.language = code; track.title = label; continue
            }
            break
        }
        return track
    }
    public static func discover(beside input: URL) throws -> [Track] {
        discover(beside: input, among: try FileManager.default.contentsOfDirectory(at: input.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
    }
    public static func discover(beside input: URL, among files: [URL]) -> [Track] {
        let names = [input.lastPathComponent, input.deletingPathExtension().lastPathComponent, MediaName(input).title]
        let copies = try? AppDataStorage.directory(source: input, kind: remuxCopies, recovery: true, create: false)
        var seen = Set<String>()
        return files
            .filter { file in
                file.pathExtension.lowercased() == "srt"
                    && names.contains { MediaName.matchesSubtitle(file, title: $0) }
                    && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            .filter { file in
                guard let copies, let stamp = try? FileStamp(file), let key = remuxCopyKey(stamp) else { return true }
                return !FileManager.default.fileExists(atPath: copies.appendingPathComponent(key).path)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { track(at: $0) }
            .filter { seen.insert($0.id).inserted }
    }
}
