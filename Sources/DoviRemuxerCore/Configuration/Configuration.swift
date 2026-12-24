import Foundation
import Synchronization

public struct Configuration: Codable, Equatable, Sendable {
    package static let logHeightRange = 100.0...600.0
    package static let sampleLengthRange = 0.001...9_999_999_999.0

    public var copyExternalSRT = true
    public var clearVideoTitle = false
    public var skipCommentary = CommentaryRules()
    public var confirmCleanup = true
    public var sampleLength = 15.0
    public var subfolders = true
    public var folderSearchLevels = 3
    public var searchSubfoldersIfEmpty = true
    public var remux = RemuxDefaults()
    public var export = ExportDefaults()
    public var hybrid = HybridDefaults()
    public var tempDirectories: [String] = []
    // The active root follows the configured priority; assigning a root replaces the list.
    public var tempDirectory: String {
        get { (try? TemporaryStorage.resolve("", defaults: tempDirectories))?.path ?? "" }
        set { tempDirectories = newValue.isEmpty ? [] : [newValue] }
    }
    public var cleanTempOnExit = false
    public var rpuLocation = ArtifactLocation.output
    public var findRPUInOutput = true
    public var findRPUAtSource = true
    public var generateXMLInOutput = false
    public var workingFiles = WorkingFiles()
    public var storage = StoragePreferences()
    public var createSubfolder = true
    public var rememberOutputDirectory = false
    public var comparisonAutoShiftFallback = true
    public var comparisonTrim = 100
    public var plotTrim = 100
    public var l5SampleCount = 5
    public var l5BlackThreshold = 2
    public var l5PixelTolerance = 0.5
    public var l5HDRLuminance = true
    public var l5HDRThreshold = 3.6
    public var l5EdgeRefinement = 2
    public var l5EdgeThreshold = 10
    public var l5StableRefinement = true
    public var l5SubBlackRefinement = true
    public var l5ProtectBrightDetails = true
    public var l5BrightRun = 16
    public var l5BrightThreshold = 5
    public var l5ToneMap = HDRToneMap.reinhard
    public var l5Settings: L5DetectionSettings {
        L5DetectionSettings(samples: l5SampleCount, threshold: l5BlackThreshold, pixelTolerance: l5PixelTolerance,
                            hdrLuminance: l5HDRLuminance, hdrThreshold: l5HDRThreshold, edgeRefinement: l5EdgeRefinement,
                            edgeThreshold: l5EdgeThreshold, stableRefinement: l5StableRefinement, subBlackRefinement: l5SubBlackRefinement,
                            protectBrightDetails: l5ProtectBrightDetails, brightRun: l5BrightRun, brightThreshold: l5BrightThreshold, toneMap: l5ToneMap)
    }
    public var l5Preview = L5PreviewDefaults()
    public var comparisonInjectPreset = RPUInjectPreset.cm40
    public var comparisonInjectL4 = false
    public var comparisonInjectDefault = false
    public var comparisonCustomInjectLevels = "1,2,3,8,9,10"
    public var wrapText = true
    public var onlyDifferences = false
    public var diff = DiffAppearance()
    public var subtitleNormalization = SubtitleNormalization()
    public var subtitleComparison = SubtitleCompareOptions()
    public var subtitleOffsetsFollowShift = true
    public var subtitleInputFPS = "23.976"
    public var subtitleTargetFPS = "23.976"
    public var logCollapsed = true
    public var logHeight = 250.0
    public var pauseLogFollowOnScroll = true
    public var resumeLogFollowAtBottom = true
    public var ffmpegLogOutput = FFmpegLogOutput.compact
    public var tools: [String: String] = [:]
    public var watcher = WatcherOptions()
    public var watcherFolder = ""
    public var check = CheckOptions()

    public init() {}
    // Option drafts use this value until the workspace supplies a validated working directory.
    public var tempURL: URL { (try? TemporaryStorage.resolve("", defaults: tempDirectories)) ?? FileManager.default.temporaryDirectory }
    enum CodingKeys: String, CodingKey {
        case folderSearchLevels = "folder_search_levels"
        case subfolders, searchSubfoldersIfEmpty = "search_subfolders_if_empty", remux, export, hybrid
        case copyExternalSRT = "copy_external_srt"
        case skipCommentary = "skip_commentary"
        case clearVideoTitle = "clear_video_title", confirmCleanup = "confirm_cleanup"
        case sampleLength = "sample_length"
        case tempDirectories = "temp_directories"
        case cleanTempOnExit = "clean_temp_on_exit", rpuLocation = "rpu_location"
        case findRPUInOutput = "find_rpu_in_output", findRPUAtSource = "find_rpu_at_source"
        case generateXMLInOutput = "generate_xml_in_output"
        case workingFiles = "working_files"
        case storage
        case createSubfolder = "create_subfolder"
        case rememberOutputDirectory = "remember_output_directory", tools, watcher, check
        case watcherFolder = "watcher_folder"
        case comparisonAutoShiftFallback = "comparison_auto_shift_fallback"
        case comparisonTrim = "comparison_trim", plotTrim = "plot_trim"
        case l5SampleCount = "l5_sample_count"
        case l5BlackThreshold = "l5_black_threshold"
        case l5PixelTolerance = "l5_pixel_tolerance"
        case l5HDRLuminance = "l5_hdr_luminance", l5HDRThreshold = "l5_hdr_threshold", l5ToneMap = "l5_tone_map"
        case l5EdgeRefinement = "l5_edge_refinement", l5EdgeThreshold = "l5_edge_threshold"
        case l5SubBlackRefinement = "l5_sub_black_refinement"
        case l5StableRefinement = "l5_stable_refinement", l5ProtectBrightDetails = "l5_protect_bright_details"
        case l5BrightRun = "l5_bright_run", l5BrightThreshold = "l5_bright_threshold"
        case l5Preview = "l5_preview"
        case comparisonInjectPreset = "comparison_inject_preset", comparisonInjectL4 = "comparison_inject_l4"
        case comparisonInjectDefault = "comparison_inject_default", comparisonCustomInjectLevels = "comparison_custom_inject_levels"
        case wrapText = "wrap_text", onlyDifferences = "only_differences", logCollapsed = "log_collapsed", logHeight = "log_height"
        case pauseLogFollowOnScroll = "pause_log_follow_on_scroll", resumeLogFollowAtBottom = "resume_log_follow_at_bottom"
        case ffmpegLogOutput = "ffmpeg_log_output"
        case diff
        case subtitleNormalization = "subtitle_normalization"
        case subtitleComparison = "subtitle_comparison"
        case subtitleOffsetsFollowShift = "subtitle_offsets_follow_shift"
        case subtitleInputFPS = "subtitle_input_fps"
        case subtitleTargetFPS = "subtitle_target_fps"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        copyExternalSRT = try c.decodeIfPresent(Bool.self, forKey: .copyExternalSRT) ?? copyExternalSRT
        clearVideoTitle = try c.decodeIfPresent(Bool.self, forKey: .clearVideoTitle) ?? clearVideoTitle
        skipCommentary = try c.decodeIfPresent(CommentaryRules.self, forKey: .skipCommentary) ?? skipCommentary
        confirmCleanup = try c.decodeIfPresent(Bool.self, forKey: .confirmCleanup) ?? confirmCleanup
        sampleLength = try c.decodeIfPresent(Double.self, forKey: .sampleLength) ?? sampleLength
        subfolders = try c.decodeIfPresent(Bool.self, forKey: .subfolders) ?? subfolders
        searchSubfoldersIfEmpty = try c.decodeIfPresent(Bool.self, forKey: .searchSubfoldersIfEmpty) ?? searchSubfoldersIfEmpty
        folderSearchLevels = try c.decodeIfPresent(Int.self, forKey: .folderSearchLevels) ?? folderSearchLevels
        remux = try c.decodeIfPresent(RemuxDefaults.self, forKey: .remux) ?? remux
        export = try c.decodeIfPresent(ExportDefaults.self, forKey: .export) ?? export
        hybrid = try c.decodeIfPresent(HybridDefaults.self, forKey: .hybrid) ?? hybrid
        tempDirectories = try c.decodeIfPresent([String].self, forKey: .tempDirectories) ?? tempDirectories
        cleanTempOnExit = try c.decodeIfPresent(Bool.self, forKey: .cleanTempOnExit) ?? cleanTempOnExit
        rpuLocation = try c.decodeIfPresent(ArtifactLocation.self, forKey: .rpuLocation) ?? rpuLocation
        findRPUInOutput = try c.decodeIfPresent(Bool.self, forKey: .findRPUInOutput) ?? findRPUInOutput
        findRPUAtSource = try c.decodeIfPresent(Bool.self, forKey: .findRPUAtSource) ?? findRPUAtSource
        generateXMLInOutput = try c.decodeIfPresent(Bool.self, forKey: .generateXMLInOutput) ?? generateXMLInOutput
        workingFiles = try c.decodeIfPresent(WorkingFiles.self, forKey: .workingFiles) ?? workingFiles
        storage = try c.decodeIfPresent(StoragePreferences.self, forKey: .storage) ?? storage
        createSubfolder = try c.decodeIfPresent(Bool.self, forKey: .createSubfolder) ?? createSubfolder
        rememberOutputDirectory = try c.decodeIfPresent(Bool.self, forKey: .rememberOutputDirectory) ?? rememberOutputDirectory
        comparisonAutoShiftFallback = try c.decodeIfPresent(Bool.self, forKey: .comparisonAutoShiftFallback) ?? comparisonAutoShiftFallback
        comparisonTrim = try c.decodeIfPresent(Int.self, forKey: .comparisonTrim) ?? comparisonTrim
        plotTrim = try c.decodeIfPresent(Int.self, forKey: .plotTrim) ?? plotTrim
        l5SampleCount = try c.decodeIfPresent(Int.self, forKey: .l5SampleCount) ?? l5SampleCount
        l5BlackThreshold = try c.decodeIfPresent(Int.self, forKey: .l5BlackThreshold) ?? l5BlackThreshold
        l5PixelTolerance = try c.decodeIfPresent(Double.self, forKey: .l5PixelTolerance) ?? l5PixelTolerance
        l5HDRLuminance = try c.decodeIfPresent(Bool.self, forKey: .l5HDRLuminance) ?? l5HDRLuminance
        l5HDRThreshold = try c.decodeIfPresent(Double.self, forKey: .l5HDRThreshold) ?? l5HDRThreshold
        l5EdgeRefinement = try c.decodeIfPresent(Int.self, forKey: .l5EdgeRefinement) ?? l5EdgeRefinement
        l5EdgeThreshold = try c.decodeIfPresent(Int.self, forKey: .l5EdgeThreshold) ?? l5EdgeThreshold
        l5SubBlackRefinement = try c.decodeIfPresent(Bool.self, forKey: .l5SubBlackRefinement) ?? l5SubBlackRefinement
        l5StableRefinement = try c.decodeIfPresent(Bool.self, forKey: .l5StableRefinement) ?? l5StableRefinement
        l5ProtectBrightDetails = try c.decodeIfPresent(Bool.self, forKey: .l5ProtectBrightDetails) ?? l5ProtectBrightDetails
        l5BrightRun = try c.decodeIfPresent(Int.self, forKey: .l5BrightRun) ?? l5BrightRun
        l5BrightThreshold = try c.decodeIfPresent(Int.self, forKey: .l5BrightThreshold) ?? l5BrightThreshold
        l5ToneMap = try c.decodeIfPresent(HDRToneMap.self, forKey: .l5ToneMap) ?? l5ToneMap
        l5Preview = try c.decodeIfPresent(L5PreviewDefaults.self, forKey: .l5Preview) ?? l5Preview
        comparisonInjectPreset = try c.decodeIfPresent(RPUInjectPreset.self, forKey: .comparisonInjectPreset) ?? comparisonInjectPreset
        comparisonInjectL4 = try c.decodeIfPresent(Bool.self, forKey: .comparisonInjectL4) ?? comparisonInjectL4
        comparisonInjectDefault = try c.decodeIfPresent(Bool.self, forKey: .comparisonInjectDefault) ?? comparisonInjectDefault
        comparisonCustomInjectLevels = try c.decodeIfPresent(String.self, forKey: .comparisonCustomInjectLevels) ?? comparisonCustomInjectLevels
        wrapText = try c.decodeIfPresent(Bool.self, forKey: .wrapText) ?? wrapText
        onlyDifferences = try c.decodeIfPresent(Bool.self, forKey: .onlyDifferences) ?? onlyDifferences
        diff = try c.decodeIfPresent(DiffAppearance.self, forKey: .diff) ?? diff
        subtitleNormalization = try c.decodeIfPresent(SubtitleNormalization.self, forKey: .subtitleNormalization) ?? subtitleNormalization
        subtitleComparison = try c.decodeIfPresent(SubtitleCompareOptions.self, forKey: .subtitleComparison) ?? subtitleComparison
        subtitleOffsetsFollowShift = try c.decodeIfPresent(Bool.self, forKey: .subtitleOffsetsFollowShift) ?? subtitleOffsetsFollowShift
        if let fps = try c.decodeIfPresent(String.self, forKey: .subtitleInputFPS)?.trimmingCharacters(in: .whitespacesAndNewlines), !fps.isEmpty {
            subtitleInputFPS = fps
        }
        if let fps = try c.decodeIfPresent(String.self, forKey: .subtitleTargetFPS)?.trimmingCharacters(in: .whitespacesAndNewlines), !fps.isEmpty {
            subtitleTargetFPS = fps
        }
        logCollapsed = try c.decodeIfPresent(Bool.self, forKey: .logCollapsed) ?? logCollapsed
        logHeight = try c.decodeIfPresent(Double.self, forKey: .logHeight) ?? logHeight
        pauseLogFollowOnScroll = try c.decodeIfPresent(Bool.self, forKey: .pauseLogFollowOnScroll) ?? pauseLogFollowOnScroll
        resumeLogFollowAtBottom = try c.decodeIfPresent(Bool.self, forKey: .resumeLogFollowAtBottom) ?? resumeLogFollowAtBottom
        ffmpegLogOutput = try c.decodeIfPresent(FFmpegLogOutput.self, forKey: .ffmpegLogOutput) ?? ffmpegLogOutput
        tools = try c.decodeIfPresent([String: String].self, forKey: .tools) ?? tools
        watcher = try c.decodeIfPresent(WatcherOptions.self, forKey: .watcher) ?? watcher
        watcherFolder = try c.decodeIfPresent(String.self, forKey: .watcherFolder) ?? watcherFolder
        check = try c.decodeIfPresent(CheckOptions.self, forKey: .check) ?? check
        try validate()
    }
    private func validate() throws {
        guard folderSearchLevels >= 1 else { throw DoviRemuxerError(localized("Folder search levels must be at least 1.")) }
        guard Self.logHeightRange.contains(logHeight) else { throw DoviRemuxerError(localized("Invalid log height.")) }
        guard Self.sampleLengthRange.contains(sampleLength) else { throw DoviRemuxerError(localized("Invalid sample length.")) }
        guard tempDirectories.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw DoviRemuxerError(localized("Remove or fill in blank working directories."))
        }
        guard rpuLocation != .custom else { throw DoviRemuxerError(localized("Intermediate RPU must use Temp, Beside source or Output directory.")) }
        try workingFiles.validate(defaults: true)
        try storage.validate()
        guard comparisonTrim >= 0, plotTrim >= 0 else {
            throw DoviRemuxerError(localized("Default trim frame counts must not be negative."))
        }
        _ = try comparisonInjectPreset.levels(l4: comparisonInjectL4, custom: comparisonCustomInjectLevels)
        try l5Settings.validate()
        try l5Preview.validate()
        try diff.validate()
        _ = try SRTDocument.frameRate(subtitleInputFPS)
        _ = try SRTDocument.frameRate(subtitleTargetFPS)
        try remux.validate()
        try export.validate()
        try hybrid.validate()
        try watcher.validate()
    }
    public static var defaultURL: URL {
        if let path = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"] { return URL(fileURLWithPath: path) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DoviRemuxer/config.json")
    }
    public static func load(from url: URL = defaultURL) throws -> Configuration {
        guard FileManager.default.fileExists(atPath: url.path) else { return Configuration() }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        return try decoder.decode(Configuration.self, from: Data(contentsOf: url))
    }
    public func save(to url: URL = defaultURL) throws {
        try validate()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

public final class Tools: Sendable, Equatable {
    public static let requiredNames = ["ffmpeg", "ffprobe", "mkvmerge", "mkvpropedit", "dovi_tool", "mediainfo"]
    public static let optionalNames = ["cm_analyze"]
    public let paths: [String: URL]
    private let executableStamps: [String: FileStamp]
    private let matroskaRPUExtraction = Mutex<Bool?>(nil)
    let metadata = MediaMetadataCache()
    let l5 = L5Cache()
    let writingApplications = WritingApplicationCache()
    static var executableSearchDirectories: [String] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return ["/opt/homebrew/bin", "/usr/local/bin"] + path.split(separator: ":").map(String.init)
    }
    package static func locate(_ filename: String, executable: Bool = true, configuredPath: String? = nil) -> URL? {
        let folders = executable ? executableSearchDirectories : ["/opt/homebrew/lib", "/usr/local/lib"]
        let candidates = configuredPath.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : [($0 as NSString).expandingTildeInPath] }
            ?? folders.map { $0 + "/" + filename }
        let files = FileManager.default
        return candidates.first { executable ? files.isExecutableFile(atPath: $0) : files.isReadableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
    public init(configuration: Configuration) throws {
        var paths: [String: URL] = [:]
        for name in Self.requiredNames + Self.optionalNames + ["mkvextract"] {
            guard let path = Self.locate(name, configuredPath: configuration.tools[name]) else {
                if Self.requiredNames.contains(name) {
                    throw DoviRemuxerError(localized("Missing tool \(name). Set its path in the configuration's tools section."))
                }
                continue
            }
            paths[name] = path
        }
        self.paths = paths
        executableStamps = paths.compactMapValues { try? FileStamp($0) }
    }
    package func hasSameExecutables(as other: Tools) -> Bool {
        paths == other.paths && executableStamps.count == paths.count && executableStamps == other.executableStamps
    }
    package func validateFFmpegTools(runner: ToolRunner = ToolRunner()) throws {
        for name in ["ffmpeg", "ffprobe"] {
            try runner.renewTimeout(3)
            try writingApplications.validate(name, at: self[name], runner: runner)
        }
    }
    var supportsMatroskaRPUExtraction: Bool {
        matroskaRPUExtraction.withLock { cached in
            if let cached { return cached }
            let command = ToolCommand(self["dovi_tool"], ["extract-rpu", "--help"])
            let output = try? ToolRunner(timeout: 3).run(command, job: "dovi_tool", stage: LogStage.metadata, capture: true)
            let supported = output.map { String(decoding: $0, as: UTF8.self).contains("--track-number") } ?? false
            cached = supported
            return supported
        }
    }
    public subscript(_ name: String) -> URL { paths[name]! }
    public static func == (lhs: Tools, rhs: Tools) -> Bool { lhs === rhs }
}
