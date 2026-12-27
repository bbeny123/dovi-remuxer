import Foundation

public struct DoviRemuxerError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum TrackKind: String, Codable, CaseIterable, Sendable {
    case video, audio, subtitles
}

enum DolbyVisionHDR: Int, Codable, Sendable {
    case hdr10 = 1
    case hlg = 4

    init?(stream: [String: Any]) {
        guard stream["color_primaries"] as? String == "bt2020", stream["color_space"] as? String == "bt2020nc" else { return nil }
        switch stream["color_transfer"] as? String {
        case "smpte2084": self = .hdr10
        case "arib-std-b67": self = .hlg
        default: return nil
        }
    }

    var hevcTransfer: Int { self == .hdr10 ? 16 : 18 }
}

public struct Track: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(source.path)#\(index)" }
    public let source: URL
    public let index: Int
    public var mkvID: Int?
    var mkvLanguageTag: String?
    public let kind: TrackKind
    public let codec: String
    public var profile: String?
    public var language: String = "und"
    public var languageOverride: String = ""
    public var title: String = ""
    public var sourceTitle: String?
    public var automaticTitle: String?
    public var channels: Int?
    public var isDefault = false
    public var forced = false
    public var hearingImpaired = false
    var isOriginal: Bool?
    var isCommentary: Bool?
    public var dvProfile: Int?
    package var dualTrackDV7: DualTrackDV7?
    public var dvUncertain = false
    public var dvSignalled = false
    // Container signalling can be absent even when MediaInfo or an RPU sample identifies DV.
    var hasDVConfiguration = false
    /// "FEL" or "MEL" when MediaInfo reports it.
    public var enhancementLayer: String?
    var dvBLCompatibilityID: Int?
    var dolbyVisionHDR: DolbyVisionHDR?
    var baseLayerHDR: DolbyVisionHDR? {
        switch dvProfile {
        case nil: dolbyVisionHDR
        case 7: .hdr10
        case 8: dvBLCompatibilityID.flatMap(DolbyVisionHDR.init)
        default: nil
        }
    }
    var needsMP4ColorRecord: Bool?
    var limitedRangeVideoIndex: Int?
    var inBandHEVCParameters: Bool?
    var exportHEVCColorFilter: String?
    public var sourceStamp: FileStamp?
    public var frameRate: String?
    public var width: Int?
    public var height: Int?
    public var isExternal = false
    public var copyAlongside = true
    public var selected = false

    // Keep transient probe state out of task settings. Preserve metadata used by the mux.
    enum CodingKeys: String, CodingKey {
        case source, index, mkvID, kind, codec, profile, language, languageOverride, title, channels, isDefault, forced
        case hearingImpaired, dvProfile, dvUncertain, sourceStamp, frameRate, width, height, isExternal, copyAlongside, selected
        case isOriginal, isCommentary, inBandHEVCParameters, dvBLCompatibilityID, dolbyVisionHDR, needsMP4ColorRecord, dualTrackDV7
    }

    public init(source: URL, index: Int, kind: TrackKind, codec: String) {
        self.source = source; self.index = index; self.kind = kind; self.codec = codec
    }

    package var dvName: String? { dvProfile.map { "DV \($0)" + (enhancementLayer.map { " " + $0 } ?? "") } }
    public var effectiveLanguage: String {
        let override = languageOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return Language.canonical(override.isEmpty ? language : override)
    }
    public var muxLanguage: String? {
        if !languageOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return effectiveLanguage }
        let detected = Language.canonical(language)
        return isExternal && detected != "und" ? detected : nil
    }

    /// Uses the source title, so editing the output title does not change the selection.
    var isCommentaryTrack: Bool {
        isCommentary == true || sourceTitle?.localizedCaseInsensitiveContains("commentary") == true
    }
    /// Keeps a region or script that the language alone does not imply: pt-BR stays, pl-PL is pl.
    var filenameLanguage: String {
        let code = Language.filenameCode(effectiveLanguage)
        guard isExternal, languageOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let mkvLanguageTag else { return code }
        return mkvLanguageTag.lowercased() == code + "-" + code ? code : mkvLanguageTag
    }
    /// Flags that a subtitle copy keeps in its filename.
    var filenameFlags: String {
        (forced ? ".forced" : "") + (hearingImpaired ? ".sdh" : "") + (isCommentary == true ? ".commentary" : "")
    }
    public var lossless: Bool {
        ["truehd", "mlp", "flac", "alac", "wavpack", "ape"].contains(codec)
            || codec.hasPrefix("pcm_")
            || (codec == "dts" && (profile?.lowercased().contains("ma") == true || profile?.contains("XLL") == true))
    }
    public var bitmap: Bool { ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"].contains(codec) }
    var mp4HEVCSampleEntry: String {
        inBandHEVCParameters == true || ["ts", "m2ts"].contains(source.pathExtension.lowercased()) ? "hev1" : "hvc1"
    }
    public var displayName: String {
        let parts = [Language.name(effectiveLanguage), title.isEmpty ? (profile ?? codec.uppercased()) : title,
                     channels.map { "\($0) ch" } ?? "", forced ? "Forced" : ""]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension [Track] {
    public mutating func clearVideoTitles() {
        for i in indices where self[i].kind == .video { self[i].title = "" }
    }
}

public struct MediaAsset: Hashable, Sendable {
    public let url: URL
    public var tracks: [Track]
    public var duration: Double?
    public var chapterCount: Int
    public var attachments: [Attachment]
    public var title: String?
    package var dualTrackDV7: DualTrackDV7? { tracks.lazy.compactMap(\.dualTrackDV7).first }
    var dualTrackLayerSizes: [Int: Double] = [:]
    public init(url: URL, tracks: [Track], duration: Double? = nil, chapterCount: Int = 0, attachments: [Attachment] = [], title: String? = nil) {
        self.url = url; self.tracks = tracks; self.duration = duration
        self.chapterCount = chapterCount; self.attachments = attachments
        self.title = title
    }
    /// Compares tracks and attachments across revisions of a file, whether or not attachments are selected.
    public func hasSameTracks(as other: MediaAsset) -> Bool {
        func unstamped(_ track: Track) -> Track { var track = track; track.sourceStamp = nil; return track }
        return tracks.map(unstamped) == other.tracks.map(unstamped)
            && attachments.map(\.id) == other.attachments.map(\.id) && attachments.map(\.name) == other.attachments.map(\.name)
    }
}

public struct Attachment: Codable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public var mkvID: Int?
    public var selected = true
    public init(id: Int, name: String) { self.id = id; self.name = name }
}

public enum Language {
    private static let aliases = ["pl": "pol", "en": "eng", "de": "deu", "ger": "deu",
        "fr": "fra", "fre": "fra", "es": "spa", "esp": "spa", "it": "ita", "ja": "jpn",
        "jp": "jpn", "ko": "kor", "pt": "por", "ru": "rus", "zh": "zho", "chi": "zho"]
    public static func canonical(_ value: String) -> String {
        let value = value.lowercased().split(separator: "-").first.map(String.init) ?? "und"
        if let alias = aliases[value] { return alias }
        guard (2...3).contains(value.count), value.utf8.allSatisfy({ (97...122).contains($0) }) else { return value }
        return Locale.LanguageCode(value).identifier(.alpha3)
            ?? Locale.LanguageCode(Locale.canonicalLanguageIdentifier(from: value)).identifier(.alpha3)
            ?? value
    }
    public static func filenameCode(_ value: String) -> String {
        let code = canonical(value)
        guard (2...3).contains(code.count), code.unicodeScalars.allSatisfy({ (97...122).contains($0.value) }) else { return "und" }
        let identifier = Locale.canonicalLanguageIdentifier(from: code)
        return Locale.LanguageCode(identifier).identifier(.alpha2) ?? code
    }
    public static func name(_ code: String) -> String {
        let code = canonical(code)
        return ["pol": localized("Polish"), "eng": localized("English"), "deu": localized("German"), "fra": localized("French"),
                "spa": localized("Spanish"), "ita": localized("Italian"), "jpn": localized("Japanese"), "und": "" ][code] ?? code
    }
}

extension [Track] {
    /// The primary video track.
    public var video: Track? { first { $0.kind == .video } }
}

extension URL {
    /// A standalone RPU without video.
    public var isRPU: Bool { ["bin", "rpu"].contains(pathExtension.lowercased()) }
}

/// Track types whose commentary is left out of automatic selection.
public struct CommentaryRules: Codable, Hashable, Sendable {
    public var audio = true
    public var subtitles = true
    public init() {}
    func skips(_ track: Track) -> Bool {
        switch track.kind {
        case .video: false
        case .audio: audio && track.isCommentaryTrack
        case .subtitles: subtitles && track.isCommentaryTrack
        }
    }
}

public enum TrackSelection {
    static func compatibilityTrack(for main: Track, in audio: some Sequence<Track>) -> Track? {
        guard main.codec == "truehd" || main.codec == "mlp" else { return nil }
        let language = Language.canonical(main.language)
        return audio.first { ($0.codec == "ac3" || $0.codec == "eac3") && !$0.isCommentaryTrack && Language.canonical($0.language) == language }
    }

    public static func apply(to tracks: [Track], audioLanguages: [String], srtLanguages: [String], pgsLanguages: [String] = [],
                             audioAllLanguages: Bool = false, srtAllLanguages: Bool = false, pgsAllLanguages: Bool = false,
                             skipCommentary: CommentaryRules = CommentaryRules()) -> [Track] {
        let audio = tracks.filter { $0.kind == .audio && !$0.isExternal }
        var audioIDs = Set<String>()
        // A film whose only audio is commentary still needs sound.
        if let first = audio.first(where: { !skipCommentary.skips($0) }) ?? audio.first {
            audioIDs.insert(first.id)
            if let compat = compatibilityTrack(for: first, in: audio) { audioIDs.insert(compat.id) }
        }
        let wantedAudio = Set(audioLanguages.map(Language.canonical))
        let wantedSubs = Set(srtLanguages.map(Language.canonical))
        let wantedPGS = Set(pgsLanguages.map(Language.canonical))
        let firstVideo = tracks.video?.id
        return tracks.map { original in
            var track = original
            switch track.kind {
            case .video: track.selected = track.id == firstVideo
            case .audio: track.selected = audioIDs.contains(track.id)
                || !skipCommentary.skips(track) && (audioAllLanguages || wantedAudio.contains(Language.canonical(track.language)))
            case .subtitles:
                let language = Language.canonical(track.language)
                track.selected = !skipCommentary.skips(track) && (["subrip", "mov_text"].contains(track.codec) && (srtAllLanguages || track.isExternal || wantedSubs.contains(language))
                    || track.codec == "hdmv_pgs_subtitle" && (pgsAllLanguages || wantedPGS.contains(language)))
            }
            return track
        }
    }
}
