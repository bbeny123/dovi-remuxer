import Foundation

public enum HybridChapters: String, Codable, CaseIterable, Sendable {
    case none, base, fallback
    public var title: String {
        switch self { case .none: localized("None"); case .base: localized("Base only"); case .fallback: localized("Base, otherwise Donor") }
    }
}
public enum HybridAttachments: String, Codable, CaseIterable, Sendable {
    case none, base, both
    public var title: String {
        switch self { case .none: localized("None"); case .base: localized("Base"); case .both: localized("Base + Donor") }
    }
}

public struct HybridDefaults: Codable, Equatable, Sendable {
    private struct FixDefaults: Decodable {
        let value: RPUFixOptions
        init(from decoder: Decoder) throws {
            value = try RPUFixOptions(from: decoder, defaultL5Mode: .detection)
        }
    }

    public var audioLanguages: [String] = []
    public var srtLanguages: [String] = []
    public var pgsLanguages: [String] = []
    public var audioAllLanguages = false
    public var srtAllLanguages = false
    public var pgsAllLanguages = false
    public var nearbySRT = true
    public var nearbySRTLanguages: [String] = []
    public var nearbySRTAllLanguages = true
    public var showDonor = false
    public var chapters = HybridChapters.fallback
    public var attachments = HybridAttachments.base
    public var output = HybridOutput.auto
    public var fix = RPUFixOptions(l5Mode: .detection)
    public var analysisDetection = false
    public var quickShiftSeconds = 180
    public var proresEncoder = ProResEncoder.videotoolbox
    public var proresProfile: Int?
    public init() {}
    enum CodingKeys: String, CodingKey {
        case audioLanguages = "audio_languages", srtLanguages = "srt_languages", pgsLanguages = "pgs_languages"
        case audioAllLanguages = "audio_all_languages", srtAllLanguages = "srt_all_languages", pgsAllLanguages = "pgs_all_languages"
        case nearbySRT = "nearby_srt", chapters, attachments, output, fix
        case nearbySRTLanguages = "nearby_srt_languages", nearbySRTAllLanguages = "nearby_srt_all_languages"
        case analysisDetection = "analysis_detection", quickShiftSeconds = "quick_shift_seconds"
        case showDonor = "show_donor"
        case proresEncoder = "prores_encoder", proresProfile = "prores_profile"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        audioLanguages = try c.decodeIfPresent([String].self, forKey: .audioLanguages) ?? audioLanguages
        srtLanguages = try c.decodeIfPresent([String].self, forKey: .srtLanguages) ?? srtLanguages
        pgsLanguages = try c.decodeIfPresent([String].self, forKey: .pgsLanguages) ?? pgsLanguages
        audioAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .audioAllLanguages) ?? audioAllLanguages
        srtAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .srtAllLanguages) ?? srtAllLanguages
        pgsAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .pgsAllLanguages) ?? pgsAllLanguages
        nearbySRT = try c.decodeIfPresent(Bool.self, forKey: .nearbySRT) ?? nearbySRT
        nearbySRTLanguages = try c.decodeIfPresent([String].self, forKey: .nearbySRTLanguages) ?? nearbySRTLanguages
        nearbySRTAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .nearbySRTAllLanguages) ?? nearbySRTAllLanguages
        showDonor = try c.decodeIfPresent(Bool.self, forKey: .showDonor) ?? showDonor
        chapters = try c.decodeIfPresent(HybridChapters.self, forKey: .chapters) ?? chapters
        attachments = try c.decodeIfPresent(HybridAttachments.self, forKey: .attachments) ?? attachments
        output = try c.decodeIfPresent(HybridOutput.self, forKey: .output) ?? output
        fix = try c.decodeIfPresent(FixDefaults.self, forKey: .fix)?.value ?? fix
        analysisDetection = try c.decodeIfPresent(Bool.self, forKey: .analysisDetection) ?? analysisDetection
        quickShiftSeconds = try c.decodeIfPresent(Int.self, forKey: .quickShiftSeconds) ?? quickShiftSeconds
        proresEncoder = try c.decodeIfPresent(ProResEncoder.self, forKey: .proresEncoder) ?? proresEncoder
        proresProfile = try c.decodeIfPresent(Int.self, forKey: .proresProfile)
    }
    public func validate() throws {
        guard (1...600).contains(quickShiftSeconds) else { throw DoviRemuxerError(localized("Quick shift sample must be between 1 and 600 seconds.")) }
        if let proresProfile, !ProResEncoder.profiles.indices.contains(proresProfile) {
            throw DoviRemuxerError(localized("Invalid ProRes profile."))
        }
        try fix.validate()
    }
    public func select(_ tracks: [Track], donor: Bool, skipCommentary: CommentaryRules = CommentaryRules()) -> [Track] {
        if donor { return tracks.map { var track = $0; track.selected = false; return track } }
        let nearbyLanguages = Set(nearbySRTLanguages.map(Language.canonical))
        return TrackSelection.apply(to: tracks, audioLanguages: audioLanguages, srtLanguages: srtLanguages, pgsLanguages: pgsLanguages,
            audioAllLanguages: audioAllLanguages, srtAllLanguages: srtAllLanguages, pgsAllLanguages: pgsAllLanguages, skipCommentary: skipCommentary).map { track in
            var value = track
            if track.isExternal { value.selected = nearbySRT && !skipCommentary.skips(track) && (nearbySRTAllLanguages || nearbyLanguages.contains(Language.canonical(track.language))) }
            return value
        }
    }
}
