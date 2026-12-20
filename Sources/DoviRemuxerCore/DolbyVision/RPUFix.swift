import Foundation

public enum L5Mode: String, CaseIterable, Sendable, Codable {
    case detection = "Detection", auto = "Auto", keep = "Keep", base = "From base", donor = "From donor", manual = "Constant", file = "JSON file"
    public var title: String {
        switch self {
        case .detection: localized("Detection")
        case .auto: localized("Auto")
        case .keep: localized("Keep")
        case .base: localized("Base")
        case .donor: localized("Donor")
        case .manual: localized("Constant")
        case .file: localized("Variable")
        }
    }
}
public enum L6Mode: String, CaseIterable, Sendable, Codable {
    case auto = "Auto", base = "From base", donor = "From donor", constant = "Constant"
    public var title: String {
        switch self {
        case .auto: localized("Auto")
        case .base: localized("Base")
        case .donor: localized("Donor")
        case .constant: localized("Constant")
        }
    }
}
public struct RPUFixOptions: Sendable, Codable, Equatable {
    public var l5Mode: L5Mode
    public var area = ActiveArea()
    public var detectionArea: ActiveArea?
    public var detectionWarning = false
    public var detection = L5DetectionSettings()
    public var l5File: URL?
    public var fixL6 = true
    public var l6Mode = L6Mode.auto
    public var l6 = L6Metadata(minimum: 1, maximum: 1000, cll: 1000, fall: 400)
    public var firstCut = true
    public var edgeCuts = true
    public var lastCut = true
    public var addCuts = ""
    public var clearCuts = ""
    public var editorFile: URL?
    public init(l5Mode: L5Mode = .auto) { self.l5Mode = l5Mode }
    enum CodingKeys: String, CodingKey {
        case l5Mode = "l5_mode"
        case area = "area"
        case detectionArea = "detection_area"
        case detectionWarning = "detection_warning"
        case detection
        case l5File = "l5_file"
        case fixL6 = "fix_l6"
        case l6Mode = "l6_mode"
        case l6 = "l6"
        case firstCut = "first_cut"
        case edgeCuts = "edge_cuts"
        case lastCut = "last_cut"
        case addCuts = "add_cuts"
        case clearCuts = "clear_cuts"
        case editorFile = "editor_file"
    }
    public init(from decoder: Decoder) throws {
        try self.init(from: decoder, defaultL5Mode: .auto)
    }
    init(from decoder: Decoder, defaultL5Mode: L5Mode) throws {
        self.init(l5Mode: defaultL5Mode)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        l5Mode = try c.decodeIfPresent(L5Mode.self, forKey: .l5Mode) ?? l5Mode
        area = try c.decodeIfPresent(ActiveArea.Defaults.self, forKey: .area)?.value ?? area
        detectionArea = try c.decodeIfPresent(ActiveArea.self, forKey: .detectionArea)
        detectionWarning = try c.decodeIfPresent(Bool.self, forKey: .detectionWarning) ?? detectionWarning
        detection = try c.decodeIfPresent(L5DetectionSettings.self, forKey: .detection) ?? detection
        l5File = try c.decodeIfPresent(URL.self, forKey: .l5File)
        fixL6 = try c.decodeIfPresent(Bool.self, forKey: .fixL6) ?? fixL6
        l6Mode = try c.decodeIfPresent(L6Mode.self, forKey: .l6Mode) ?? l6Mode
        if c.contains(.l6), try !c.decodeNil(forKey: .l6) {
            enum L6Keys: String, CodingKey {
                case minimum = "min_display_mastering_luminance", maximum = "max_display_mastering_luminance"
                case cll = "max_content_light_level", fall = "max_frame_average_light_level"
            }
            let values = try c.nestedContainer(keyedBy: L6Keys.self, forKey: .l6)
            if values.contains(.minimum) {
                l6.min_display_mastering_luminance = try values.decode(Int.self, forKey: .minimum)
            }
            if values.contains(.maximum) {
                l6.max_display_mastering_luminance = try values.decode(Int.self, forKey: .maximum)
            }
            if values.contains(.cll) { l6.max_content_light_level = try values.decode(Int.self, forKey: .cll) }
            if values.contains(.fall) { l6.max_frame_average_light_level = try values.decode(Int.self, forKey: .fall) }
        }
        firstCut = try c.decodeIfPresent(Bool.self, forKey: .firstCut) ?? firstCut
        edgeCuts = try c.decodeIfPresent(Bool.self, forKey: .edgeCuts) ?? edgeCuts
        lastCut = try c.decodeIfPresent(Bool.self, forKey: .lastCut) ?? lastCut
        addCuts = try c.decodeIfPresent(String.self, forKey: .addCuts) ?? addCuts
        clearCuts = try c.decodeIfPresent(String.self, forKey: .clearCuts) ?? clearCuts
        editorFile = try c.decodeIfPresent(URL.self, forKey: .editorFile)
    }
    public static var example: Data { Data(#"{"active_area":{"presets":[{"id":0,"top":276,"bottom":276,"left":0,"right":0}],"edits":{"all":0}},"level6":{"min_display_mastering_luminance":1,"max_display_mastering_luminance":1000,"max_content_light_level":1000,"max_frame_average_light_level":400},"scene_cuts":{"0-0":true}}"#.utf8) }
    public func validate() throws {
        if let editorFile { try EditorJSON.validate(editorFile) }
        try detection.validate()
        if l5Mode == .manual { try area.validate() }
        if l5Mode == .detection, let detectionArea { try detectionArea.validate() }
        if l5Mode == .file, l5File == nil { throw DoviRemuxerError(localized("Choose an L5 JSON file.")) }
        if fixL6, l6Mode == .constant { try l6.validate() }
        let clear = try Self.ranges(clearCuts), added = try Self.additions(addCuts)
        guard !added.contains(where: { frame in clear.contains { $0.contains(frame) } }) else {
            throw DoviRemuxerError(localized("A scene cut cannot be both added and cleared."))
        }
    }
    public static func additions(_ text: String) throws -> [Int] {
        try text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { token in
            guard let frame = Int(token), frame >= 0, frame < Int.max / 4 else {
                throw DoviRemuxerError(localized("Invalid scene cut frame: \(token)."))
            }
            return frame
        }
    }
    public func validate(frames: Int) throws {
        try validate()
        guard try Self.ranges(clearCuts).allSatisfy({ $0.upperBound < frames }) else { throw DoviRemuxerError(localized("Scene cut range exceeds output RPU.")) }
        let added = try Self.additions(addCuts)
        guard added.allSatisfy({ $0 < frames }) else { throw DoviRemuxerError(localized("Added scene cut exceeds output RPU.")) }
        guard !lastCut || !added.contains(frames - 1) else { throw DoviRemuxerError(localized("The last scene cut cannot be both added and removed.")) }
    }
    public static func ranges(_ text: String) throws -> [ClosedRange<Int>] {
        try text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { token in
            let parts = token.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let first = Int(parts[0]), let last = Int(parts.last!), first >= 0, last >= first, last < Int.max / 4 else { throw DoviRemuxerError(localized("Invalid scene cut range: \(token).")) }
            return first...last
        }
    }
    var needsCuts: Bool { firstCut || edgeCuts || lastCut || !clearCuts.isEmpty || !addCuts.isEmpty }

    public func cutEdits(_ cuts: SceneCuts, frames: Int, includeConsecutiveEndCuts: Bool = true) throws -> [String: Bool] {
        let original = Set(cuts.frames)
        var updated = original
        let values = cuts.frames.filter { $0 < frames }
        if edgeCuts, !values.isEmpty {
            func clearMiddle(_ run: [Int]) { updated.subtract(run.dropFirst().dropLast()) }
            var start: [Int] = []
            for value in values { if let last = start.last, value != last + 1 { break }; start.append(value) }
            if firstCut, start.first == 1 { start.insert(0, at: 0) }
            if start.first == 0 { clearMiddle(start) }
            if includeConsecutiveEndCuts {
                var end: [Int] = []
                for value in values.reversed() { if let last = end.last, value != last - 1 { break }; end.append(value) }
                if end.first == frames - 1 { clearMiddle(end.reversed()) }
            }
        }
        if firstCut { updated.insert(0) }
        let clear = try Self.ranges(clearCuts)
        if !clear.isEmpty { updated = updated.filter { frame in !clear.contains { $0.contains(frame) } } }
        if lastCut { updated.remove(frames - 1) }
        updated.formUnion(try Self.additions(addCuts))
        // Resolve precedence before editing; each changed frame has exactly one final flag.
        var flags = Dictionary(uniqueKeysWithValues: original.subtracting(updated).map { ("\($0)-\($0)", false) })
        for frame in updated.subtracting(original) { flags["\(frame)-\(frame)"] = true }
        return flags
    }
}

public struct RPUFixed: Sendable {
    let file: FileStamp
    public var rpu: URL { URL(fileURLWithPath: file.path) }
    public let l5: L5Configuration?
    public let l5Source: String
    public let l5Warning: Bool
    public let l6: L6Metadata?
    public let l6Source: String
    public let l6Warning: Bool
    public let variableL6: Bool
}

extension RPUService {
    struct FixEdits {
        var l5: [L5Configuration.Segment]?
        var l6: L6Metadata?
        var cuts: [String: Bool] = [:]
        var isEmpty: Bool { l5 == nil && l6 == nil && cuts.isEmpty }

        func data() throws -> Data {
            var json: [String: Any] = [:]
            if let l5 { json["active_area"] = try JSONSerialization.jsonObject(with: L5Configuration.editorData(for: l5)) }
            if let l6 { json["level6"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(l6)) }
            if !cuts.isEmpty { json["scene_cuts"] = cuts }
            return try JSONSerialization.data(withJSONObject: json)
        }
    }

    func fixEdits(_ output: URL, frames count: Int, options: RPUFixOptions, includeConsecutiveEndCuts: Bool,
                  l5Segments: [L5Configuration.Segment]?, l6: L6Metadata?, runner: ToolRunner, log: @escaping LogSink) throws -> FixEdits {
        var edits = FixEdits()
        if let l5Segments {
            let existing = try activeAreaIfPresent(output, alongside: options.needsCuts ? [.cuts] : [], runner: runner, log: log)
            if try existing?.segments(frames: count) != l5Segments { edits.l5 = l5Segments }
        }
        if let l6 {
            let existing = try level6(output, runner: runner, log: log)
            if existing.isEmpty || existing.variable || existing.value != l6 { edits.l6 = l6 }
        }
        if options.needsCuts {
            edits.cuts = try options.cutEdits(cuts(output, runner: runner, log: log), frames: count, includeConsecutiveEndCuts: includeConsecutiveEndCuts)
        }
        return edits
    }

    public func fixed(_ prepared: URL, base: URL?, donor: URL?, baseVideo: URL? = nil, donorVideo: URL? = nil, outputDirectory: URL? = nil, options: RPUFixOptions,
                      allowExtraction: Bool = true, includeConsecutiveEndCuts: Bool = true,
                      donorL5: L5Configuration? = nil, donorL6Shift: Int? = nil, resolvedL5: L5Resolution? = nil,
                      runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> RPUFixed {
        try options.validate()
        var produced = try FileStamp(prepared)
        var output: URL { URL(fileURLWithPath: produced.path) }
        func checkOutput() throws {
            guard try FileStamp(output) == produced else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
        }
        func apply(_ json: Data) throws {
            try checkOutput()
            let edited = try editedFile(output, json: json, runner: runner, log: log)
            try checkOutput()
            produced = edited
        }
        if let file = options.editorFile { try apply(Data(contentsOf: file)) }
        let count = try summary(output, runner: runner, log: log).frames
        try options.validate(frames: count)
        // Share one RPU parse for the metadata needed from each actual source.
        var exports: [URL: Set<RPUExport>] = [:]
        let needsBaseL5 = resolvedL5 == nil && [.auto, .base].contains(options.l5Mode)
        if needsBaseL5, let base { exports[base, default: []].insert(.l5) }
        if resolvedL5 == nil, options.l5Mode == .donor, donorL5 == nil, let donor { exports[donor, default: []].insert(.l5) }
        if options.l5Mode != .keep { exports[output, default: []].insert(.l5) }
        if options.needsCuts { exports[output, default: []].insert(.cuts) }
        for source in exports.keys.sorted(by: { $0.path < $1.path }) {
            var types = exports[source]!
            if types.contains(.l5), try !summary(source, runner: runner, log: log).hasL5 { types.remove(.l5) }
            _ = try exportMetadata(source, types: Array(types), runner: runner, log: log)
        }
        func from(_ url: URL?) throws -> L5Configuration? { try url.map { try activeAreaIfPresent($0, runner: runner, log: log) } ?? nil }
        let baseL5 = try needsBaseL5 ? from(base) : nil
        let needsDonorL5 = options.l5Mode == .donor || options.l5Mode == .auto && baseL5?.hasNonzeroArea != true
        let l5Resolution = try resolvedL5 ?? resolveL5(base: baseL5, donor: needsDonorL5 ? donorL5 ?? from(donor) : nil,
                                                     video: baseVideo, options: options, runner: runner, log: log)

        let l5Segments = try l5Resolution.configuration?.segments(frames: count)
        if let l5 = l5Resolution.configuration {
            if let baseVideo {
                let video = try videoDetails(baseVideo, runner: runner, log: log)
                try l5.validate(width: video.width, height: video.height)
            }
        }
        let l6Resolution: L6Resolution?
        if options.fixL6 {
            l6Resolution = try resolveL6(output, base: base, donor: donor, baseVideo: baseVideo, donorVideo: donorVideo,
                                        outputDirectory: outputDirectory, options: options, allowExtraction: allowExtraction,
                                        donorShift: donorL6Shift, frames: count, runner: runner, log: log)
        } else { l6Resolution = nil }

        let edits = try fixEdits(output, frames: count, options: options, includeConsecutiveEndCuts: includeConsecutiveEndCuts,
                                l5Segments: l5Segments, l6: l6Resolution?.value, runner: runner, log: log)
        if !edits.isEmpty { try apply(edits.data()) }
        try checkOutput()
        return RPUFixed(file: produced, l5: l5Resolution.configuration, l5Source: l5Resolution.source, l5Warning: l5Resolution.warning != nil,
                        l6: l6Resolution?.value, l6Source: l6Resolution?.source ?? localized("Keep"),
                        l6Warning: l6Resolution?.review ?? false, variableL6: l6Resolution?.variable ?? false)
    }
}
