import Foundation

public struct RemuxDefaults: Codable, Equatable, Sendable {
    public var format = OutputFormat.auto
    public var audioLanguages: [String] = []
    public var srtLanguages: [String] = []
    public var pgsLanguages: [String] = []
    public var audioAllLanguages = false
    public var srtAllLanguages = false
    public var pgsAllLanguages = false
    public var autoSubtitles = true
    public var keepChapters = true
    public var keepAttachments = true
    public var rpu = RemuxRPUOptions()
    public var useDetectedL5 = true

    public init() {}
    enum CodingKeys: String, CodingKey {
        case format, autoSubtitles = "nearby_srt", keepChapters = "keep_chapters", keepAttachments = "keep_attachments"
        case rpu, useDetectedL5 = "l5_detection"
        case audioAllLanguages = "audio_all_languages", srtAllLanguages = "srt_all_languages", pgsAllLanguages = "pgs_all_languages"
        case audioLanguages = "audio_languages", srtLanguages = "srt_languages", pgsLanguages = "pgs_languages"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.read(&format, .format)
        try c.read(&audioLanguages, .audioLanguages)
        try c.read(&srtLanguages, .srtLanguages)
        try c.read(&pgsLanguages, .pgsLanguages)
        try c.read(&audioAllLanguages, .audioAllLanguages)
        try c.read(&srtAllLanguages, .srtAllLanguages)
        try c.read(&pgsAllLanguages, .pgsAllLanguages)
        try c.read(&autoSubtitles, .autoSubtitles)
        try c.read(&keepChapters, .keepChapters)
        try c.read(&keepAttachments, .keepAttachments)
        try c.read(&rpu, .rpu)
        rpu.offset = nil
        try c.read(&useDetectedL5, .useDetectedL5)
    }
    public func validate() throws {
        guard rpu.l5 != .file, rpu.l5File == nil else {
            throw DoviRemuxerError(localized("L5 JSON is a per-source setting. Choose Keep, Constant or Detection for the default rule."))
        }
        guard !useDetectedL5 || rpu.l5 == .keep else {
            throw DoviRemuxerError(localized("Choose either Constant or Detection for the default L5 rule."))
        }
        if rpu.l5 == .constant { try rpu.area.validate() }
    }
}
