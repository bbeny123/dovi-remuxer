import Foundation

/// One snapshot is used by interactive previews, cached results and queued processing.
public struct L5DetectionSettings: Codable, Hashable, Sendable {
    public static let sampleCountRange = 2...12
    public static let edgeRefinementRange = 0...2
    public static let edgeThresholdRange = 1...100
    public static let brightRunRange = 2...128

    public var samples: Int
    public var threshold: Int
    public var pixelTolerance: Double
    public var hdrLuminance: Bool
    public var hdrThreshold: Double
    public var edgeRefinement: Int
    public var edgeThreshold: Int
    public var stableRefinement: Bool
    public var subBlackRefinement: Bool
    public var protectBrightDetails: Bool
    public var brightRun: Int
    public var brightThreshold: Int
    public var toneMap: HDRToneMap

    public init(samples: Int = 3, threshold: Int = 2, pixelTolerance: Double = 0.5,
                hdrLuminance: Bool = true, hdrThreshold: Double = 3.6, edgeRefinement: Int = 2,
                edgeThreshold: Int = 10, stableRefinement: Bool = true, subBlackRefinement: Bool = true,
                protectBrightDetails: Bool = true, brightRun: Int = 16, brightThreshold: Int = 5, toneMap: HDRToneMap = .reinhard) {
        self.samples = samples; self.threshold = threshold; self.pixelTolerance = pixelTolerance
        self.hdrLuminance = hdrLuminance; self.hdrThreshold = hdrThreshold; self.toneMap = toneMap
        self.edgeRefinement = edgeRefinement; self.edgeThreshold = edgeThreshold
        self.subBlackRefinement = subBlackRefinement
        self.stableRefinement = stableRefinement; self.protectBrightDetails = protectBrightDetails
        self.brightRun = brightRun; self.brightThreshold = brightThreshold
    }
    enum CodingKeys: String, CodingKey {
        case samples, threshold, pixelTolerance, hdrLuminance, hdrThreshold, edgeRefinement, edgeThreshold
        case stableRefinement, subBlackRefinement, protectBrightDetails, brightRun, brightThreshold, toneMap
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        samples = try c.decodeIfPresent(Int.self, forKey: .samples) ?? samples
        threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? threshold
        pixelTolerance = try c.decodeIfPresent(Double.self, forKey: .pixelTolerance) ?? pixelTolerance
        hdrLuminance = try c.decodeIfPresent(Bool.self, forKey: .hdrLuminance) ?? hdrLuminance
        hdrThreshold = try c.decodeIfPresent(Double.self, forKey: .hdrThreshold) ?? hdrThreshold
        edgeRefinement = try c.decodeIfPresent(Int.self, forKey: .edgeRefinement) ?? edgeRefinement
        edgeThreshold = try c.decodeIfPresent(Int.self, forKey: .edgeThreshold) ?? edgeThreshold
        subBlackRefinement = try c.decodeIfPresent(Bool.self, forKey: .subBlackRefinement) ?? subBlackRefinement
        stableRefinement = try c.decodeIfPresent(Bool.self, forKey: .stableRefinement) ?? stableRefinement
        protectBrightDetails = try c.decodeIfPresent(Bool.self, forKey: .protectBrightDetails) ?? protectBrightDetails
        brightRun = try c.decodeIfPresent(Int.self, forKey: .brightRun) ?? brightRun
        brightThreshold = try c.decodeIfPresent(Int.self, forKey: .brightThreshold) ?? brightThreshold
        toneMap = try c.decodeIfPresent(HDRToneMap.self, forKey: .toneMap) ?? toneMap
        try validate()
    }
    public func validate() throws {
        guard Self.sampleCountRange.contains(samples) else { throw DoviRemuxerError(localized("L5 sample count must be between 2 and 12.")) }
        guard (0...9).contains(threshold) else { throw DoviRemuxerError(localized("L5 black threshold must be between 0 and 9")) }
        guard hdrThreshold.isFinite, (0...9).contains(hdrThreshold), abs(hdrThreshold * 10 - (hdrThreshold * 10).rounded()) < 1e-8 else {
            throw DoviRemuxerError(localized("HDR black threshold must be between 0 and 9 in steps of 0.1"))
        }
        try L5Detection.validatePixelTolerance(pixelTolerance)
        guard Self.edgeRefinementRange.contains(edgeRefinement), Self.edgeThresholdRange.contains(edgeThreshold) else {
            throw DoviRemuxerError(localized("L5 edge refinement must be 0–2 pixels and its threshold 1–100%"))
        }
        guard Self.brightRunRange.contains(brightRun), Self.edgeThresholdRange.contains(brightThreshold) else {
            throw DoviRemuxerError(localized("L5 bright-detail protection requires 2–128 adjacent pixels and brightness 1–100%"))
        }
    }
}
