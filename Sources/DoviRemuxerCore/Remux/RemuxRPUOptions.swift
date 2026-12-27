import Foundation

public enum RemuxL5Mode: String, CaseIterable, Codable, Hashable, Sendable {
    case keep, constant, file
    public var title: String {
        switch self {
        case .keep: localized("Keep")
        case .constant: localized("Constant")
        case .file: localized("JSON file")
        }
    }
}

/// Which Profile 7 enhancement layers may be dropped to write Profile 8.1.
public enum P7Conversion: String, CaseIterable, Codable, Hashable, Sendable {
    case off, mel, all
    public var title: String {
        switch self {
        case .off: localized("Off")
        case .mel: localized("MEL only")
        case .all: localized("MEL and FEL")
        }
    }
    /// An unknown layer converts only when every layer may be dropped.
    public func converts(profile: Int?, layer: String?) -> Bool { profile == 7 && (self == .all || self == .mel && layer == "MEL") }
    public func converts(_ video: Track?) -> Bool { converts(profile: video?.dvProfile, layer: video?.enhancementLayer) }
    /// An unknown profile or layer is settled by the RPU at Run.
    func mayConvert(_ video: Track) -> Bool {
        self != .off && (video.dvProfile ?? 7) == 7 && (video.enhancementLayer == nil || converts(video))
    }
}

public struct RemuxRPUOptions: Hashable, Codable, Sendable {
    public var enabled = false
    public var offset: Int?
    package var offsetText: String {
        guard let offset, offset != 0 else { return "" }
        return offset > 0 ? "+\(offset)" : String(offset)
    }
    package var offsetDescription: String { localized("RPU offset: \(offsetText) frames") }
    public var l5: RemuxL5Mode = .keep
    public var area = ActiveArea()
    public var l5File: URL?
    public var fixL6 = true
    public var convertP7 = P7Conversion.off
    public var firstCut = true
    public var edgeCuts = true
    public var lastCut = true
    public var saveRPU = true
    public init() {}
    enum CodingKeys: String, CodingKey {
        case enabled, offset, l5, area, l5File = "l5_file", fixL6 = "fix_l6", convertP7 = "convert_p7", firstCut = "first_cut", edgeCuts = "edge_cuts", lastCut = "last_cut", saveRPU = "save_rpu"
    }
    private var fixes: Bool { (offset ?? 0) != 0 || l5 != .keep || fixL6 || firstCut || edgeCuts || lastCut }
    public var active: Bool { enabled && (fixes || convertP7 != .off) }
    public func applies(to track: Track) -> Bool {
        enabled && track.codec == "hevc" && track.dualTrackDV7 == nil && (track.dvProfile != nil || track.dvUncertain)
            && (fixes || convertP7.mayConvert(track))
    }
    /// Whether the known metadata already guarantees Profile 8.1 output.
    public func converts(_ track: Track) -> Bool {
        applies(to: track) && convertP7.converts(track)
    }
    public func validate(width: Int? = nil, height: Int? = nil) throws {
        guard active else { return }
        if l5 == .constant { try area.validate(width: width, height: height) }
        if l5 == .file {
            guard let l5File else { throw DoviRemuxerError(localized("Choose an L5 JSON file.")) }
            _ = try L5Configuration.read(l5File, width: width, height: height)
        }
    }
}
