import Foundation

public enum ExportKind: String, CaseIterable, Codable, Sendable {
    case hevc = "HEVC", rpu = "RPU", l5 = "L5 JSON"
    case srt = "SRT", topsubs = "Topsubs", png = "PNG", mp3 = "MP3", cuts = "Cuts TXT", edl = "Cuts EDL"
    public var supportsSample: Bool { [.hevc, .rpu, .topsubs, .mp3].contains(self) }
    public func accepts(_ track: Track) -> Bool {
        switch self {
        case .mp3: track.kind == .audio
        case .srt: track.kind == .subtitles && ["subrip", "mov_text"].contains(track.codec)
        case .topsubs: track.kind == .subtitles && track.codec == "hdmv_pgs_subtitle"
        default: false
        }
    }

    public var title: String {
        switch self {
        case .hevc: localized("HEVC")
        case .rpu: localized("RPU")
        case .l5: localized("L5 JSON")
        case .srt: localized("SRT")
        case .topsubs: localized("Topsubs")
        case .png: localized("PNG")
        case .mp3: localized("MP3")
        case .cuts: localized("Cuts TXT")
        case .edl: localized("Cuts EDL")
        }
    }
}
public enum TopsubsOutput: String, Codable, Sendable {
    case images, imagesAndSUP = "images_sup", sup
}
public enum HEVCLayer: String, CaseIterable, Codable, Sendable {
    case combined = "Full HEVC", base = "BL", enhancement = "EL"
    public var title: String {
        switch self {
        case .combined: localized("Full HEVC")
        case .base: localized("BL")
        case .enhancement: localized("EL")
        }
    }
    var fileSuffix: String {
        switch self {
        case .combined: "hevc"
        case .base: "BL.hevc"
        case .enhancement: "EL.hevc"
        }
    }

    func isNeeded(hasEL: Bool?, includesFull: Bool) -> Bool {
        hasEL != false || self == .combined || self == .base && !includesFull
    }
}

public struct ExportLanguages: Equatable, Sendable {
    public var all = false
    public var languages: [String]
    public init(_ languages: [String]) { self.languages = languages }
    public func matches(_ track: Track) -> Bool { all || Set(languages.map(Language.canonical)).contains(Language.canonical(track.language)) }
}

public struct ExportOptions: Equatable, Sendable {
    public var kinds: Set<ExportKind>
    public var layers: Set<HEVCLayer>
    public var srtLanguages: ExportLanguages
    public var topsubsLanguages: ExportLanguages
    public var audioLanguages: ExportLanguages
    public var skipCommentary: CommentaryRules
    /// nil: language rules; a set: explicit choices for this source.
    public var trackIDs: Set<String>?
    public var sampleSeconds: Double?
    var sampleScope: String { Self.sampleScope(seconds: sampleSeconds) }
    static func sampleScope(seconds: Double?) -> String { seconds.map { "sample-\($0)" } ?? "full" }
    public var topsubsOutput: TopsubsOutput
    public var maximumY: Int
    public var pictureTimes: [PictureTime]?
    public var toneMap: HDRToneMap
    public var fps: String
    public var outputDirectory: URL?
    public var tempDirectory: URL
    public var createSubfolder: Bool
    public var keepYear: Bool
    public init(configuration: Configuration) {
        let defaults = configuration.export
        kinds = defaults.kinds; layers = defaults.layers
        srtLanguages = ExportLanguages(defaults.srtLanguages)
        topsubsLanguages = ExportLanguages(defaults.pgsLanguages); audioLanguages = ExportLanguages(defaults.audioLanguages)
        srtLanguages.all = defaults.srtAllLanguages; topsubsLanguages.all = defaults.pgsAllLanguages; audioLanguages.all = defaults.audioAllLanguages
        skipCommentary = configuration.skipCommentary
        topsubsOutput = defaults.topsubsOutput; maximumY = defaults.maximumY; toneMap = defaults.toneMap; fps = defaults.fps
        let directory = configuration.storage.export.output ? configuration.storage.outputDirectory : configuration.storage.export.outputDirectory
        outputDirectory = directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        tempDirectory = configuration.tempURL; createSubfolder = configuration.createSubfolder; keepYear = configuration.keepYear
    }
    /// Automatic choice for tracks that Export can save as separate files.
    public func selects(_ track: Track) -> Bool {
        guard !skipCommentary.skips(track) else { return false }
        if ExportKind.mp3.accepts(track) { return audioLanguages.matches(track) }
        if ExportKind.srt.accepts(track) { return srtLanguages.matches(track) }
        return ExportKind.topsubs.accepts(track) && topsubsLanguages.matches(track)
    }
    public func validate() throws {
        guard !kinds.isEmpty else { throw DoviRemuxerError(localized("Select at least one export type.")) }
        if kinds.contains(where: \.supportsSample), let seconds = sampleSeconds {
            guard seconds.isFinite, seconds > 0, seconds < 10_000_000_000 else {
                throw DoviRemuxerError(localized("Sample duration must be a positive number of seconds."))
            }
        }
        guard !kinds.contains(.topsubs) || topsubsOutput == .sup || maximumY >= 0 else { throw DoviRemuxerError(localized("Topsubs Y threshold must not be negative.")) }
        if kinds.contains(.png), let pictureTimes {
            guard !pictureTimes.isEmpty else { throw DoviRemuxerError(localized("Enter at least one PNG timestamp.")) }
            for time in pictureTimes {
                switch time {
                case .seconds(let seconds): _ = try MediaTime.timestamp(seconds)
                case .percent(let percent):
                    guard (0...99).contains(percent) else { throw DoviRemuxerError(localized("PNG percentages must be whole numbers from 0% to 99%.")) }
                }
            }
        }
    }
}

public struct ExportPlan: Equatable, Sendable {
    public static let inputExtensions: Set<String> = ["mkv", "mp4", "ts", "m2ts", "hevc", "rpu", "bin", "sup", "txt", "edl"]
    public struct Item: Equatable, Sendable {
        public let kind: ExportKind
        /// Topsubs without SUP keep it in the working directory.
        public let output: URL
        /// Topsubs image folder.
        public let images: URL?
        public let track: Track?
        public let seconds: Double?
        public let layer: HEVCLayer?
    }
    public let input: URL
    public let asset: MediaAsset?
    public let options: ExportOptions
    public let items: [Item]
    public let skipped: [String]
    public let warnings: [String]
    let outputDirectory: URL
    let needsLayerConfirmation: Bool
    let enhancementLayer: Bool?
    var dualTrackDV7: DualTrackDV7? { asset?.dualTrackDV7 }

    package static func validateSample(_ options: ExportOptions, containsDualTrackDV7: Bool) throws {
        if options.sampleSeconds != nil, options.kinds.contains(.hevc), !options.layers.isEmpty, containsDualTrackDV7 {
            throw DoviRemuxerError(localized("HEVC samples are unavailable for dual-track Dolby Vision"))
        }
    }
    var hasDolbyVision: Bool {
        guard let video = asset?.tracks.video else { return false }
        return video.dvSignalled || video.dvProfile != nil
    }
    public var outputs: [URL] {
        items.flatMap { item in
            guard let images = item.images else { return [item.output] }
            return options.topsubsOutput == .images ? [images] : [item.output, images]
        }
    }

    public init(input: URL, asset: MediaAsset?, options: ExportOptions) throws {
        try self.init(input: input, asset: asset, options: options, enhancementLayer: nil)
    }
    init(input: URL, asset: MediaAsset?, options: ExportOptions, enhancementLayer: Bool?) throws {
        var options = options
        let video = asset?.tracks.video, ext = input.pathExtension.lowercased()
        if let rate = video?.frameRate, !rate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (try? MediaTime.fps(rate)) != nil { options.fps = rate }
        if !options.kinds.contains(where: \.supportsSample) { options.sampleSeconds = nil }
        guard Self.inputExtensions.contains(input.pathExtension.lowercased()), !options.kinds.isEmpty else { throw DoviRemuxerError(localized("Choose an input and at least one export type.")) }
        try options.validate()
        try Self.validateSample(options, containsDualTrackDV7: asset?.dualTrackDV7 != nil)
        if options.kinds.contains(.edl) && (["rpu", "bin", "txt", "edl"].contains(ext) || video?.codec == "hevc")
            || ext == "edl" && options.kinds.contains(.cuts) {
            _ = try SceneCuts.nominalFPS(options.fps)
        } else if options.kinds.contains(.rpu) && options.sampleSeconds != nil && input.isRPU {
            _ = try MediaTime.fps(options.fps)
        }
        self.input = input; self.asset = asset; self.options = options
        needsLayerConfirmation = enhancementLayer == nil && options.kinds.contains(.hevc)
            && options.layers.contains(where: { $0 != .combined }) && video?.codec == "hevc"
            && video?.dvProfile == nil && video?.dvUncertain == true
        self.enhancementLayer = enhancementLayer ?? (needsLayerConfirmation ? nil : video?.dvProfile == 7)
        let name = MediaName(input)
        var directory = options.outputDirectory ?? input.deletingLastPathComponent()
        if options.createSubfolder { directory.appendPathComponent(try name.subfolder(keepYear: options.keepYear), isDirectory: true) }
        self.outputDirectory = directory
        var items: [Item] = [], skipped: [String] = [], warnings: [String] = []
        if needsLayerConfirmation { warnings.append(localized("BL/EL: layers will be checked at Run.")) }
        func skip(_ message: String, warning: Bool = true) {
            skipped.append(message)
            if warning { warnings.append(message) }
        }
        let rpu = ["rpu", "bin"].contains(ext), cutsFile = ["txt", "edl"].contains(ext)
        func add(_ kind: ExportKind, _ suffix: String, track: Track? = nil, seconds: Double? = nil, layer: HEVCLayer? = nil) {
            let output = Self.outputFile(in: directory, basename: input.lastPathComponent, sampleSeconds: kind.supportsSample ? options.sampleSeconds : nil, suffix: suffix)
            items.append(Item(kind: kind, output: output, images: nil, track: track, seconds: seconds, layer: layer))
        }
        func addTopsubs(_ suffix: String, track: Track? = nil) throws {
            let sup = Self.outputFile(in: directory, basename: input.lastPathComponent, sampleSeconds: options.sampleSeconds, suffix: suffix)
            let images = options.topsubsOutput == .sup ? nil : sup.deletingPathExtension().appendingPathComponent("Y-\(options.maximumY)")
            let output = options.topsubsOutput == .images
                ? try TemporaryStorage.operationDirectory(input, kind: "export", root: options.tempDirectory).appendingPathComponent(sup.lastPathComponent) : sup
            items.append(Item(kind: .topsubs, output: output, images: images, track: track, seconds: nil, layer: nil))
        }
        func trackSuffix(_ track: Track, kind: ExportKind) -> String {
            let sdh = track.hearingImpaired || track.title.lowercased().contains("sdh")
            let language = Language.filenameCode(track.language)
            let flags = (track.forced ? ".forced" : "") + (sdh ? ".sdh" : "") + (track.isCommentaryTrack ? ".commentary" : "")
            let id = "track-\(track.index)"
            if kind == .mp3 { return language + flags + "." + id + ".mp3" }
            let suffix = kind == .srt ? ".srt" : ".topsubs.sup"
            return id + flags + "." + language + suffix
        }
        for kind in ExportKind.allCases where options.kinds.contains(kind) {
            switch kind {
            case .hevc:
                guard !options.layers.isEmpty else { skip(localized("HEVC skipped: no output variants selected."), warning: false); continue }
                guard video?.codec == "hevc" else { skip(localized("HEVC: input has no HEVC video.")); continue }
                for layer in HEVCLayer.allCases where options.layers.contains(layer) {
                    guard layer.isNeeded(hasEL: self.enhancementLayer, includesFull: options.layers.contains(.combined)) else {
                        if layer == .base { skip(localized("BL skipped: identical to Full HEVC."), warning: false) }
                        else { skip(localized("EL skipped: no enhancement layer in the requested video.")) }
                        continue
                    }
                    add(kind, layer.fileSuffix, layer: layer)
                }
            case .rpu, .l5:
                if rpu || video?.codec == "hevc" { add(kind, kind == .rpu ? "Original.bin" : "L5.json") }
                else { skip(localized("\(kind.rawValue): input contains no RPU.")) }
            case .cuts, .edl:
                if cutsFile || rpu || video?.codec == "hevc" { add(kind, kind == .cuts ? "cuts.txt" : "cuts.edl") }
                else { skip(localized("\(kind.rawValue): no RPU or cuts file.")) }
            case .png:
                guard video != nil else { skip(localized("PNG: no video.")); continue }
                guard options.pictureTimes != nil || asset?.duration != nil else { skip(localized("PNG: no video duration. Enter timestamps manually.")); continue }
                let requested = try options.pictureTimes ?? Self.autoPictureTimes(duration: asset?.duration).map(PictureTime.seconds)
                var times = requested.compactMap { $0.seconds(duration: asset?.duration) }
                if times.count != requested.count { skip(localized("PNG percentages skipped: video duration is unknown.")) }
                if ext == "hevc", times.contains(where: { $0 != 0 }) {
                    skip(localized("Raw HEVC has no index for fast seeking. Choose time 0 or a video in a container."))
                    times.removeAll { $0 != 0 }
                }
                for seconds in Array(Set(times)).sorted() {
                    _ = try MediaTime.timestamp(seconds)
                    if let duration = asset?.duration, seconds >= duration { skip(localized("PNG \(seconds.formatted()) s: beyond the end of the video.")); continue }
                    add(kind, "\(Self.filenameTime(seconds)).png", seconds: seconds)
                }
            case .srt, .mp3, .topsubs:
                if kind == .topsubs, ext == "sup" { try addTopsubs("topsubs.sup"); continue }
                let tracks = (asset?.tracks ?? []).filter { track in
                    kind.accepts(track) && (options.trackIDs.map { $0.contains(track.id) } ?? options.selects(track))
                }
                if tracks.isEmpty { skip(localized("\(kind.rawValue): no matching selected tracks."), warning: false) }
                for track in tracks {
                    let suffix = trackSuffix(track, kind: kind)
                    if kind == .topsubs { try addTopsubs(suffix, track: track) } else { add(kind, suffix, track: track) }
                }
            }
        }
        let paths = items.map { $0.output.resolvingSymlinksInPath() }
        guard Set(paths).count == paths.count, !paths.contains(input.resolvingSymlinksInPath()) else { throw DoviRemuxerError(localized("Export would overwrite the source or another output.")) }
        self.items = items; self.skipped = skipped; self.warnings = warnings
    }
    private static func outputFile(in directory: URL, basename: String, sampleSeconds: Double?, suffix: String) -> URL {
        let sample = sampleSeconds.map { ".sample-\(String(format: "%g", $0))s" } ?? ""
        return directory.appendingPathComponent(basename + sample + "." + suffix)
    }
    func hevcOutput(_ layer: HEVCLayer, sampleSeconds: Double?) -> URL {
        Self.outputFile(in: outputDirectory, basename: input.lastPathComponent, sampleSeconds: sampleSeconds, suffix: layer.fileSuffix)
    }
    public static func autoPictureTimes(duration: Double?) throws -> [Double] {
        guard let duration, duration.isFinite, duration > 0 else { throw DoviRemuxerError(localized("No video duration. Enter PNG timestamps manually.")) }
        let seconds = floor(duration)
        let times = seconds > 1800 ? [seconds / 4, seconds / 2, seconds * 3 / 4] : seconds > 600 ? [seconds / 3, seconds * 2 / 3] : [seconds / 2]
        return times.map(floor)
    }
    public static func filenameTime(_ seconds: Double) -> String { String(format: "%09.3f", seconds).replacingOccurrences(of: ".", with: "-") }

    public func task(tools: Tools, service: RPUService) throws -> JobTask {
        let originals = originalRPULookup(configuration: service.configuration).inputs.map { URL(fileURLWithPath: $0.path) }
        return try JobTask(kind: "Export", input: input, sources: [input] + originals, outputs: outputs, temp: options.tempDirectory,
                    commands: commands(tools: tools), export: self) { runner, log in
            try ExportJob(plan: self, tools: tools, service: service, runner: runner, log: log).run()
        }
    }
}
