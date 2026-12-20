import Foundation
import Synchronization

public struct L5Configuration: Codable, Sendable {
    private static let files = Mutex(LRUCache<FileStamp, Result<Self, Error>>(capacity: 16))
    public struct Preset: Codable, Sendable {
        public let id: Int
        public let top: Int, bottom: Int, left: Int, right: Int
        public var area: ActiveArea { ActiveArea(top: top, bottom: bottom, left: left, right: right) }
        public init(id: Int, area: ActiveArea) { self.id = id; top = area.top; bottom = area.bottom; left = area.left; right = area.right }
    }
    public struct Segment: Equatable, Sendable { public let frames: ClosedRange<Int>; public let area: ActiveArea }
    public let presets: [Preset]
    public let edits: [String: Int]
    public init(area: ActiveArea) { presets = [Preset(id: 0, area: area)]; edits = ["all": 0] }
    private init(presets: [Preset], edits: [String: Int]) { self.presets = presets; self.edits = edits }
    private enum CodingKeys: String, CodingKey { case presets, edits }
    public init(from decoder: Decoder) throws {
        enum RootKeys: String, CodingKey { case active_area }
        let root = try decoder.container(keyedBy: RootKeys.self)
        let values = try root.contains(.active_area)
            ? root.nestedContainer(keyedBy: CodingKeys.self, forKey: .active_area)
            : decoder.container(keyedBy: CodingKeys.self)
        presets = try values.decode([Preset].self, forKey: .presets)
        edits = try values.decode([String: Int].self, forKey: .edits)
    }
    public init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
        try validate()
    }
    public static func read(_ file: URL, width: Int? = nil, height: Int? = nil) throws -> Self {
        let stamp = try FileStamp(file)
        let result: Result<Self, Error>
        if let cached = files.withLock({ $0[stamp] }) {
            result = cached
        } else {
            let data = try Data(contentsOf: file)
            guard try FileStamp(file) == stamp else {
                throw DoviRemuxerError(localized("File changed while reading metadata: \(file.path)"))
            }
            result = Result { try Self(data: data) }
            files.withLock { $0[stamp] = result }
        }
        let value = try result.get()
        if width != nil || height != nil { try value.validateMargins(width: width, height: height) }
        return value
    }
    public func data() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
    public var rangeDescription: String { rangeDescriptions.full }
    public var rangeDescriptions: (full: String, compact: String) {
        let referenced = Set(edits.values)
        let used = presets.filter { referenced.contains($0.id) }
        func range(_ values: [Int]) -> String {
            guard let first = values.min(), let last = values.max() else { return "—" }
            return first == last ? String(first) : "\(first)–\(last)"
        }
        let top = range(used.map(\.top)), bottom = range(used.map(\.bottom))
        let left = range(used.map(\.left)), right = range(used.map(\.right))
        return (localized("Top \(top) · Bottom \(bottom) · Left \(left) · Right \(right)"),
                localized("T \(top) · B \(bottom) · L \(left) · R \(right)"))
    }
    public func validate(width: Int? = nil, height: Int? = nil) throws {
        _ = try validatedRanges(width: width, height: height)
    }
    private func validatedRanges(width: Int? = nil, height: Int? = nil) throws -> [(frames: ClosedRange<Int>, preset: Int)] {
        let presetIDs = Set(presets.map(\.id))
        guard !presets.isEmpty, !edits.isEmpty, presetIDs.count == presets.count,
              presetIDs.allSatisfy({ (0...65535).contains($0) }), edits.values.allSatisfy(presetIDs.contains) else {
            throw DoviRemuxerError(localized("L5 has a missing/duplicate preset or an invalid reference."))
        }
        try validateMargins(width: width, height: height)
        let ranges = try edits.compactMap { key, id -> (frames: ClosedRange<Int>, preset: Int)? in
            guard key != "all" else { return nil }
            let parts = key.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let first = Int(parts[0]), let last = Int(parts.last!),
                  first >= 0, last >= first, last < Int.max / 4 else { throw DoviRemuxerError(localized("Invalid L5 range: \(key)")) }
            return (first...last, id)
        }.sorted { $0.frames.lowerBound < $1.frames.lowerBound }
        guard zip(ranges, ranges.dropFirst()).allSatisfy({ $0.frames.upperBound < $1.frames.lowerBound }) else {
            throw DoviRemuxerError(localized("Variable L5 ranges overlap."))
        }
        return ranges
    }
    private func validateMargins(width: Int?, height: Int?) throws {
        for preset in presets { try preset.area.validate(width: width, height: height) }
    }
    public func segments(frames count: Int) throws -> [Segment] {
        let ranges = try validatedRanges()
        guard count > 0, count < Int.max / 4 else { throw DoviRemuxerError(localized("Invalid L5 frame count.")) }
        let areas = Dictionary(uniqueKeysWithValues: presets.map { ($0.id, $0.area) })
        let boundaries = Set([0, count] + ranges.flatMap { [min(count, $0.frames.lowerBound), min(count, $0.frames.upperBound + 1)] }).sorted()
        var result: [Segment] = [], rangeIndex = 0
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            while rangeIndex < ranges.count, ranges[rangeIndex].frames.upperBound < start { rangeIndex += 1 }
            let matched = rangeIndex < ranges.count && ranges[rangeIndex].frames.contains(start) ? ranges[rangeIndex].preset : nil
            guard let id = matched ?? edits["all"], let area = areas[id] else {
                throw DoviRemuxerError(localized("L5 does not cover frame \(start). Add a range or an ‘all’ preset."))
            }
            if let last = result.last, last.area == area {
                result[result.count - 1] = Segment(frames: last.frames.lowerBound...(end - 1), area: area)
            } else { result.append(Segment(frames: start...(end - 1), area: area)) }
        }
        return result
    }
    static func editorData(for segments: [Segment]) throws -> Data {
        try Self(segments: segments).data()
    }

    // Mirror RPU synchronization for the preview without writing a temporary RPU.
    func aligned(sourceFrames: Int, frames: Int, shift: Int) throws -> Self {
        guard sourceFrames != frames || shift != 0 else { return self }
        let common = try SceneCuts.commonRange(baseFrames: frames, donorFrames: sourceFrames, shift: shift, trim: 0)
        let mapped = try segments(frames: sourceFrames).compactMap { segment -> Segment? in
            let start = segment.frames.lowerBound - shift, end = segment.frames.upperBound - shift
            guard start <= common.upperBound, end >= common.lowerBound else { return nil }
            let lower = start <= common.lowerBound ? 0 : start
            let upper = end >= common.upperBound ? frames - 1 : end
            return Segment(frames: lower...upper, area: segment.area)
        }
        return Self(segments: mapped)
    }

    private init(segments: [Segment]) {
        if segments.count == 1 { self.init(area: segments[0].area); return }
        var ids: [ActiveArea: Int] = [:], presets: [Preset] = [], edits: [String: Int] = [:]
        for segment in segments {
            let id = ids[segment.area] ?? presets.count
            if id == presets.count {
                ids[segment.area] = id
                presets.append(Preset(id: id, area: segment.area))
            }
            edits["\(segment.frames.lowerBound)-\(segment.frames.upperBound)"] = id
        }
        self.init(presets: presets, edits: edits)
    }
    public static var example: Self {
        try! Self(data: Data(#"{"presets":[{"id":0,"top":276,"bottom":276,"left":0,"right":0},{"id":1,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0,"1000-1999":1}}"#.utf8))
    }
}

extension RPUService {
    func alignedArea(_ url: URL?, frames: Int, shift: Int = 0, runner: ToolRunner, log: @escaping LogSink) throws -> L5Configuration? {
        guard let url, let value = try activeAreaIfPresent(url, runner: runner, log: log) else { return nil }
        let count = try summary(url, runner: runner, log: log).frames
        return try value.aligned(sourceFrames: count, frames: frames, shift: shift)
    }

    public func activeArea(_ rpu: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> L5Configuration {
        try activeArea(rpu, alongside: [], runner: runner, log: log)
    }

    func activeArea(_ rpu: URL, alongside exports: [RPUExport], runner: ToolRunner, log: @escaping LogSink) throws -> L5Configuration {
        try readExport(rpu, type: .l5, alongside: exports, runner: runner, log: log) { try L5Configuration(data: Data(contentsOf: $0)) }
    }
}
