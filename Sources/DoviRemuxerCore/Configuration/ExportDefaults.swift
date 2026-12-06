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
        kinds = try c.decodeIfPresent(Set<ExportKind>.self, forKey: .kinds) ?? kinds
        layers = try c.decodeIfPresent(Set<HEVCLayer>.self, forKey: .layers) ?? layers
        audioLanguages = try c.decodeIfPresent([String].self, forKey: .audioLanguages) ?? audioLanguages
        srtLanguages = try c.decodeIfPresent([String].self, forKey: .srtLanguages) ?? srtLanguages
        pgsLanguages = try c.decodeIfPresent([String].self, forKey: .pgsLanguages) ?? pgsLanguages
        audioAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .audioAllLanguages) ?? audioAllLanguages
        srtAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .srtAllLanguages) ?? srtAllLanguages
        pgsAllLanguages = try c.decodeIfPresent(Bool.self, forKey: .pgsAllLanguages) ?? pgsAllLanguages
        maximumY = try c.decodeIfPresent(Int.self, forKey: .maximumY) ?? maximumY
        automaticPictures = try c.decodeIfPresent(Bool.self, forKey: .automaticPictures) ?? automaticPictures
        pictureTimes = try c.decodeIfPresent(String.self, forKey: .pictureTimes) ?? pictureTimes
        toneMap = try c.decodeIfPresent(HDRToneMap.self, forKey: .toneMap) ?? toneMap
        fps = try c.decodeIfPresent(String.self, forKey: .fps) ?? fps
    }
    public func validate() throws {
        guard maximumY >= 0 else { throw DoviRemuxerError(localized("Topsubs Y threshold must not be negative.")) }
        _ = try MediaTime.fps(fps)
        if !automaticPictures {
            _ = try PictureTime.parse(pictureTimes)
        }
    }
}
