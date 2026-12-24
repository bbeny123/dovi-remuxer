import Foundation

public struct MediaName: Sendable {
    public let title: String
    public let episode: String?
    /// Release year removed from a film title.
    let year: String?
    public init(_ input: URL) {
        let stem = input.deletingPathExtension().lastPathComponent
        let episodePattern = #"(?i)\bS([0-9]{1,3})E([0-9]{1,3})\b"#
        let dotted = stem.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        if let regex = try? NSRegularExpression(pattern: episodePattern),
           let match = regex.firstMatch(in: dotted, range: NSRange(dotted.startIndex..., in: dotted)),
           let range = Range(match.range, in: dotted),
           let season = Range(match.range(at: 1), in: dotted), let number = Range(match.range(at: 2), in: dotted) {
            let token = String(format: "S%02dE%02d", Int(dotted[season])!, Int(dotted[number])!)
            episode = token; year = nil
            title = Self.spaces(Self.withoutYear(String(dotted[..<range.lowerBound])) + " " + token)
        } else {
            episode = nil
            title = Self.spaces(Self.withoutYear(dotted))
            year = title == Self.spaces(dotted) ? nil : Self.years(dotted).last.map(String.init)
        }
    }
    private static func years(_ text: String) -> [Substring] {
        text.split(whereSeparator: \.isWhitespace).filter { $0.wholeMatch(of: #/(?:19|20)[0-9]{2}/#) != nil }
    }
    private static func withoutYear(_ text: String) -> String {
        guard let year = years(text).last else { return text }
        let title = text[..<year.startIndex]
        return title.allSatisfy(\.isWhitespace) ? text : String(title)
    }
    private static func spaces(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func cleaned(_ text: String) -> String {
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "/:\0"))
        return parts.count == 1 ? text.trimmingCharacters(in: .whitespacesAndNewlines) : spaces(parts.joined())
    }
    var filesystemTitle: String { Self.cleaned(title) }
    package func subfolder(title metadata: String = "") throws -> String {
        if let episode { return episode }
        let name = Self.cleaned(metadata)
        return try Self.safeComponent(name.isEmpty || name == "." || name == ".." ? filesystemTitle : name)
    }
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
    /// With a release year, a different year after the title means another film, such as a sequel.
    public static func matchesSubtitle(_ subtitle: URL, title: String, year: String? = nil) -> Bool {
        func normalized(_ value: String) -> String {
            spaces(value.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")).lowercased()
        }
        let name = normalized(subtitle.deletingPathExtension().lastPathComponent)
        let base = normalized(title)
        guard subtitle.pathExtension.lowercased() == "srt",
              name == base || name.hasPrefix(base + " ") || name.hasPrefix(base + "-") else { return false }
        let years = years(String(name.dropFirst(base.count)))
        return year.map { years.isEmpty || years.contains(Substring($0)) } ?? true
    }
}

public enum Subtitles {
    private static let remuxCopies = "remux-subtitle-copies"
    private struct FilenameSuffix {
        var language: (code: String, label: String)?
        /// Full BCP 47 tag, only when the name has a script or region.
        var languageTag: String?
        var insertion: String.Index
        var flags = Set<String>()
    }
    private static let suffixFlags: Set<String> = ["forced", "sdh", "cc", "commentary", "description", "vi", "hi"]

    private static func languageTag(_ token: String) -> (code: String, label: String)? {
        let code = Language.canonical(token)
        guard (2...3).contains(token.count),
              let label = Locale(identifier: "en").localizedString(forLanguageCode: code), label != code else { return nil }
        return (code, label)
    }

    private static func filenameSuffix(_ stem: String) -> FilenameSuffix {
        let words = stem.matches(of: /[^. _-]+/).map(\.range)
        func word(_ index: Int) -> String { stem[words[index]].lowercased() }
        var suffix = FilenameSuffix(insertion: stem.endIndex)
        var languageIndex: Int?
        var fallback: Int?
        var index = words.count - 1
        while index > 0 {
            let token = word(index)
            if suffixFlags.contains(token) {
                if token == "hi" || token == "vi" { fallback = fallback ?? index }
                suffix.flags.insert(token)
                index -= 1
                continue
            }
            if suffix.language == nil {
                // Try a compound language tag before interpreting its region as a separate token.
                for start in max(1, index - 2)...index {
                    if start < index {
                        let primary = stem[words[start]]
                        // Keep release markers outside the language suffix.
                        if primary == "DV" { continue }
                        if primary == "SD", start + 1 == index, languageTag(token) != nil { continue }
                        // Keep HI/VI as flags before a separate language, while allowing tags such as hi-IN.
                        if suffixFlags.contains(word(start)), languageTag(token) != nil,
                           primary != word(start) || stem[words[index]] == token { continue }
                    }
                    let candidate = stem[words[start].lowerBound..<words[index].upperBound].lowercased()
                    guard let tag = candidate.wholeMatch(of: /([a-z]{2,3})(?:-([a-z]{4}))?(?:-([a-z]{2}|[0-9]{3}))?/),
                          let detected = languageTag(String(tag.1)) else { continue }
                    if let script = tag.2, !Locale.Script(script.capitalized).isISOScript { continue }
                    if let region = tag.3, !Locale.Region(region.uppercased()).isISORegion { continue }
                    suffix.language = detected; languageIndex = start
                    if tag.2 != nil || tag.3 != nil {
                        suffix.languageTag = [Language.filenameCode(detected.code), tag.2?.capitalized, tag.3?.uppercased()].compactMap { $0 }.joined(separator: "-")
                    }
                    index = start - 1
                    break
                }
                if suffix.language != nil { continue }
            }
            if Int(token) != nil {
                let separator = stem[words[index - 1].upperBound..<words[index].lowerBound]
                index -= index > 1 && word(index - 1) == "track" && separator == "-" ? 2 : 1
                continue
            }
            break
        }
        if suffix.language == nil, let fallback {
            suffix.language = languageTag(word(fallback)); languageIndex = fallback
        }
        guard var start = languageIndex else { return suffix }
        while start > 1, suffixFlags.contains(word(start - 1)) { start -= 1 }
        suffix.insertion = words[start - 1].upperBound
        return suffix
    }

    package static func editedFilenameStem(for url: URL) -> String {
        var stem = url.deletingPathExtension().lastPathComponent
        let insertion = filenameSuffix(stem).insertion
        stem.insert(contentsOf: ".Edited", at: insertion)
        return stem
    }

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
        let suffix = filenameSuffix(url.deletingPathExtension().lastPathComponent)
        track.forced = suffix.flags.contains("forced")
        track.hearingImpaired = !suffix.flags.isDisjoint(with: ["sdh", "cc"])
        if suffix.flags.contains("commentary") { track.isCommentary = true }
        track.mkvLanguageTag = suffix.languageTag
        if let tag = suffix.language {
            track.language = tag.code; track.title = tag.label
        }
        return track
    }
    public static func discover(beside input: URL) throws -> [Track] {
        discover(beside: input, among: try FileManager.default.contentsOfDirectory(at: input.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
    }
    public static func discover(beside input: URL, among files: [URL]) -> [Track] {
        let name = MediaName(input), names = [input.lastPathComponent, input.deletingPathExtension().lastPathComponent]
        let copies = try? AppDataStorage.directory(source: input, kind: remuxCopies, recovery: true, create: false)
        var seen = Set<String>()
        return files
            .filter { file in
                file.pathExtension.lowercased() == "srt"
                    && (names.contains { MediaName.matchesSubtitle(file, title: $0) } || MediaName.matchesSubtitle(file, title: name.title, year: name.year))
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
