import Foundation

public enum CheckGroup: String, CaseIterable, Sendable {
    case rpu = "Dolby Vision / RPU", audio = "Audio", subtitles = "Subtitles", names = "Names and metadata"

    public var title: String {
        switch self {
        case .rpu: localized("Dolby Vision / RPU")
        case .audio: localized("Audio")
        case .subtitles: localized("Subtitles")
        case .names: localized("Names and metadata")
        }
    }
}

public enum CheckRule: String, CaseIterable, Codable, Sendable {
    case dv, cm, l5, l6, variableL6 = "variable_l6"
    case lastCut = "last_cut", firstCut = "first_cut", startCuts = "start_cuts", endCuts = "end_cuts"
    case lossless, compatibility, audioOrder = "audio_order"
    case internalSubtitles = "internal_subtitles", externalSubtitles = "external_subtitles"
    case subtitleSyntax = "subtitle_syntax", subtitleEncoding = "subtitle_encoding"
    case italics, topAlignment = "top_alignment"
    case filename, containerTitle = "container_title", trackNames = "track_names", languages

    public var group: CheckGroup {
        switch self {
        case .lastCut, .firstCut, .startCuts, .endCuts, .l5, .l6, .variableL6, .dv, .cm: .rpu
        case .lossless, .compatibility, .audioOrder: .audio
        case .internalSubtitles, .externalSubtitles, .subtitleEncoding, .subtitleSyntax, .italics, .topAlignment: .subtitles
        case .filename, .containerTitle, .trackNames, .languages: .names
        }
    }
    public var title: String {
        switch self {
        case .lastCut: localized("Last frame is not a scene cut")
        case .firstCut: localized("First frame is a scene cut")
        case .startCuts: localized("Consecutive scene cuts at start")
        case .endCuts: localized("Consecutive scene cuts at end")
        case .l5: localized("L5 — active area")
        case .l6: localized("L6 — MaxCLL / MaxFALL")
        case .variableL6: localized("Variable L6")
        case .dv: localized("Dolby Vision profile")
        case .cm: localized("CM version")
        case .lossless: localized("Lossless audio")
        case .compatibility: localized("TrueHD — AC-3 compatibility track")
        case .internalSubtitles: localized("Embedded SRT / mov_text")
        case .externalSubtitles: localized("External SRT")
        case .filename: localized("Clean filenames")
        case .containerTitle: localized("Container title")
        case .trackNames: localized("Automatic track names")
        case .languages: localized("Audio and subtitle languages")
        case .audioOrder: localized("Audio order")
        case .subtitleEncoding: localized("UTF-8 encoding")
        case .subtitleSyntax: localized("SRT syntax")
        case .italics: localized("Italics <i>")
        case .topAlignment: localized("Position {\\an8}")
        }
    }
}

public struct CheckOptions: Codable, Equatable, Sendable {
    public var disabled: [CheckRule] = []
    public var subtitleLanguages: [String] = []
    public var requireMovieTitle = true
    public var requireEpisodeTitle = true
    public init() {}
    public var isEnabled: Bool { CheckRule.allCases.contains(where: enabled) }
    public func enabled(_ group: CheckGroup) -> Bool {
        CheckRule.allCases.contains { $0.group == group && enabled($0) }
    }
    public func enabled(_ rule: CheckRule) -> Bool { !disabled.contains(rule) }
    public var checksExternalSubtitleContents: Bool {
        [CheckRule.subtitleEncoding, .subtitleSyntax, .italics, .topAlignment].contains(where: enabled)
    }
    public var checksExternalSubtitles: Bool {
        [CheckRule.externalSubtitles, .filename, .languages].contains(where: enabled) || checksExternalSubtitleContents
    }
    public mutating func setEnabled(_ rule: CheckRule, _ enabled: Bool) {
        disabled.removeAll { $0 == rule }
        if !enabled { disabled.append(rule) }
    }
    enum CodingKeys: String, CodingKey {
        case disabled, subtitleLanguages = "subtitle_languages", requireMovieTitle = "require_movie_title", requireEpisodeTitle = "require_episode_title"
    }
    public init(from decoder: Decoder) throws {
        self.init(); let c = try decoder.container(keyedBy: CodingKeys.self)
        disabled = try c.decodeIfPresent([CheckRule].self, forKey: .disabled) ?? disabled
        subtitleLanguages = try c.decodeIfPresent([String].self, forKey: .subtitleLanguages) ?? subtitleLanguages
        requireMovieTitle = try c.decodeIfPresent(Bool.self, forKey: .requireMovieTitle) ?? requireMovieTitle
        requireEpisodeTitle = try c.decodeIfPresent(Bool.self, forKey: .requireEpisodeTitle) ?? requireEpisodeTitle
    }
}

public enum CheckStatus: Int, CaseIterable, Sendable {
    case skipped, info, ok, review, warning, error
    public var title: String {
        switch self { case .skipped: localized("Skipped"); case .info: localized("Info"); case .ok: localized("OK"); case .review: localized("Review"); case .warning: localized("Warning"); case .error: localized("Error") }
    }
}

public struct CheckFinding: Identifiable, Sendable {
    public let rule: CheckRule
    public let status: CheckStatus
    public let detail: String
    public let file: URL?
    public var id: String { rule.rawValue + "|" + (file?.path ?? "") }
    public init(_ rule: CheckRule, _ status: CheckStatus, _ detail: String, file: URL? = nil) {
        self.rule = rule; self.status = status; self.file = file
        self.detail = detail.hasSuffix(".") ? String(detail.dropLast()) : detail
    }
}

public struct CheckedSubtitle: Sendable {
    public let track: Track
    public let data: Data
    public init(track: Track, data: Data) { self.track = track; self.data = data }
}

public struct CheckReport: Sendable {
    public let source: URL
    public let stamp: FileStamp
    public let rpuStamp: FileStamp?
    public let noRPU: Bool
    public var rpuUnchecked = false
    public let externalSubtitles: [CheckSubtitleInput]?
    public let findings: [CheckFinding]
    public let video: String
    public let cm: String
    public let audio: String
    public let duration: Double?
    public let checkedAt: Date
    public let options: CheckOptions
    public let languages: [String]
    public var status: CheckStatus { findings.map(\.status).max(by: { $0.rawValue < $1.rawValue }) ?? .skipped }
    public func count(_ status: CheckStatus) -> Int { findings.filter { $0.status == status }.count }
}

public struct CheckFacts: Sendable {
    public var summary: RPUSummary?
    public var cuts: SceneCuts?
    public var l5: L5Configuration?
    public var l6: RPUL6?
    public var asset: MediaAsset?
    public var videoDetails: VideoDetails?
    public var subtitles: [CheckedSubtitle] = []
    public var failures: [CheckRule: String] = [:]
    public var pendingRPU: Set<CheckRule> = []
    public init() {}
    public var dvProfile: Int? { asset?.tracks.first(where: { $0.kind == .video })?.dvProfile ?? videoDetails?.dvProfile }
    public var cm: String {
        let line = summary?.text.components(separatedBy: .newlines).first { $0.hasPrefix("DM version:") } ?? ""
        if line.contains("2.9") && line.contains("4.0") { return localized("Mixed CM: 2.9 + 4.0") }
        if line.contains("4.0") { return "CM 4.0" }
        if line.contains("2.9") { return "CM 2.9" }
        return localized("Unknown CM")
    }

    public func evaluate(source: URL, options: CheckOptions, languages: [String]) -> [CheckFinding] {
        let raw = ["bin", "rpu", "hevc"].contains(source.pathExtension.lowercased())
        let container = ["mkv", "mp4"].contains(source.pathExtension.lowercased())
        let wanted = Array(Set(languages.map(Language.canonical))).sorted()
        let audio = asset?.tracks.filter { $0.kind == .audio } ?? []
        var result: [CheckFinding] = []
        for rule in CheckRule.allCases {
            func add(_ status: CheckStatus, _ text: String, file: URL? = nil) { result.append(CheckFinding(rule, status, text, file: file)) }
            guard options.enabled(rule) else { add(.skipped, localized("Disabled in settings.")); continue }
            if let error = failures[rule] { add(.error, error); continue }
            if pendingRPU.contains(rule) {
                if rule == .dv, let profile = dvProfile { add(.info, "DV \(profile)") }
                else { add(.skipped, localized("RPU unchecked")) }
                continue
            }
            if rule.group == .rpu, summary == nil {
                if rule == .dv, let profile = dvProfile {
                    add(.info, "DV \(profile)")
                    continue
                }
                let cachedCuts = [.firstCut, .startCuts].contains(rule) && cuts != nil
                let cachedL6 = [.l6, .variableL6].contains(rule) && l6 != nil
                if !cachedCuts && !cachedL6 {
                    add(.skipped, localized("Source contains no Dolby Vision RPU."))
                    continue
                }
            }
            if [.lossless, .compatibility, .audioOrder, .trackNames, .languages].contains(rule), raw {
                add(.skipped, localized("Standalone RPU / HEVC — no container tracks.")); continue
            }
            if [.filename, .containerTitle, .internalSubtitles, .externalSubtitles, .subtitleEncoding, .subtitleSyntax, .italics, .topAlignment].contains(rule), !container {
                add(.skipped, localized("This check applies to MKV / MP4.")); continue
            }
            switch rule {
            case .dv: add(.info, summary!.profileName + localized(" · \(summary!.frames) frames"))
            case .cm: add(cm == "CM 4.0" ? .ok : .warning, cm)
            case .lastCut:
                let present = cuts?.frames.contains((summary?.frames ?? 0) - 1) == true
                add(present ? .warning : .ok, present ? localized("Last frame has a scene cut.") : localized("No."))
            case .firstCut:
                if let first = cuts?.frames.first {
                    add(first == 0 ? .ok : .error, first == 0 ? localized("Yes") : localized("No · first scene cut: frame \(first)"))
                } else { add(.error, localized("No · no scene cuts")) }
            case .startCuts, .endCuts:
                let run = rule == .startCuts ? cuts?.consecutiveStartCuts : summary.flatMap { cuts?.consecutiveEndCuts(lastFrame: $0.frames - 1) }
                if let run {
                    add(.error, localized("Yes — \(run.lowerBound)–\(run.upperBound), \(run.count) consecutive frames."))
                } else { add(.ok, localized("No.")) }
            case .l5:
                if let l5, let summary {
                    do {
                        let segments = try l5.segments(frames: summary.frames)
                        let zero = segments.allSatisfy { $0.area == ActiveArea() }
                        add(zero ? .warning : .ok, zero ? localized("All offsets are zero.") : localized("Non-zero offsets · \(segments.count > 1 ? localized("variable L5, \(segments.count) ranges") : localized("constant L5"))."))
                    } catch { add(.error, error.localizedDescription) }
                } else { add(.error, localized("No L5.")) }
            case .l6:
                if let l6, !l6.isEmpty {
                    add(l6.hasZeroContentLight ? .warning : .ok, l6.value.text + (l6.hasZeroContentLight ? localized(" · zero MaxCLL / MaxFALL detected") : ""))
                } else { add(.warning, localized("No L6.")) }
            case .variableL6:
                if l6?.variable == true {
                    add(.warning, localized("Variable L6 detected."))
                } else if l6?.isEmpty != false {
                    add(.skipped, localized("No L6."))
                } else {
                    add(.ok, localized("Constant L6."))
                }
            case .lossless:
                let names = audio.filter(\.lossless).map { $0.title.isEmpty ? $0.profile ?? $0.codec.uppercased() : $0.title }
                add(.info, names.isEmpty ? localized("No lossless audio.") : names.joined(separator: " · "))
            case .compatibility:
                let thd = audio.filter { ["truehd", "mlp"].contains($0.codec) }
                let missing = thd.filter { track in !audio.contains { $0.codec == "ac3" && Language.canonical($0.language) == Language.canonical(track.language) } }
                if thd.isEmpty {
                    add(.skipped, localized("No TrueHD."))
                } else if missing.isEmpty {
                    add(.ok, localized("Same-language AC-3 is present."))
                } else {
                    add(.error, localized("No AC-3 for: \(missing.map { "#\($0.index) \($0.language)" }.joined(separator: ", "))"))
                }
            case .audioOrder:
                let lossyFirst = audio.firstIndex(where: \.lossless).map { audio[..<$0].contains { !$0.lossless } } ?? false
                if audio.isEmpty {
                    add(.skipped, localized("No audio."))
                } else if lossyFirst {
                    add(.warning, localized("Lossy audio precedes lossless audio."))
                } else {
                    add(.ok, localized("Audio order is correct."))
                }
            case .languages:
                let unknown = ((asset?.tracks ?? []) + subtitles.map(\.track)).filter { $0.kind != .video && Language.canonical($0.language) == "und" }
                add(unknown.isEmpty ? .ok : .warning, unknown.isEmpty ? localized("Languages are specified.") : localized("Language missing: \(unknown.map { $0.isExternal ? $0.source.lastPathComponent : "#\($0.index) \($0.codec)" }.joined(separator: ", "))"))
            case .trackNames:
                let managed = asset?.tracks.filter { $0.automaticTitle != nil } ?? []
                let wrong = managed.filter { $0.sourceTitle != $0.automaticTitle }
                if managed.isEmpty {
                    add(.skipped, localized("No tracks with an automatic naming rule."))
                } else if wrong.isEmpty {
                    add(.ok, localized("Names match."))
                } else {
                    add(.warning, wrong.map { "#\($0.index): “\($0.sourceTitle ?? "")” → “\($0.automaticTitle!)”" }.joined(separator: "\n"))
                }
            case .internalSubtitles, .externalSubtitles:
                let tracks = rule == .internalSubtitles ? asset?.tracks.filter { $0.kind == .subtitles && ["subrip", "mov_text"].contains($0.codec) } ?? [] : subtitles.map(\.track)
                let found = Set(tracks.map { Language.canonical($0.language) })
                let missing = wanted.filter { !found.contains($0) }
                if wanted.isEmpty {
                    add(.skipped, localized("No required languages configured."))
                } else if missing.isEmpty {
                    add(.ok, localized("Present: \(wanted.joined(separator: ", "))"))
                } else {
                    add(.warning, localized("Missing: \(missing.joined(separator: ", "))"))
                }
            case .containerTitle:
                let title = asset?.title ?? ""
                let required = MediaName(source).episode == nil ? options.requireMovieTitle : options.requireEpisodeTitle
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { add(required ? .error : .skipped, required ? localized("No container title.") : localized("Title is not required.")) }
                else {
                    let expected = MediaName(source.deletingLastPathComponent().appendingPathComponent(title + ".mkv")).title
                    add(title == expected ? .ok : .warning, title == expected ? title : "“\(title)” → “\(expected)”")
                }
            case .filename:
                let expected = Self.cleanStem(source)
                var wrong = source.deletingPathExtension().lastPathComponent == expected ? [] : ["\(source.lastPathComponent) → \(expected).\(source.pathExtension)"]
                for subtitle in subtitles {
                    let track = subtitle.track, name = track.source.lastPathComponent
                    let clean = expected + "." + Language.filenameCode(track.language) + (track.forced ? ".forced" : "")
                    let stem = track.source.deletingPathExtension().lastPathComponent
                    // Numbered duplicates are produced by our subtitle-copy planner.
                    let number = stem.hasPrefix(clean + ".") ? Int(stem.dropFirst(clean.count + 1)) : nil
                    if stem != clean && !(number.map { $0 >= 2 } ?? false) { wrong.append("\(name) → \(clean).srt") }
                }
                add(wrong.isEmpty ? .ok : .warning, wrong.isEmpty ? localized("Names are clean.") : wrong.joined(separator: "\n"))
            case .subtitleEncoding, .subtitleSyntax, .italics, .topAlignment:
                result += externalSubtitleFindings(rule)
            }
        }
        return result
    }

    private func externalSubtitleFindings(_ rule: CheckRule) -> [CheckFinding] {
        var result: [CheckFinding] = []
        func add(_ status: CheckStatus, _ text: String, file: URL) {
            result.append(CheckFinding(rule, status, text, file: file))
        }
        guard !subtitles.isEmpty else { return [CheckFinding(rule, .skipped, localized("No matching external SRT files."))] }
        for subtitle in subtitles {
            let file = subtitle.track.source
            guard let text = String(data: subtitle.data, encoding: .utf8), !text.contains("\0") else {
                add(rule == .subtitleEncoding ? .error : .skipped, localized("File is not valid UTF-8."), file: file)
                continue
            }
            switch rule {
            case .subtitleEncoding: add(.ok, localized("UTF-8; BOM is optional."), file: file)
            case .subtitleSyntax:
                let issue = Self.srtIssue(text)
                add(issue == nil ? .ok : .error, issue ?? localized("Valid SRT."), file: file)
            case .italics:
                let has = text.range(of: #"(?i)<i(?:\s[^>]*)?>"#, options: .regularExpression) != nil
                add(has ? .ok : .review, has ? localized("Contains italics.") : localized("No italics — check whether they are needed."), file: file)
            case .topAlignment:
                let has = text.contains("{\\an8}") || text.contains("{/an8}")
                add(has ? .ok : .review, has ? localized("Contains top-alignment tags {\\an8}.") : localized("No top-alignment tags {\\an8} — check whether they are needed."), file: file)
            default: break
            }
        }
        return result
    }

    public static func cleanStem(_ source: URL) -> String {
        let stem = source.deletingPathExtension().lastPathComponent
        for suffix in ["Original", "Hybrid", "Generated"] where stem.hasSuffix("." + suffix) {
            let base = String(stem.dropLast(suffix.count + 1))
            return MediaName(URL(fileURLWithPath: base + ".mkv")).title + "." + suffix
        }
        return MediaName(source).title
    }

    public static func srtIssue(_ text: String) -> String? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard !text.isEmpty else { return localized("Empty SRT.") }
        var blocks: [[String]] = [], lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !lines.isEmpty { blocks.append(lines); lines = [] }
            } else { lines.append(line) }
        }
        if !lines.isEmpty { blocks.append(lines) }
        let pattern = #"^(\d+):([0-5]\d):([0-5]\d),(\d{3})\s+-->\s+(\d+):([0-5]\d):([0-5]\d),(\d{3})(?:\s+.*)?$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        for (index, lines) in blocks.enumerated() {
            guard lines.count >= 3, Int(lines[0].trimmingCharacters(in: .whitespaces)) != nil,
                  let match = regex.firstMatch(in: lines[1], range: NSRange(lines[1].startIndex..., in: lines[1])) else { return localized("Invalid SRT block: \(index + 1).") }
            let fields = (1...8).compactMap { Range(match.range(at: $0), in: lines[1]).flatMap { Double(lines[1][$0]) } }
            guard fields.count == 8 else { return localized("Invalid timestamp in block \(index + 1).") }
            let start = fields[0] * 3600 + fields[1] * 60 + fields[2] + fields[3] / 1000
            let end = fields[4] * 3600 + fields[5] * 60 + fields[6] + fields[7] / 1000
            guard end > start, !lines.dropFirst(2).joined().trimmingCharacters(in: .whitespaces).isEmpty else { return localized("Empty text or invalid time range in block \(index + 1).") }
        }
        return nil
    }
}
