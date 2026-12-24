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
    public var firstCut = true
    public var edgeCuts = true
    public var lastCut = true
    public var saveRPU = true
    public init() {}
    enum CodingKeys: String, CodingKey {
        case enabled, offset, l5, area, l5File = "l5_file", fixL6 = "fix_l6", firstCut = "first_cut", edgeCuts = "edge_cuts", lastCut = "last_cut", saveRPU = "save_rpu"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.read(&enabled, .enabled)
        offset = try c.decodeIfPresent(Int.self, forKey: .offset)
        try c.read(&l5, .l5)
        area = try c.decodeIfPresent(ActiveArea.Defaults.self, forKey: .area)?.value ?? area
        l5File = try c.decodeIfPresent(URL.self, forKey: .l5File)
        try c.read(&fixL6, .fixL6)
        try c.read(&firstCut, .firstCut)
        try c.read(&edgeCuts, .edgeCuts)
        try c.read(&lastCut, .lastCut)
        try c.read(&saveRPU, .saveRPU)
    }
    public var active: Bool { enabled && ((offset ?? 0) != 0 || l5 != .keep || fixL6 || firstCut || edgeCuts || lastCut) }
    public func applies(to track: Track) -> Bool {
        active && track.codec == "hevc" && track.dualTrackDV7 == nil && (track.dvProfile != nil || track.dvUncertain)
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
