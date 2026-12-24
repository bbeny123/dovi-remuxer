import Foundation

public struct ExportDefaults: Codable, Equatable, Sendable {
    public var kinds: Set<ExportKind> = [.rpu]
    public var layers: Set<HEVCLayer> = [.combined]
    public var audioLanguages: [String] = []
    public var srtLanguages: [String] = []
    public var pgsLanguages: [String] = []
    public var audioAllLanguages = false
    public var srtAllLanguages = false
    public var pgsAllLanguages = false
    public var maximumY = 600
    public var automaticPictures = true
    public var pictureTimes = ""
    public var toneMap = HDRToneMap.reinhard
    public var fps = ""

    public init() {}
    enum CodingKeys: String, CodingKey {
        case kinds, layers, fps
        case audioLanguages = "audio_languages", srtLanguages = "srt_languages", pgsLanguages = "pgs_languages"
        case audioAllLanguages = "audio_all_languages", srtAllLanguages = "srt_all_languages", pgsAllLanguages = "pgs_all_languages"
        case maximumY = "maximum_y", automaticPictures = "automatic_pictures", pictureTimes = "picture_times"
        case toneMap = "tone_map"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.read(&kinds, .kinds)
        try c.read(&layers, .layers)
        try c.read(&audioLanguages, .audioLanguages)
        try c.read(&srtLanguages, .srtLanguages)
        try c.read(&pgsLanguages, .pgsLanguages)
        try c.read(&audioAllLanguages, .audioAllLanguages)
        try c.read(&srtAllLanguages, .srtAllLanguages)
        try c.read(&pgsAllLanguages, .pgsAllLanguages)
        try c.read(&maximumY, .maximumY)
        try c.read(&automaticPictures, .automaticPictures)
        try c.read(&pictureTimes, .pictureTimes)
        try c.read(&toneMap, .toneMap)
        try c.read(&fps, .fps)
    }
    public func validate() throws {
        guard maximumY >= 0 else { throw DoviRemuxerError(localized("Topsubs Y threshold must not be negative.")) }
        _ = try MediaTime.fps(fps)
        if !automaticPictures {
            _ = try PictureTime.parse(pictureTimes)
        }
    }
}
