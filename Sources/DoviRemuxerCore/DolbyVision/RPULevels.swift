import Foundation

public struct L6Metadata: Codable, Equatable, Sendable {
    public var min_display_mastering_luminance: Int
    public var max_display_mastering_luminance: Int
    public var max_content_light_level: Int
    public var max_frame_average_light_level: Int
    public init(minimum: Int, maximum: Int, cll: Int, fall: Int) {
        min_display_mastering_luminance = minimum; max_display_mastering_luminance = maximum
        max_content_light_level = cll; max_frame_average_light_level = fall
    }
    public var complete: Bool { min_display_mastering_luminance > 0 && max_display_mastering_luminance > 0 && max_content_light_level > 0 && max_frame_average_light_level > 0 }
    public var text: String { "MaxCLL \(max_content_light_level) · MaxFALL \(max_frame_average_light_level)" }
    public func validate() throws {
        guard [min_display_mastering_luminance, max_display_mastering_luminance, max_content_light_level, max_frame_average_light_level].allSatisfy({ (0...65535).contains($0) }) else { throw DoviRemuxerError(localized("L6 values must be between 0 and 65535.")) }
    }
    public func compatible(with other: Self) -> Bool {
        (min_display_mastering_luminance == 0 || other.min_display_mastering_luminance == 0 || min_display_mastering_luminance == other.min_display_mastering_luminance)
            && (max_display_mastering_luminance == 0 || other.max_display_mastering_luminance == 0 || max_display_mastering_luminance == other.max_display_mastering_luminance)
    }
    public func safeMastering() -> Self {
        var value = self
        if value.max_display_mastering_luminance == 0 { value.max_display_mastering_luminance = value.min_display_mastering_luminance == 50 ? 4000 : 1000 }
        if value.min_display_mastering_luminance == 0 { value.min_display_mastering_luminance = value.max_display_mastering_luminance == 4000 ? 50 : 1 }
        return value
    }
}

public struct RPUL6: Sendable {
    public let value: L6Metadata
    public let variable: Bool
    public let isEmpty: Bool
    public let hasZeroContentLight: Bool
    public init(values: [L6Metadata]) throws {
        var result = L6Metadata(minimum: 0, maximum: 0, cll: 0, fall: 0), variable = false, zero = false
        for value in values {
            try value.validate()
            zero = zero || value.max_content_light_level == 0 || value.max_frame_average_light_level == 0
            variable = variable || value != values.first
            let coherent = result.fillingMissing(from: value)
            result.min_display_mastering_luminance = coherent.min_display_mastering_luminance
            result.max_display_mastering_luminance = coherent.max_display_mastering_luminance
            result.max_content_light_level = max(result.max_content_light_level, value.max_content_light_level)
            result.max_frame_average_light_level = max(result.max_frame_average_light_level, value.max_frame_average_light_level)
        }
        value = result; self.variable = variable; isEmpty = values.isEmpty
        hasZeroContentLight = zero
    }

    public init(summary: RPUSummary) throws {
        // info -s lists every distinct L6 tuple, in first-occurrence order.
        let lines = summary.text.components(separatedBy: .newlines)
        guard let index = lines.firstIndex(where: { $0.hasPrefix("L6 metadata") }) else {
            try self.init(values: []); return
        }
        let header = lines[index]
        let entries = header.hasPrefix("L6 metadata: ")
            ? [String(header.dropFirst("L6 metadata: ".count))]
            : Array(lines.dropFirst(index + 1).prefix { $0.hasPrefix("Mastering display:") })
        guard !entries.isEmpty else { throw DoviRemuxerError(localized("Invalid L6 summary from dovi_tool.")) }
        let values = try entries.map { line in
            guard let match = line.wholeMatch(of: #/Mastering display: ([0-9]+\.[0-9]{4})/([0-9]+) nits\. MaxCLL: ([0-9]+) nits, MaxFALL: ([0-9]+) nits/#),
                  let minimum = Double(match.1), minimum <= 6.5535,
                  let maximum = Int(match.2), let cll = Int(match.3), let fall = Int(match.4) else {
                throw DoviRemuxerError(localized("Invalid L6 summary from dovi_tool."))
            }
            return L6Metadata(minimum: Int((minimum * 10000).rounded()), maximum: maximum, cll: cll, fall: fall)
        }
        try self.init(values: values)
    }
}

extension RPUService {
    public func level6(_ rpu: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> RPUL6 {
        try RPUL6(summary: summary(rpu, runner: runner, log: log))
    }
    public func activeAreaIfPresent(_ rpu: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> L5Configuration? {
        try activeAreaIfPresent(rpu, alongside: [], runner: runner, log: log)
    }

    func activeAreaIfPresent(_ rpu: URL, alongside exports: [RPUExport], runner: ToolRunner, log: @escaping LogSink) throws -> L5Configuration? {
        // The summary reflects all L5 presets; an absent level must not hide an invalid JSON/tool failure.
        let summary = try summary(rpu, runner: runner, log: log)
        guard summary.hasL5 else { return nil }
        return try activeArea(rpu, alongside: exports, runner: runner, log: log)
    }
}
