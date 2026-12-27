import Foundation

public struct MediaName: Sendable {
    public let title: String
    public let episode: String?
    /// Everything up to the episode number, with the year that the title omits.
    let datedEpisode: String?
    /// Release year removed from a film title.
    let year: String?
    public init(_ input: URL) { self.init(stem: input.deletingPathExtension().lastPathComponent) }
    init(stem: String) {
        // Release names use dots. In a name with spaces, a year is part of the title, as in Blade Runner 2049.
        let removesYear = !stem.contains(where: \.isWhitespace)
        func withoutYear(_ text: String) -> String { removesYear ? Self.withoutYear(text) : text }
        let dotted = stem.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        if let match = Self.episodePattern?.firstMatch(in: dotted, range: NSRange(dotted.startIndex..., in: dotted)),
           let range = Range(match.range, in: dotted),
           let season = Range(match.range(at: 1), in: dotted), let number = Range(match.range(at: 2), in: dotted),
           let joined = Range(match.range(at: 3), in: dotted) {
            let token = String(format: "S%02dE%02d", Int(dotted[season])!, Int(dotted[number])!) + dotted[joined].uppercased()
            episode = token; year = nil
            datedEpisode = String(dotted[..<range.upperBound])
            title = Self.spaces(withoutYear(String(dotted[..<range.lowerBound])) + " " + token)
        } else {
            episode = nil; datedEpisode = nil
            title = Self.spaces(withoutYear(dotted))
            year = title == Self.spaces(dotted) ? nil : Self.years(dotted).last.map(String.init)
        }
    }
    private static let episodePattern = try? NSRegularExpression(pattern: #"(?i)\bS([0-9]{1,3})E([0-9]{1,3})((?:-?E[0-9]{1,3})*)\b"#)
    fileprivate static func years(_ text: String) -> [Substring] {
        text.split(whereSeparator: \.isWhitespace).filter {
            // Names are parsed often while drawing, where a regex is far slower.
            $0.utf8.count == 4 && ($0.hasPrefix("19") || $0.hasPrefix("20")) && $0.utf8.allSatisfy { (48...57).contains($0) }
        }
    }
    private static func withoutYear(_ text: String) -> String {
        guard let year = years(text).last else { return text }
        let title = text[..<year.startIndex]
        return title.allSatisfy(\.isWhitespace) ? text : String(title)
    }
    fileprivate static func spaces(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func cleaned(_ text: String) -> String {
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "/:\0"))
        return parts.count == 1 ? text.trimmingCharacters(in: .whitespacesAndNewlines) : spaces(parts.joined())
    }
    /// Film title and release year, from a release name or a year in parentheses at the end.
    private var dated: (title: String, year: String)? {
        guard episode == nil else { return nil }
        if let year { return (title, year) }
        guard title.hasSuffix(")"), let match = title.wholeMatch(of: #/(.+?)\s*\(((?:19|20)[0-9]{2})\)/#) else { return nil }
        return (String(match.1), String(match.2))
    }
    /// Default metadata title and filename. A kept year belongs to the filename only.
    package func output(keepYear: Bool) -> (title: String, filename: String) {
        guard keepYear, let dated else { return (title, title) }
        return (dated.title, "\(dated.title) (\(dated.year))")
    }
    package func subfolder(title metadata: String = "", keepYear: Bool = false) throws -> String {
        if let episode { return episode }
        let dated = keepYear ? dated : nil
        var name = Self.cleaned(metadata)
        if name.isEmpty || name == "." || name == ".." { name = Self.cleaned(dated?.title ?? title) }
        if let dated, !name.hasSuffix("(\(dated.year))") { name += " (\(dated.year))" }
        return try Self.safeComponent(name)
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
    /// Removes release tags or a trailing year in parentheses from a container title.
    static func cleanTitle(_ title: String) -> String {
        let name = MediaName(stem: title)
        if name.episode != nil || !title.contains(where: \.isWhitespace) { return name.title }
        return spaces(title.replacing(#/\s*\((?:19|20)[0-9]{2}\)\s*$/#, with: ""))
    }
}

/// Subtitle filename prepared once, then matched against every film in its folder.
public struct SubtitleName {
    let file: URL
    private let name: String
    public init(_ file: URL) { self.file = file; name = Self.normalized(file.deletingPathExtension().lastPathComponent) }
    public static func normalized(_ text: String) -> String {
        text.lowercased().split { $0 == "." || $0 == "_" || $0.isWhitespace }.joined(separator: " ")
    }
    /// Expects a normalized title. With a release year, a different year after the title means another film, such as a sequel.
    public func matches(_ title: String, year: String? = nil) -> Bool {
        guard name.hasPrefix(title) else { return false }
        let rest = name.dropFirst(title.count)
        guard rest.isEmpty || rest.first == " " || rest.first == "-" else { return false }
        guard let year else { return true }
        let years = MediaName.years(String(rest))
        return years.isEmpty || years.contains(Substring(year))
    }
}

public enum Subtitles {
    private static let remuxCopies = "remux-subtitle-copies"
    private struct FilenameSuffix {
        var hearingImpaired = false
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
        // HI is Hindi on its own and hearing impaired beside another language.
        suffix.hearingImpaired = !suffix.flags.isDisjoint(with: ["sdh", "cc"]) || suffix.language != nil && suffix.flags.contains("hi")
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
        track.hearingImpaired = suffix.hearingImpaired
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
        SubtitleFolder(files).tracks(beside: input)
    }
    fileprivate static func tracks(_ files: [URL], beside input: URL) -> [Track] {
        let copies = try? AppDataStorage.directory(source: input, kind: remuxCopies, recovery: true, create: false)
        var seen = Set<String>()
        return files
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .filter { file in
                guard let copies, let stamp = try? FileStamp(file), let key = remuxCopyKey(stamp) else { return true }
                return !FileManager.default.fileExists(atPath: copies.appendingPathComponent(key).path)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { track(at: $0) }
            .filter { seen.insert($0.id).inserted }
    }
}

/// Prepared names from one folder listing, shared by all its films.
public struct SubtitleFolder {
    private let subtitles: [SubtitleName]
    private let films: [(title: String, year: String?)]
    public init(_ files: [URL]) {
        subtitles = files.filter { $0.pathExtension.lowercased() == "srt" }.map(SubtitleName.init)
        films = subtitles.isEmpty ? [] : files.filter { Batch.inputExtensions.contains($0.pathExtension.lowercased()) }.map {
            let name = MediaName($0); return (SubtitleName.normalized(name.title), name.year)
        }
    }
    public func tracks(beside input: URL) -> [Track] {
        let name = MediaName(input)
        let stems = [input.lastPathComponent, input.deletingPathExtension().lastPathComponent, name.datedEpisode].compactMap(\.self).map { (text: SubtitleName.normalized($0), year: String?.none) }
        let keys = stems + [(SubtitleName.normalized(name.title), name.year)]
        let matching = subtitles.filter { subtitle in
            guard let length = keys.filter({ subtitle.matches($0.text, year: $0.year) }).map(\.text.count).max() else { return false }
            // A film with a longer matching title owns the file: Dune Part Two beside Dune.
            return !films.contains { $0.title.count > length && subtitle.matches($0.title, year: $0.year) }
        }
        return Subtitles.tracks(matching.map(\.file), beside: input)
    }
}
