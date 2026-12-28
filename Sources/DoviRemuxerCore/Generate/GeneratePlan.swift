import Foundation

public enum ProResEncoder: String, CaseIterable, Codable, Sendable {
    case videotoolbox = "VideoToolbox", software = "prores_ks"
    public var codec: String { self == .videotoolbox ? "prores_videotoolbox" : "prores_ks" }
    public var defaultProfile: Int { self == .videotoolbox ? 2 : 3 }
    public static let profiles = ["Proxy", "LT", "422", "422 HQ", "4444", "4444 XQ"]

    public var title: String {
        switch self {
        case .videotoolbox: localized("VideoToolbox")
        case .software: localized("prores_ks")
        }
    }
}
public enum GenerateCutsSource: Equatable, Codable, Sendable {
    case base, donor, file(URL?)
    public var url: URL? {
        if case .file(let url) = self { return url }
        return nil
    }
    public var title: String {
        switch self {
        case .base: localized("Base")
        case .donor: localized("Donor")
        case .file: localized("TXT / EDL")
        }
    }
}
public struct GenerateOptions: Sendable, Codable {
    public var output = HybridOutput.rpu
    public var encoder: ProResEncoder
    public var profile: Int?
    public var prores: FileStamp?
    public var newProResID: UUID?
    public var validateRPUFrames = true
    public var reconstructFEL = true
    public var transferLevels = false
    public var donorShift: Int?
    public var donorSync = RPUSync.auto
    public var donorSources: [URL] = []
    public var mastering: MasteringDisplay?
    public var tuning = 3
    public var cuts = GenerateCutsSource.base
    public var separateAnalysisL5 = false
    public var analysisL5 = RPUFixOptions()
    public var remux: RemuxOptions
    public var fix = RPUFixOptions()
    public var fps = ""
    public init(input: URL, configuration: Configuration) {
        if input.pathExtension.lowercased() == "mov" { cuts = .file(nil) }
        encoder = configuration.hybrid.proresEncoder
        profile = configuration.hybrid.proresProfile
        remux = RemuxOptions(input: input, configuration: configuration)
        remux.filename += ".Generated"
        analysisL5.l5Mode = .manual
        fix.detection = configuration.l5Settings; analysisL5.detection = configuration.l5Settings
    }
}
public struct GeneratePrepared: Sendable {
    public let prores: ProResMovie?
    public let video: VideoDetails
    public let rpu: URL?
    public var donorRPU: URL? = nil
    public var donorShift: Int? = nil
    package var shiftWarning: String? = nil
    public var usesDonorL5 = false
    public let summary: RPUSummary?
    /// Zero until a finished ProRes supplies the length of a source without RPU.
    public private(set) var frames: Int
    public let fps: Double
    public let fpsSource: String
    public let mastering: MasteringDisplay?
    public let masteringSource: String
    public private(set) var cuts: SceneCuts
    public let outputL5: L5Configuration
    public let analysisL5: L5Configuration
    public var outputL5Source = ""
    public var analysisL5Source = ""
    public let outputL5Warning: String?
    public let analysisL5Warning: String?
    package var trimsBase: Bool { summary?.frames ?? 0 > frames }
    public var fel: Bool { summary?.enhancementLayer == "FEL" }
    public var frameCountWarning: String? {
        guard let summary, frames > 0, summary.frames != frames else { return nil }
        let change = frames > summary.frames ? localized("Appended \(frames - summary.frames) copies of the last RPU") : localized("Removed \(summary.frames - frames) trailing RPU frames")
        return localized("RPU: \(summary.frames) frames · ProRes: \(frames) frames. Frame count validation skipped; analysis covers the entire ProRes. \(change) in the intermediate file.")
    }

    func forAnalysis(frames count: Int, validateRPUFrames: Bool = true) throws -> Self {
        guard count > 0 else { throw DoviRemuxerError(localized("ProRes contains no frames.")) }
        if validateRPUFrames, let summary, summary.frames != count { throw DoviRemuxerError(localized("ProRes and source RPU frame counts differ: MOV \(count), RPU \(summary.frames).")) }
        guard !cuts.frames.isEmpty, cuts.frames.allSatisfy({ $0 <= count }) else { throw DoviRemuxerError(localized("Cuts are empty or exceed the video length.")) }
        var result = self
        result.frames = count
        result.cuts = try SceneCuts(Set(cuts.frames + [0, count]).sorted())
        _ = try outputL5.segments(frames: count)
        let segments = try analysisL5.segments(frames: count)
        let boundaries = Set(result.cuts.frames)
        for segment in segments {
            guard boundaries.contains(segment.frames.lowerBound), boundaries.contains(segment.frames.upperBound + 1) else { throw DoviRemuxerError(localized("Analysis L5 changes must coincide with a scene boundary: \(String(describing: segment.frames)). Fix cuts or L5 JSON.")) }
        }
        return result
    }
}
public struct GeneratePlan: Sendable {
    public static let inputTypes: Set<String> = ["mkv", "mp4", "ts", "m2ts", "hevc", "mov"]
    public let source: URL
    public let asset: MediaAsset?
    public let donor: URL?
    public let donorAsset: MediaAsset?
    public let tracks: [Track]
    public let options: GenerateOptions
    public init(source: URL, asset: MediaAsset? = nil, tracks: [Track] = [], options: GenerateOptions, donor: URL? = nil, donorAsset: MediaAsset? = nil) throws {
        self.source = source; self.donor = donor; self.donorAsset = donorAsset; self.asset = asset; self.tracks = tracks; self.options = options
        guard Self.inputTypes.contains(source.pathExtension.lowercased()) else { throw DoviRemuxerError(localized("Generate requires HEVC video or an existing ProRes MOV.")) }
        guard asset?.dualTrackDV7 == nil, donorAsset?.dualTrackDV7 == nil else { throw DoviRemuxerError(DualTrackDV7.hybridMessage) }
        guard (0...5).contains(options.tuning), options.profile.map({ (0...5).contains($0) }) ?? true else { throw DoviRemuxerError(localized("Invalid tuning or ProRes profile.")) }
        guard options.remux.sampleSeconds == nil else { throw DoviRemuxerError(localized("Generate does not support samples.")) }
        if !options.fps.isEmpty { guard try MediaTime.fps(options.fps) <= 1000 else { throw DoviRemuxerError(localized("FPS above 1000 is not supported.")) } }
        try options.fix.validate()
        if options.separateAnalysisL5 { try options.analysisL5.validate() }
        if source.pathExtension.lowercased() == "mov", resolvedOutput != .rpu { throw DoviRemuxerError(localized("ProRes input supports RPU output only. HEVC, MKV or MP4 output requires the original HEVC source.")) }
        if source.pathExtension.lowercased() == "mov" {
            guard case .file = options.cuts else { throw DoviRemuxerError(localized("ProRes input requires a cuts file (TXT or EDL).")) }
        }
        if options.cuts == .file(nil) { throw DoviRemuxerError(localized("Choose a cuts file (TXT or EDL).")) }
        if let asset, asset.url.resolvingSymlinksInPath() != source.resolvingSymlinksInPath() { throw DoviRemuxerError(localized("Metadata does not belong to the Generate input.")) }
        if [.mkv, .mp4].contains(resolvedOutput), asset == nil { throw DoviRemuxerError(localized("Container output requires base metadata.")) }
        if options.transferLevels, resolvedOutput == .mp4, let video = asset?.tracks.video, video.dvProfile == 7, !options.fix.convertP7.mayConvert(video), options.fix.editorFile == nil { throw DoviRemuxerError(localized("DV Profile 7 requires MKV. Choose MKV or change the profile with editor JSON.")) }
        if options.remux.workingFiles.prores.location == .custom, options.remux.workingFiles.prores.customDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DoviRemuxerError(localized("Choose a custom ProRes directory."))
        }
        _ = try outputURL()
    }
    public var resolvedOutput: HybridOutput {
        Self.resolvedOutput(source: source, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset)
    }
    public static func resolvedOutput(source: URL, asset: MediaAsset?, tracks: [Track], options: GenerateOptions, donorAsset: MediaAsset?) -> HybridOutput {
        if options.output != .auto { return options.output }
        if source.pathExtension.lowercased() == "mov" { return .rpu }
        if source.pathExtension.lowercased() == "hevc" { return .hevc }
        let video = asset?.tracks.video
        let p7 = options.transferLevels && video?.dvProfile == 7 && !options.fix.convertP7.converts(video)
        return !p7 && !tracks.contains(where: { $0.selected && ($0.lossless || $0.bitmap) }) && !([asset, donorAsset].compactMap { $0 }.contains { $0.attachments.contains(where: \.selected) }) ? .mp4 : .mkv
    }
    /// The final RPU is Profile 8, so video output needs only the base layer.
    public var outputsBL: Bool {
        Self.outputsBL(transferLevels: options.transferLevels, conversion: options.fix.convertP7, video: asset?.tracks.video)
    }
    package static func outputsBL(transferLevels: Bool, conversion: P7Conversion, video: Track?) -> Bool {
        !transferLevels || conversion.converts(video)
    }
    public func donorTimingRequired(usesDonorL5: Bool = false) -> Bool {
        guard donor != nil else { return false }
        if options.cuts == .donor || usesDonorL5 { return true }
        return donorTimingForMux
    }
    var donorTimingForMux: Bool {
        guard let donor else { return false }
        guard [.mkv, .mp4].contains(resolvedOutput) else { return false }
        return tracks.contains { $0.selected && $0.kind != .video && options.donorSources.contains($0.source) }
            || options.remux.keepChapters && options.remux.chapterSource == donor && (donorAsset?.chapterCount ?? 0) > 0
    }
    public func outputURL() throws -> URL {
        let remux = options.remux
        var directory = remux.outputDirectory
        if remux.createSubfolder {
            directory.appendPathComponent(try MediaName(source).subfolder(title: remux.title, keepYear: remux.keepYear), isDirectory: true)
        }
        let suffix = resolvedOutput == .rpu ? "bin" : resolvedOutput.rawValue.lowercased()
        let filename = [.mkv, .mp4].contains(resolvedOutput) ? remux.filename : source.lastPathComponent + ".Generated"
        let result = directory.appendingPathComponent(try MediaName.safeComponent(filename) + "." + suffix)
        guard try !inputFiles().contains(where: { $0.resolvingSymlinksInPath() == result.resolvingSymlinksInPath() }) else { throw DoviRemuxerError(localized("Generate output would overwrite the source.")) }
        return result
    }
    public func inputFiles() throws -> [URL] {
        var files = [source] + [donor].compactMap { $0 }
        if options.newProResID == nil, let selected = options.prores { files.append(URL(fileURLWithPath: selected.path)) }
        if let cuts = options.cuts.url { files.append(cuts) }
        for fix in [options.fix] + (options.separateAnalysisL5 ? [options.analysisL5] : []) {
            if fix.l5Mode == .file, let file = fix.l5File { files.append(file) }
        }
        if let file = options.fix.editorFile {
            files.append(file)
            if let source = try EditorJSON.sourceRPU(in: file) { files.append(source) }
        }
        if [.mkv, .mp4].contains(resolvedOutput) { files += tracks.filter(\.selected).map(\.source) }
        return Array(Set(files)).sorted { $0.path < $1.path }
    }
    func xmlOutput() throws -> URL {
        try outputURL().deletingPathExtension().appendingPathExtension("xml")
    }
    public func outputFiles() throws -> [URL] {
        if [.mkv, .mp4].contains(resolvedOutput) { return try hybridPlan(generatedRPU: nil, fix: options.fix).outputFiles() }
        return [try outputURL()]
    }
    func hybridPlan(generatedRPU: URL?, fix: RPUFixOptions, donorShift: Int? = nil, fps: String? = nil) throws -> HybridPlan {
        var hybrid = HybridOptions(remux: options.remux)
        hybrid.fps = fps ?? options.fps
        hybrid.output = resolvedOutput
        hybrid.sync = .manual; hybrid.shift = donorShift ?? options.donorShift ?? 0
        hybrid.donorSources = options.donorSources
        hybrid.wholeRPU = !options.transferLevels
        hybrid.levels = HybridOptions.generatedLevels; hybrid.fix = fix
        return try HybridPlan(base: source, donor: donor, asset: asset, tracks: tracks, options: hybrid, donorAsset: donorAsset,
                              generatedRPU: generatedRPU, destination: outputURL())
    }
    public func task(tools: Tools, service: RPUService, configuration: Configuration) throws -> JobTask {
        let sidecars = try originalRPUInputs(configuration: service.configuration)
        // A resumed job may bypass analysis. Reserve the XML without promising it as a result.
        var reserved = try outputFiles()
        if configuration.generateXMLInOutput { reserved.append(try xmlOutput()) }
        return try JobTask(kind: "Generate", input: source, sources: inputFiles() + sidecars.map { URL(fileURLWithPath: $0.path) }, outputs: reserved, temp: options.remux.tempDirectory, duration: asset?.duration,
                    commands: [localized("ProRes → cm_analyze (L5 ranges) → XML → RPU → ") + resolvedOutput.rawValue,
                               localized("ProRes is kept as a checkpoint for resuming. Each stage logs its exact commands.")],
                    acceptingChanges: { before, after in acceptsRepair(before, after) }) { runner, log in
            try GenerateJob(plan: self, tools: tools, service: service, configuration: configuration, runner: runner, log: log).run()
        }
    }
    private func acceptsRepair(_ before: FileStamp, _ after: FileStamp) -> Bool {
        [source.resolvingSymlinksInPath().path, options.prores?.path].contains(before.path)
            && MOVMasteringMinimum.wasRepaired(before, after)
    }
    /// Follows our own MDL repair of the selected ProRes, including when a queued job runs again.
    func acceptingRepairedProRes() throws -> GeneratePlan? {
        guard options.newProResID == nil, let repaired = options.prores.flatMap(MOVMasteringMinimum.repaired) else { return nil }
        var options = options; options.prores = repaired
        return try GeneratePlan(source: source, asset: asset, tracks: tracks, options: options, donor: donor, donorAsset: donorAsset)
    }
    func validateProResSelection() throws {
        if options.newProResID == nil, let movie = options.prores {
            guard try FileStamp(URL(fileURLWithPath: movie.path)) == movie else { throw DoviRemuxerError(localized("Selected ProRes changed. Reload it.")) }
        }
    }
    func validateSources() throws {
        try validateProResSelection()
        for stamp in Set(((asset?.tracks ?? []) + (donorAsset?.tracks ?? []) + tracks).compactMap(\.sourceStamp)) {
            let current = try FileStamp(URL(fileURLWithPath: stamp.path))
            guard current == stamp || acceptsRepair(stamp, current) else { throw DoviRemuxerError(localized("Input changed since metadata was read.")) }
        }
    }
    static func validateAnalysisColor(profile: Int? = nil, transfer: String? = nil) throws {
        guard profile != 5, transfer != "arib-std-b67" else {
            throw DoviRemuxerError(localized("Analysis requires PQ/HDR10. DV Profile 5 and HLG need a different color conversion."))
        }
        if let transfer, !["", "unknown", "unspecified", "smpte2084"].contains(transfer) {
            throw DoviRemuxerError(localized("Analysis requires PQ/HDR10. The selected source declares a different transfer function."))
        }
    }
    func validateVideo(_ video: VideoDetails) throws {
        let expectedCodec = source.pathExtension.lowercased() == "mov" ? "prores" : "hevc"
        guard video.codec == expectedCodec else { throw DoviRemuxerError(localized("Generate requires HEVC or an existing ProRes MOV.")) }
        try Self.validateAnalysisColor(profile: video.dvProfile, transfer: video.transfer)
    }
    package static let baseRPUProbeSeconds = Double(Inspector.dvProfileSampleSeconds)

    /// Also used by the GUI's explicit extraction, so unsupported inputs fail before a full read.
    public func extractRPU(service: RPUService, allowExtraction: Bool = true, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        try validateSources()
        let video = try service.videoDetails(source, runner: runner, log: log)
        guard video.codec == "hevc" else { throw DoviRemuxerError(localized("Generate requires HEVC or an existing ProRes MOV.")) }
        try validateVideo(video)
        return try extractRPU(video, service: service, allowExtraction: allowExtraction, runner: runner, log: log)
    }
    private func extractRPU(_ video: VideoDetails, service: RPUService, allowExtraction: Bool, runner: ToolRunner, log: @escaping LogSink) throws -> URL {
        let directory = try outputURL().deletingLastPathComponent()
        func checkedProfile(_ rpu: URL) throws -> URL {
            try Self.validateAnalysisColor(profile: service.summary(rpu, runner: runner, log: log).profile)
            return rpu
        }
        var confirmedDV = video.dvProfile != nil
        if !confirmedDV {
            if let full = try service.existingOriginal(source, outputDirectory: directory, runner: runner, log: log) {
                return try checkedProfile(full)
            }
            guard !service.hasNoRPU(source) else { throw NoRPUMetadata() }
            do {
                let prefix = try service.extract(source, sampleSeconds: Self.baseRPUProbeSeconds, outputDirectory: directory,
                                                 allowExtraction: allowExtraction, runner: runner, log: log)
                _ = try checkedProfile(prefix)
                confirmedDV = true
            } catch is NoRPUMetadata {
                // Generate gets its frame count from ProRes, so un-signalled Base needs only a prefix.
                if asset?.tracks.video?.dvSignalled != true {
                    throw NoRPUMetadata()
                }
            }
        }
        var directInput: FileStamp?
        if allowExtraction {
            let ext = source.pathExtension.lowercased()
            let raw = ext == "hevc" && confirmedDV
            let dv8Matroska = ext == "mkv" && video.dvProfile == 8
            if raw || dv8Matroska {
                let file = try FileStamp(source)
                // dovi_tool identifies the format by the case-sensitive extension.
                if URL(fileURLWithPath: file.path).pathExtension == ext, raw || service.tools.readsMatroskaRPU(source) {
                    directInput = file
                }
            }
        }
        let full = try service.extractedFile(source, outputDirectory: directory, allowExtraction: allowExtraction,
                                             directInput: directInput, runner: runner, log: log)
        return try checkedProfile(URL(fileURLWithPath: full.path))
    }
    package func preview(service: RPUService, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> GeneratePrepared {
        try analyze(service: service, allowExtraction: false, movie: nil, decodedFrames: nil, runner: runner, log: log)
    }

    public func prepare(service: RPUService, movie: ProResMovie? = nil, decodedFrames: Int? = nil,
                        runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> GeneratePrepared {
        try analyze(service: service, allowExtraction: true, movie: movie, decodedFrames: decodedFrames, runner: runner, log: log)
    }

    private func analyze(service: RPUService, allowExtraction: Bool, movie: ProResMovie?, decodedFrames: Int?,
                         runner: ToolRunner, log: @escaping LogSink) throws -> GeneratePrepared {
        try DualTrackDV7.requireSingleTrack(source, asset: asset, service: service, runner: runner, log: log)
        if let donor { try DualTrackDV7.requireSingleTrack(donor, asset: donorAsset, service: service, runner: runner, log: log) }
        if let decodedFrames, decodedFrames <= 0 { throw DoviRemuxerError(localized("Invalid ProRes frame count.")) }
        try validateSources()
        let video = try service.videoDetails(source, runner: runner, log: log)
        let mov = source.pathExtension.lowercased() == "mov"
        try validateVideo(video)
        let fps = try options.fps.isEmpty ? video.fps : MediaTime.fps(options.fps)
        var rpu: URL?, summary: RPUSummary?
        if !mov {
            do {
                rpu = try extractRPU(video, service: service, allowExtraction: allowExtraction, runner: runner, log: log)
                summary = try service.summary(rpu!, runner: runner, log: log)
            } catch is NoRPUMetadata { }
            if options.transferLevels, resolvedOutput == .mp4, let summary, summary.profile == 7,
               !options.fix.convertP7.converts(profile: 7, layer: summary.enhancementLayer), options.fix.editorFile == nil { throw DoviRemuxerError(localized("DV Profile 7 requires MKV.")) }
        }
        if options.transferLevels, rpu == nil { throw DoviRemuxerError(localized("Generate + transfer requires Base RPU.")) }
        let fpsSource = options.fps.isEmpty ? video.estimatedFPS ? localized("Default 24000/1001 — no FPS in metadata") : localized("FPS from input") : localized("Manually set FPS")
        let movie = try resolveProRes(movie, video: video, summary: summary, decodedFrames: decodedFrames,
            service: service, runner: runner, log: log)

        let frames: Int
        if let decodedFrames { frames = decodedFrames }
        else if let movie { frames = movie.frames }
        else if let summary { frames = summary.frames }
        else if mov {
            do { frames = try service.videoFrameCount(source, runner: runner, log: log) }
            catch is VideoScanRequired { throw DoviRemuxerError(localized("Existing ProRes MOV header does not report a frame count.")) }
        } else { frames = 0 }
        if frames > 0 { try options.fix.validate(frames: frames) }
        if let editor = options.fix.editorFile { try EditorJSON.validate(editor) }
        // A shorter ProRes discards trailing cuts. Padding never adds cuts.
        func baseCuts(_ rpu: URL) throws -> SceneCuts {
            let cuts = try service.cuts(rpu, runner: runner, log: log)
            guard !options.validateRPUFrames, frames > 0, let last = cuts.frames.last, last >= frames else { return cuts }
            return try SceneCuts(cuts.frames.filter { $0 < frames })
        }
        // The session shift belongs to the complete pair, not a shorter ProRes.
        let trimsBase = !options.validateRPUFrames && frames < (summary?.frames ?? 0)
        var shift = options.donorSync == .auto && trimsBase ? nil : options.donorShift
        let needsBaseL5 = [.auto, .base].contains(options.fix.l5Mode)
        var baseL5 = try needsBaseL5 ? rpu.flatMap {
            try service.activeAreaIfPresent($0, alongside: options.cuts == .base ? [.cuts] : [], runner: runner, log: log)
        } : nil
        if !options.validateRPUFrames, let summary, frames > 0 {
            baseL5 = try baseL5?.aligned(sourceFrames: summary.frames, frames: frames, shift: 0)
        }
        let needsDonorL5 = options.fix.l5Mode == .donor || options.fix.l5Mode == .auto && baseL5?.hasNonzeroArea != true
        var donorRPU: URL?
        if let donor, options.cuts == .donor || needsDonorL5 || shift == nil && donorTimingRequired() {
            donorRPU = try service.existingOriginal(donor, outputDirectory: outputURL().deletingLastPathComponent(), runner: runner, log: log)
            if donorRPU == nil, options.cuts == .donor || needsDonorL5 || trimsBase && shift == nil {
                do { donorRPU = try service.extract(donor, outputDirectory: outputURL().deletingLastPathComponent(), allowExtraction: allowExtraction, runner: runner, log: log) }
                catch is NoRPUMetadata { }
            }
        }
        let donorCutsNeeded = options.cuts == .donor && (shift != nil || options.donorSync == .auto && rpu != nil)
        let donorL5 = try needsDonorL5 ? donorRPU.flatMap {
            try service.activeAreaIfPresent($0, alongside: donorCutsNeeded ? [.cuts] : [], runner: runner, log: log)
        } : nil
        let outputResolution = try service.resolveL5(base: baseL5, donor: donorL5, video: source, options: options.fix, runner: runner, log: log)
        guard var outputL5 = outputResolution.configuration else { throw DoviRemuxerError(localized("Generate requires an explicit output L5.")) }
        let analysisResolution = try options.separateAnalysisL5 ? service.resolveL5(base: nil, donor: nil, video: source,
            options: options.analysisL5, analysis: true, runner: runner, log: log) : nil
        let needsShift = donorTimingRequired(usesDonorL5: outputResolution.usesDonor && outputL5.isVariable)
        var shiftWarning: String?
        if needsShift, shift == nil {
            guard options.donorSync == .auto else { throw DonorShiftRequired(usesDonorMetadata: outputResolution.usesDonor && outputL5.isVariable) }
            guard let rpu, let donor, let donorRPU else { throw DonorShiftRequired(usesDonorMetadata: outputResolution.usesDonor && outputL5.isVariable) }
            do {
                let result = try service.alignment(baseCuts(rpu), donor: donorRPU, of: donor, runner: runner, log: log)
                shift = result.shift; shiftWarning = result.warning
            }
            catch is CancellationError { throw CancellationError() }
            catch { throw DonorShiftRequired(reason: error.localizedDescription, usesDonorMetadata: outputResolution.usesDonor && outputL5.isVariable) }
        }
        let rawCuts: SceneCuts
        switch options.cuts {
        case .donor:
            guard let donorRPU, let shift else { throw DoviRemuxerError(localized("Donor cuts require full Donor RPU and a shift.")) }
            rawCuts = try SceneCuts(service.cuts(donorRPU, runner: runner, log: log).frames.map { $0 - shift }.filter { $0 >= 0 && (frames == 0 || $0 < frames) })
        case .file(let file):
            guard let file else { throw DoviRemuxerError(localized("Choose a cuts file (TXT or EDL).")) }
            rawCuts = try SceneCuts.read(file, fps: String(fps))
        case .base:
            guard let rpu else { throw DoviRemuxerError(localized("No automatic cuts. Load TXT/EDL; Generate does not detect scenes from video.")) }
            rawCuts = try baseCuts(rpu)
        }
        guard !rawCuts.frames.isEmpty else { throw DoviRemuxerError(localized("Cuts are empty.")) }
        let cuts = try SceneCuts(Set(rawCuts.frames + [0]).sorted())
        if outputResolution.usesDonor, let donorRPU {
            let count = try service.summary(donorRPU, runner: runner, log: log).frames
            if !outputL5.isVariable {
                // The exported range ends at the Donor length. A constant applies to the whole Base.
                outputL5 = L5Configuration(area: try outputL5.segments(frames: count)[0].area)
            } else if let shift, frames > 0 {
                outputL5 = try outputL5.aligned(sourceFrames: count, frames: frames, shift: shift)
            }
        }
        let analysisL5 = analysisResolution?.configuration ?? outputL5
        for config in [outputL5, analysisL5] { try config.validate(width: video.width, height: video.height) }
        let mastering: MasteringDisplay?, masteringSource: String
        if let selected = options.mastering { mastering = selected; masteringSource = localized("Manually set MDL") }
        else { (mastering, masteringSource) = MasteringDisplay.detect(summary: summary, report: try service.mediaReport(source, runner: runner, log: log)) }
        var prepared = GeneratePrepared(prores: movie, video: video, rpu: rpu, summary: summary, frames: frames, fps: fps, fpsSource: fpsSource, mastering: mastering, masteringSource: masteringSource, cuts: cuts, outputL5: outputL5, analysisL5: analysisL5,
                                        outputL5Warning: outputResolution.warning, analysisL5Warning: analysisResolution?.warning)
        prepared.outputL5Source = outputResolution.source
        prepared.analysisL5Source = analysisResolution?.source ?? outputResolution.source
        prepared.donorRPU = donorRPU; prepared.donorShift = needsShift ? shift : nil; prepared.shiftWarning = shiftWarning; prepared.usesDonorL5 = outputResolution.usesDonor
        return try frames > 0 ? prepared.forAnalysis(frames: frames, validateRPUFrames: options.validateRPUFrames) : prepared
    }
}

public struct DonorShiftRequired: Error, LocalizedError {
    public var reason: String?
    public var usesDonorMetadata: Bool
    public init(reason: String? = nil, usesDonorMetadata: Bool = false) { self.reason = reason; self.usesDonorMetadata = usesDonorMetadata }
    public var errorDescription: String? {
        let message = localized("Set Donor shift or use Detect. Enter 0 explicitly when aligned.")
        return reason.map { $0 + " " + message } ?? message
    }
}
