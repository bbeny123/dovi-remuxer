import Foundation

public enum HybridOutput: String, CaseIterable, Sendable, Codable {
    case auto = "Auto", rpu = "RPU", hevc = "HEVC", mkv = "MKV", mp4 = "MP4"
    public var title: String {
        switch self {
        case .auto: localized("Auto")
        case .rpu: localized("RPU")
        case .hevc: localized("HEVC")
        case .mkv: localized("MKV")
        case .mp4: localized("MP4")
        }
    }
}
public enum RPUSync: String, CaseIterable, Sendable, Codable {
    case auto = "Auto", manual = "Manual"
    public var title: String {
        switch self {
        case .auto: localized("Auto")
        case .manual: localized("Manual")
        }
    }
}
public struct HybridOptions: Sendable, Codable, Equatable {
    public static let standardLevels = [3, 8, 9, 10, 11, 254]
    static let transferableLevels: Set<Int> = [1, 2, 3, 4, 8, 9, 10, 11, 254, 255]
    public static let generatedLevels = [1, 2, 3, 8, 9, 10, 11, 254]
    public var output = HybridOutput.auto
    public var wholeRPU = false
    public var useDonorRPU = true
    public var levels = standardLevels
    public var sync = RPUSync.auto
    public var shift = 0
    public var automaticShift: Int?
    public var fps = ""
    public var donorSources: [URL] = []
    public var fix = RPUFixOptions()
    public var remux: RemuxOptions
    public init(remux: RemuxOptions) { self.remux = remux }
    public init(input: URL, configuration: Configuration) {
        remux = RemuxOptions(input: input, configuration: configuration)
        remux.filename += ".Hybrid"
        fix.detection = configuration.l5Settings
    }
}

public struct HybridPlan: Sendable {
    private static let shiftRange = -999_999_999...999_999_999
    public let base: URL
    public let donor: URL?
    public let generatedRPU: URL?
    public let donorAsset: MediaAsset?
    private var metadataDonor: URL? { generatedRPU ?? (options.useDonorRPU ? donor : nil) }
    public let asset: MediaAsset?
    public let tracks: [Track]
    public let options: HybridOptions
    private let destination: URL?
    public init(base: URL, donor: URL? = nil, asset: MediaAsset? = nil, tracks: [Track] = [], options: HybridOptions, donorAsset: MediaAsset? = nil, generatedRPU: URL? = nil, destination: URL? = nil) throws {
        self.base = base; self.donor = donor; self.donorAsset = donorAsset; self.generatedRPU = generatedRPU; self.asset = asset; self.tracks = tracks; self.options = options
        self.destination = destination
        guard Self.baseTypes.contains(base.pathExtension.lowercased()), donor.map({ Self.donorTypes.contains($0.pathExtension.lowercased()) }) ?? true else { throw DoviRemuxerError(localized("Hybrid accepts video/HEVC/RPU as base and video/HEVC/RPU as donor.")) }
        guard asset?.dualTrackDV7 == nil, donorAsset?.dualTrackDV7 == nil else { throw DoviRemuxerError(DualTrackDV7.hybridMessage) }
        try options.fix.validate()
        guard Self.shiftRange.contains(options.shift),
              options.automaticShift.map(Self.shiftRange.contains) ?? true else { throw DoviRemuxerError(localized("Shift is too large.")) }
        if donor != nil, options.useDonorRPU, !options.wholeRPU {
            guard !options.levels.isEmpty, Set(options.levels).isSubset(of: HybridOptions.transferableLevels.union([5, 6])) else { throw DoviRemuxerError(localized("Invalid set of transfer levels.")) }
        }
        if let seconds = options.remux.sampleSeconds { _ = try MediaTime.timestamp(seconds); guard seconds > 0 else { throw DoviRemuxerError(localized("Sample duration must be positive.")) } }
        if !options.fps.isEmpty { _ = try MediaTime.fps(options.fps) }
        if resolvedOutput != .rpu, base.isRPU { throw DoviRemuxerError(localized("Standalone RPU can only produce RPU output.")) }
        if [.mkv, .mp4].contains(resolvedOutput), asset == nil { throw DoviRemuxerError(localized("MKV/MP4 output requires base video metadata.")) }
        if resolvedOutput != .rpu, let video = asset?.tracks.video, video.codec != "hevc" { throw DoviRemuxerError(localized("Hybrid video output requires an HEVC base.")) }
        if let asset, asset.url.resolvingSymlinksInPath() != base.resolvingSymlinksInPath() { throw DoviRemuxerError(localized("Metadata does not belong to the selected Hybrid base.")) }
        try validateBaseForRPUReplacement(profile: asset?.tracks.video?.dvProfile)
        _ = try outputURL()
    }
    public static let baseTypes: Set<String> = ["mkv", "mp4", "ts", "m2ts", "hevc", "bin", "rpu"]
    public static let donorTypes = baseTypes
    public var resolvedOutput: HybridOutput {
        Self.resolvedOutput(base: base, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset)
    }
    var outputHEVCColorFilter: String? {
        guard resolvedOutput == .hevc else { return nil }
        return asset?.tracks.video?.exportHEVCColorFilter
    }
    public static func resolvedOutput(base: URL, asset: MediaAsset?, tracks: [Track], options: HybridOptions, donorAsset: MediaAsset?) -> HybridOutput {
        if options.output != .auto { return options.output }
        if base.isRPU { return .rpu }
        if base.pathExtension.lowercased() == "hevc" { return .hevc }
        let video = asset?.tracks.video
        let profile = options.fix.convertP7.converts(video) ? 8 : video?.dvProfile
        let attachments = [asset, donorAsset].compactMap { $0 }.contains { $0.attachments.contains(where: \.selected) }
        return !options.wholeRPU && [5, 8].contains(profile ?? 0) && !tracks.contains(where: { $0.selected && ($0.lossless || $0.bitmap) }) && !attachments ? .mp4 : .mkv
    }
    var donorTimingForMux: Bool {
        guard let donor, [.mkv, .mp4].contains(resolvedOutput) else { return false }
        return tracks.contains { $0.selected && $0.kind != .video && options.donorSources.contains($0.source) }
            || options.remux.keepChapters && options.remux.chapterSource == donor && (donorAsset?.chapterCount ?? 0) > 0
    }
    public var sources: [URL] {
        Array(Set([base, donor, generatedRPU, options.fix.l5Mode == .file ? options.fix.l5File : nil, options.fix.editorFile].compactMap { $0 } + tracks.filter(\.selected).map(\.source))).sorted { $0.path < $1.path }
    }
    public func outputURL() throws -> URL {
        var directory = options.remux.outputDirectory
        if options.remux.createSubfolder {
            directory.appendPathComponent(try MediaName(base).subfolder(title: options.remux.title, keepYear: options.remux.keepYear), isDirectory: true)
        }
        let filename = [.mkv, .mp4].contains(resolvedOutput) ? options.remux.filename : base.lastPathComponent + ".Hybrid"
        let output = try destination ?? directory.appendingPathComponent(MediaName.safeComponent(filename) + (options.remux.sampleSeconds == nil ? "" : ".sample") + "." + (resolvedOutput == .rpu ? "bin" : resolvedOutput.rawValue.lowercased()))
        guard !sources.contains(where: { $0.resolvingSymlinksInPath() == output.resolvingSymlinksInPath() }) else { throw DoviRemuxerError(localized("Hybrid output would overwrite the source.")) }
        return output
    }
    public func task(tools: Tools, service: RPUService) throws -> JobTask {
        let sidecars = try originalRPUInputs(configuration: service.configuration)
        return try JobTask(kind: "Hybrid", input: base, sources: inputFiles() + sidecars.map { URL(fileURLWithPath: $0.path) }, outputs: outputFiles(), temp: options.remux.tempDirectory, duration: asset?.duration,
                           commands: [localized("RPU synchronization and fixes → \(resolvedOutput.title)"), localized("Exact dovi_tool and muxing commands appear in the log after preparing metadata.")]) { runner, log in
            try HybridJob(plan: self, tools: tools, service: service, runner: runner, log: log).run()
        }
    }
    public func outputFiles() throws -> [URL] {
        let output = try outputURL()
        return [output] + (try subtitleCopies()).filter { $0.source.resolvingSymlinksInPath() != $0.destination.resolvingSymlinksInPath() }.map(\.destination)
    }
    func checkSubtitleCopies(shift: Int, fps: String, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws {
        guard options.remux.copyExternalSRT, tracks.contains(where: { $0.selected && $0.isExternal && $0.kind == .subtitles }) else { return }
        let timeline = try donorTimingForMux && options.remux.sampleSeconds == nil ? baseTimeline(tools: tools, runner: runner, log: log) : nil
        let offset = try donorFrameOffset(shift: shift, fps: fps, baseTimeline: timeline)
        try checkSubtitleCopies(donorOffset: offset)
    }
    func checkSubtitleCopies(donorOffset: Double) throws {
        guard options.remux.copyExternalSRT, tracks.contains(where: { $0.selected && $0.isExternal && $0.kind == .subtitles }) else { return }
        for copy in try subtitleCopies(donorOffset: donorOffset) { try copy.checkExistingDestination() }
    }
    private func subtitleCopies(donorOffset: Double = 0) throws -> [SubtitleCopy] {
        guard [.mkv, .mp4].contains(resolvedOutput), let asset else { return [] }
        var mux = options.remux; mux.format = resolvedOutput == .mp4 ? .mp4 : .mkv
        for source in options.donorSources { mux.sourceOffsets[source.resolvingSymlinksInPath().path] = donorOffset }
        var video = Track(source: mux.tempDirectory.appendingPathComponent("preview.hevc"), index: 0, kind: .video, codec: "hevc")
        video.selected = true
        var request = RemuxRequest(asset: asset, tracks: [video] + tracks.filter { $0.kind != .video }, options: mux, additionalAssets: [donorAsset].compactMap { $0 })
        // Reserve stable output paths before the donor offset is known.
        request.includesEmptySampleSubtitleCopies = true
        return try request.plan().subtitles
    }
    public func inputFiles() throws -> [URL] {
        var sources = sources
        if let config = options.fix.editorFile, let source = try EditorJSON.sourceRPU(in: config) { sources.append(source) }
        return sources.sorted { $0.path < $1.path }
    }
}

public struct HybridPreview: Sendable {
    public let summary: RPUSummary
    public let frames: Int
    public let baseProfile: Int?
    public let convertsP7: Bool
    public let automaticShift: Int?
    package let shiftWarning: String?
    public let usesVariableDonorMetadata: Bool
    public let l5: L5Resolution
    package let l6: L6Resolution?
    package let usesOriginalTiming: Bool
    public var profileName: String { summary.profileName + (convertsP7 ? " → 8.1" : "") }
    public var losesEL: Bool { baseProfile == 7 && (summary.profile != 7 || convertsP7) }
}

public struct HybridPrepared: Sendable {
    public let fixed: RPUFixed
    public let summary: RPUSummary
    public let shift: Int
    public let matches: Int?
    public let automaticShift: Int?
    public let padded: Int
    public let trimmed: Int
    public let baseFrames: Int
    public let baseProfile: Int?
    public let unchangedBaseRPU: Bool
}

extension HybridPlan {
    func validateBaseForRPUReplacement(profile: Int?) throws {
        if resolvedOutput != .rpu, options.wholeRPU, metadataDonor != nil, profile == 5 {
            throw DoviRemuxerError(localized("Replace RPU on a Dolby Vision Profile 5 Base requires RPU output."))
        }
        if resolvedOutput != .rpu, options.wholeRPU, metadataDonor != nil, let base = asset?.tracks.video?.baseLayerHDR,
           let donor = donorAsset?.tracks.video?.baseLayerHDR, base != donor {
            throw DoviRemuxerError(localized("Base and Donor use different HDR formats (HDR10 and HLG). Replace RPU needs the same format."))
        }
    }

    static func fpsRate(_ override: String, detected: String?) throws -> String {
        if !override.isEmpty { return try MediaTime.fpsArgument(override) }
        return detected.flatMap { try? MediaTime.fpsArgument($0) } ?? "24000/1001"
    }

    package static func donorFPSWarning(base: String?, donor: String?) -> String? {
        guard let base, let donor, let baseFPS = try? MediaTime.fps(base), let donorFPS = try? MediaTime.fps(donor),
              abs(baseFPS - donorFPS) > 0.0001 else { return nil }
        return localized("Base and Donor have different frame rates. Donor audio, subtitles and chapters may drift.")
    }

    package static func rpuSampling(frameRate: String?, hasDonor: Bool, donorTimingForMux: Bool, minimumPrefixFrames: Int? = nil,
                                    options: HybridOptions) throws -> (basePrefix: RPUSample?, donor: RPUSample?, fullBase: Bool) {
        let fps = try MediaTime.fps(fpsRate(options.fps, detected: frameRate))
        guard fps <= 1000 else { throw DoviRemuxerError(localized("FPS above 1000 is not supported in Hybrid.")) }
        guard let seconds = options.remux.sampleSeconds else { return (nil, nil, false) }
        guard seconds.isFinite, seconds > 0, seconds < 10_000_000_000 else { throw DoviRemuxerError(localized("Invalid sample length.")) }
        let needsAlignment = options.sync == .auto && options.automaticShift == nil
        let fullBase = needsAlignment && hasDonor && (options.useDonorRPU || donorTimingForMux
            || options.fix.l5Mode == .donor || options.fix.l5Mode == .auto
            || options.fix.fixL6 && [.auto, .donor].contains(options.fix.l6Mode))
        let count = max(Int(ceil(seconds * fps)), minimumPrefixFrames ?? 0)
        let donorSample: RPUSample?
        if hasDonor, options.useDonorRPU, !needsAlignment {
            let shift = options.sync == .manual ? options.shift : options.automaticShift ?? 0
            guard shiftRange.contains(shift) else { throw DoviRemuxerError(localized("Shift is too large.")) }
            donorSample = .firstFrames(count + max(0, shift))
        } else { donorSample = nil }
        return (.firstFrames(count), donorSample, fullBase)
    }

    private var l5Video: URL? { base.isRPU ? nil : base }

    func detectSelectedL5(service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> L5Resolution? {
        guard options.fix.l5Mode == .detection else { return nil }
        return try service.resolveL5(base: nil, donor: nil, video: l5Video, options: options.fix, runner: runner, log: log)
    }

    private struct Synchronization {
        var shift: Int
        var automaticShift: Int?
        var matches: Int?
        var warning: String?
        var padded = 0, trimmed = 0

        mutating func apply(_ alignment: SceneCuts.Alignment) {
            shift = alignment.shift
            automaticShift = alignment.shift
            matches = alignment.matches
            warning = alignment.warning
        }
    }

    private struct Inputs {
        let originalBase: URL?, baseRPU: URL?, donorRPU: URL?
        let baseSummary: RPUSummary?
        let sampledBase: Bool, syncDonor: Bool
        let sampleLimit: Int?, frameCount: Int
        let sync: Synchronization
        let l5: L5Resolution?, constantDonorL5: L5Configuration?
        let usesVariableDonorMetadata: Bool

        var outputFrames: Int { min(frameCount, sampleLimit ?? frameCount) }
        var trim: RPUSample? { outputFrames < frameCount ? .firstFrames(outputFrames) : nil }
    }

    private func inputs(service: RPUService, allowExtraction: Bool, decodedBaseFrames: Int? = nil, validateRPUFrames: Bool = true,
                        videoSampleFrames: Int? = nil, baseHasNoEmbeddedRPU: Bool = false, extractedDonor: FileStamp? = nil,
                        detectedL5: L5Resolution? = nil, runner: ToolRunner, log: @escaping LogSink) throws -> Inputs {
        try DualTrackDV7.requireSingleTrack(base, asset: asset, service: service, runner: runner, log: log)
        if let donor { try DualTrackDV7.requireSingleTrack(donor, asset: donorAsset, service: service, runner: runner, log: log) }
        if let decodedBaseFrames, decodedBaseFrames <= 0 { throw DoviRemuxerError(localized("Invalid decoded base frame count.")) }
        for stamp in Set(((asset?.tracks ?? []) + tracks).compactMap(\.sourceStamp)) {
            guard try FileStamp(URL(fileURLWithPath: stamp.path)) == stamp else { throw DoviRemuxerError(localized("Input changed since metadata was read. Reload it.")) }
        }
        var l5 = try detectedL5 ?? detectSelectedL5(service: service, runner: runner, log: log)
        let frameRate = asset?.tracks.video?.frameRate
        let sampling = try Self.rpuSampling(frameRate: frameRate, hasDonor: donor != nil && generatedRPU == nil,
                                           donorTimingForMux: donorTimingForMux, minimumPrefixFrames: videoSampleFrames, options: options)
        // Auto sync needs full cuts. Known shifts only need enough presentation frames to cover the sample.
        let automaticShift = options.sync == .auto ? options.automaticShift : nil
        let needsAlignment = options.sync == .auto && automaticShift == nil
        let full = metadataDonor != nil && generatedRPU == nil && needsAlignment
        let sampleLimit = videoSampleFrames ?? sampling.basePrefix?.frames
        let outputDirectory = try outputURL().deletingLastPathComponent()
        // A Donor L5 fallback may require full cuts. During Run, start with the prefix
        // unless alignment is mandatory or the full Base RPU is already available.
        let useFullBase = sampling.fullBase && (full || !allowExtraction || service.cachedExtraction(base, outputDirectory: outputDirectory) != nil)
        // A sample must read the same Original RPU as a full run, including one beside the source.
        func prefix(_ source: URL, _ sample: RPUSample?) throws -> RPUSample? {
            guard sample != nil else { return nil }
            return try service.existingOriginal(source, outputDirectory: outputDirectory, runner: runner, log: log) == nil ? sample : nil
        }
        let baseSample = try useFullBase ? nil : prefix(base, sampling.basePrefix)
        var baseRPU: URL?
        do {
            if baseHasNoEmbeddedRPU {
                baseRPU = try service.existingOriginal(base, outputDirectory: outputDirectory, runner: runner, log: log)
                if baseRPU == nil { throw NoRPUMetadata() }
            } else {
                baseRPU = try service.extract(base, sample: baseSample, outputDirectory: outputDirectory,
                                              allowExtraction: allowExtraction, runner: runner, log: log)
            }
        }
        catch is NoRPUMetadata { if metadataDonor == nil || !options.wholeRPU { throw DoviRemuxerError(localized("Base has no RPU. Use the full donor RPU or choose a Dolby Vision base.")) } }
        if metadataDonor != nil, generatedRPU == nil, needsAlignment, baseRPU == nil { throw DoviRemuxerError(localized("Auto sync requires base cuts. Enter the shift manually.")) }
        let originalBase = baseRPU
        let originalBaseSummary = try baseRPU.map { try service.summary($0, runner: runner, log: log) }
        try validateBaseForRPUReplacement(profile: originalBaseSummary?.profile)
        if let decodedBaseFrames, let originalBaseSummary, decodedBaseFrames != originalBaseSummary.frames {
            guard !validateRPUFrames, let original = baseRPU else { throw DoviRemuxerError(localized("Decoded base and its RPU have different frame counts.")) }
            baseRPU = try service.sync(original, baseFrames: decodedBaseFrames, shift: 0, runner: runner, log: log)
            let difference = decodedBaseFrames - originalBaseSummary.frames
            log(LogEvent(job: base.lastPathComponent, stage: localized("RPU length"), source: base, level: .warning,
                         message: difference > 0 ? localized("Appended \(difference) copies of the last RPU; video is unchanged.") : localized("Removed \(-difference) trailing RPU frames; video is unchanged.")))
        }
        if allowExtraction, !full, let sampleLimit, let value = baseRPU, let originalBaseSummary, originalBaseSummary.frames > sampleLimit {
            baseRPU = try service.extract(value, sample: .firstFrames(sampleLimit), runner: runner, log: log)
        }
        let frameCount: Int
        if let decodedBaseFrames { frameCount = min(decodedBaseFrames, sampleLimit ?? decodedBaseFrames) }
        else if let originalBaseSummary { frameCount = full ? originalBaseSummary.frames : min(originalBaseSummary.frames, sampleLimit ?? originalBaseSummary.frames) }
        else if let videoSampleFrames { frameCount = videoSampleFrames }
        else {
            let count: Int
            do { count = try service.videoFrameCount(base, firstFrames: sampling.basePrefix?.frames, runner: runner, log: log) }
            catch is VideoScanRequired where allowExtraction { count = try service.countVideoFrames(base, runner: runner, log: log) }
            frameCount = min(count, sampleLimit ?? count)
        }
        if sampleLimit == nil, needsAlignment, generatedRPU == nil, metadataDonor != nil || donorTimingForMux,
           [.auto, .base].contains(options.fix.l5Mode), let baseRPU {
            _ = try service.activeAreaIfPresent(baseRPU, alongside: [.cuts], runner: runner, log: log)
        }
        var donorRPU: URL?, syncDonor = false
        var sync = Synchronization(shift: options.sync == .manual ? options.shift : automaticShift ?? 0, automaticShift: automaticShift)
        if let donor = metadataDonor {
            let source = try extractedDonor.map { URL(fileURLWithPath: $0.path) }
                ?? service.extract(donor, sample: prefix(donor, sampling.donor), outputDirectory: outputDirectory,
                                   allowExtraction: allowExtraction, runner: runner, log: log)
            let donorCount = try service.summary(source, runner: runner, log: log).frames
            if generatedRPU != nil { sync.shift = 0 }
            else if needsAlignment {
                guard let baseRPU else { throw DoviRemuxerError(localized("Auto sync requires base cuts. Enter the shift manually.")) }
                let result = try service.alignment(service.cuts(baseRPU, runner: runner, log: log), donor: source, of: donor, runner: runner, log: log)
                sync.apply(result)
            }
            let common = try SceneCuts.commonRange(baseFrames: frameCount, donorFrames: donorCount, shift: sync.shift, trim: 0)
            let overlap = common.count
            sync.padded = frameCount - overlap; sync.trimmed = donorCount - overlap
            donorRPU = source; syncDonor = true
        }
        let mode = options.fix.l5Mode
        let resolveEarly = !allowExtraction || mode == .auto && (metadataDonor != nil || options.fix.editorFile != nil)
        let readBase = mode == .base && resolveEarly || mode == .auto && (resolveEarly || donor != nil)
        let baseArea = try readBase ? service.alignedArea(baseRPU, frames: min(frameCount, sampleLimit ?? frameCount), runner: runner, log: log) : nil
        let needsDonorL5 = mode == .donor || mode == .auto && baseArea?.hasNonzeroArea != true
        var constantDonorL5: L5Configuration?
        var usesVariableDonorMetadata = false
        if generatedRPU == nil, !options.useDonorRPU, let donor {
            var donorL6 = options.fix.fixL6 && [.auto, .donor].contains(options.fix.l6Mode)
            if donorL6, options.fix.l6Mode == .auto, let baseRPU {
                donorL6 = try !service.level6(baseRPU, runner: runner, log: log).value.complete
            }
            if needsDonorL5 || donorL6 || donorTimingForMux && needsAlignment {
                var actual: URL?
                do { actual = try service.extract(donor, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log) }
                catch is NoRPUMetadata { if needsAlignment && donorTimingForMux { throw DonorShiftRequired() } }
                let area = try needsDonorL5 ? actual.flatMap { try service.activeAreaIfPresent($0, runner: runner, log: log) } : nil
                let variableL6 = try donorL6 && actual.map { try service.level6($0, runner: runner, log: log).variable } == true
                usesVariableDonorMetadata = area?.isVariable == true || variableL6
                if let actual, let area, !area.isVariable {
                    let count = try service.summary(actual, runner: runner, log: log).frames
                    if let segments = try? area.segments(frames: count), segments.count == 1 {
                        // The exported range ends at the Donor length. A constant applies to the whole Base.
                        constantDonorL5 = L5Configuration(area: segments[0].area)
                    }
                }
                if needsAlignment, donorTimingForMux || usesVariableDonorMetadata {
                    guard let actual else { throw DonorShiftRequired(usesDonorMetadata: usesVariableDonorMetadata) }
                    let fullBase = try service.extract(base, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log)
                    do {
                        let result = try service.alignment(service.cuts(fullBase, runner: runner, log: log), donor: actual, of: donor, runner: runner, log: log)
                        sync.apply(result)
                    }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw DonorShiftRequired(reason: error.localizedDescription, usesDonorMetadata: usesVariableDonorMetadata) }
                }
                let alignL5 = needsDonorL5 && constantDonorL5 == nil
                if let actual, alignL5 || donorL6 {
                    syncDonor = alignL5 || variableL6
                    donorRPU = actual
                }
            }
        }
        if resolveEarly, l5 == nil {
            let donorArea = try needsDonorL5 ? constantDonorL5 ?? donorAreaForL5(donorRPU, frames: frameCount, shift: sync.shift,
                sampled: sampling.donor != nil && baseRPU != nil, service: service, allowExtraction: allowExtraction,
                outputDirectory: outputDirectory, runner: runner, log: log) : nil
            l5 = try service.resolveL5(base: baseArea, donor: donorArea, video: l5Video, options: options.fix, runner: runner, log: log)
        }
        return Inputs(originalBase: originalBase, baseRPU: baseRPU, donorRPU: donorRPU, baseSummary: originalBaseSummary,
                      sampledBase: baseSample != nil, syncDonor: syncDonor, sampleLimit: sampleLimit, frameCount: frameCount,
                      sync: sync, l5: l5, constantDonorL5: constantDonorL5, usesVariableDonorMetadata: usesVariableDonorMetadata)
    }

    private func donorAreaForL5(_ source: URL?, frames: Int, shift: Int, sampled: Bool, service: RPUService,
                                allowExtraction: Bool, outputDirectory: URL?, runner: ToolRunner, log: @escaping LogSink) throws -> L5Configuration? {
        let area = try service.alignedArea(source, frames: frames, shift: shift, runner: runner, log: log)
        // Auto Sync selects L5 over the overlap of the full sources. A nonzero
        // prefix already proves that Donor wins, even with a remembered shift.
        guard sampled, options.sync == .auto, options.fix.l5Mode == .auto, area?.hasNonzeroArea != true, let donor else { return area }
        let fullDonor = try service.extract(donor, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log)
        guard try service.activeAreaIfPresent(fullDonor, runner: runner, log: log)?.hasNonzeroArea == true else { return area }
        let fullBase = try service.extract(base, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log)
        let count = try service.summary(fullBase, runner: runner, log: log).frames
        return try service.alignedArea(fullDonor, frames: count, shift: shift, runner: runner, log: log)
    }

    private func fixes(sample: Bool) -> RPUFixOptions {
        var fixes = options.fix
        if sample { fixes.lastCut = false }
        return fixes
    }

    package func preview(service: RPUService, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> HybridPreview {
        let input = try inputs(service: service, allowExtraction: false, runner: runner, log: log)
        let frames = input.outputFrames
        guard let source = (options.wholeRPU ? input.donorRPU : nil) ?? input.baseRPU else {
            throw DoviRemuxerError(localized("No RPU to prepare."))
        }
        let summary = try service.summary(source, runner: runner, log: log)
        let fix = fixes(sample: input.sampleLimit != nil)
        if fix.editorFile == nil { try fix.validate(frames: frames) }
        guard let l5 = input.l5 else { throw DoviRemuxerError(localized("No RPU to prepare.")) }
        let l6 = try options.fix.fixL6 ? service.resolveL6(source, base: input.baseRPU, donor: input.donorRPU,
            baseVideo: l5Video, donorVideo: donor, outputDirectory: outputURL().deletingLastPathComponent(),
            options: options.fix, allowExtraction: false, donorShift: input.sync.shift, frames: frames, runner: runner, log: log) : nil
        // A direct remux keeps Base timestamps even with an explicit FPS override.
        let checkTiming = donorTimingForMux && !options.fps.isEmpty && !options.useDonorRPU && fix.editorFile == nil
            && input.sampleLimit == nil && base.pathExtension.lowercased() != "hevc"
        let usesOriginalTiming = try checkTiming && service.isFullExtraction(FileStamp(source), from: base)
            && service.fixEdits(source, frames: frames, options: fix, includeConsecutiveEndCuts: true,
                                l5Segments: l5.configuration?.segments(frames: frames), l6: l6?.value, runner: runner, log: log).isEmpty
        return HybridPreview(summary: summary, frames: frames, baseProfile: input.baseSummary?.profile,
                             convertsP7: fix.convertP7.converts(profile: summary.profile, layer: summary.enhancementLayer),
                             automaticShift: input.sync.automaticShift, shiftWarning: input.sync.warning, usesVariableDonorMetadata: input.usesVariableDonorMetadata, l5: l5, l6: l6, usesOriginalTiming: usesOriginalTiming)
    }

    public func prepare(service: RPUService, decodedBaseFrames: Int? = nil, validateRPUFrames: Bool = true,
                        videoSampleFrames: Int? = nil, baseHasNoEmbeddedRPU: Bool = false, extractedDonor: FileStamp? = nil,
                        detectedL5: L5Resolution? = nil,
                        runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> HybridPrepared {
        let input = try inputs(service: service, allowExtraction: true, decodedBaseFrames: decodedBaseFrames, validateRPUFrames: validateRPUFrames,
                               videoSampleFrames: videoSampleFrames, baseHasNoEmbeddedRPU: baseHasNoEmbeddedRPU, extractedDonor: extractedDonor,
                               detectedL5: detectedL5, runner: runner, log: log)
        let baseRPU = input.baseRPU, originalBaseSummary = input.baseSummary, frameCount = input.frameCount
        let shift = input.sync.shift, sampleLimit = input.sampleLimit, constantDonorL5 = input.constantDonorL5
        let outputDirectory = try outputURL().deletingLastPathComponent()
        let fixDonor = try input.donorRPU.map { source in
            input.syncDonor ? try service.sync(source, baseFrames: frameCount, shift: shift, runner: runner, log: log) : source
        }
        let aligned = metadataDonor == nil ? nil : fixDonor
        guard var prepared = (options.wholeRPU ? aligned : nil) ?? baseRPU else { throw DoviRemuxerError(localized("No RPU to prepare.")) }
        let trim = input.trim
        let fixBase = try trim.flatMap { sample in
            try baseRPU.map { try service.extract($0, sample: sample, runner: runner, log: log) }
        } ?? baseRPU
        if let aligned, !options.wholeRPU {
            prepared = try service.edit(prepared, json: JSONSerialization.data(withJSONObject: ["source_rpu": aligned.path, "rpu_levels": options.levels, "allow_cmv4_transfer": true]), runner: runner, log: log)
        }
        // GUI edits use the numbering of the synchronized sample.
        if let trim { prepared = try service.extract(prepared, sample: trim, runner: runner, log: log) }
        // Whole RPU already contains the synchronized sample. Level transfer
        // retains the full aligned Donor, so trim its variable L6 lazily.
        let donorForFix = generatedRPU == nil ? (options.wholeRPU ? prepared : fixDonor) : nil
        let l6Shift: Int?
        if generatedRPU != nil { l6Shift = donorTimingForMux ? options.shift : nil }
        else { l6Shift = trim != nil && !options.wholeRPU ? 0 : nil }
        let fixed = try service.fixed(prepared, base: fixBase, donor: donorForFix,
                                      baseVideo: l5Video, donorVideo: donor, outputDirectory: outputDirectory,
                                      options: fixes(sample: sampleLimit != nil),
                                      includeConsecutiveEndCuts: sampleLimit == nil,
                                      donorL5: constantDonorL5,
                                      donorL6Shift: l6Shift,
                                      resolvedL5: input.l5,
                                      runner: runner, log: log)
        let summary = try service.summary(fixed.rpu, runner: runner, log: log)
        // Sampling creates copy URLs. Profile 5 still permits remuxing when no edits were applied.
        let unchangedProfile5Sample = originalBaseSummary?.profile == 5 && sampleLimit != nil
            && !options.useDonorRPU && generatedRPU == nil && decodedBaseFrames == nil && fixed.rpu == prepared
        let unchangedBaseRPU = !options.useDonorRPU && !baseHasNoEmbeddedRPU && (input.originalBase.map { source in
            guard source == fixed.rpu || unchangedProfile5Sample else { return false }
            if input.sampledBase { return true }
            guard let stamp = source == fixed.rpu ? fixed.file : try? FileStamp(source) else { return false }
            return service.isFullExtraction(stamp, from: base)
        } ?? false)
        if resolvedOutput != .rpu {
            let expected = input.outputFrames
            guard summary.frames == expected else { throw DoviRemuxerError(localized("Edited RPU has \(summary.frames) frames, but video output requires \(expected). Change the JSON or choose RPU output.")) }
            let remuxBase = unchangedBaseRPU && [.mkv, .mp4].contains(resolvedOutput) && base.pathExtension.lowercased() != "hevc"
            guard summary.profile != 5 || remuxBase else {
                throw DoviRemuxerError(localized("Profile 5 RPU injection is blocked. Use level transfer or RPU output."))
            }
            if summary.profile == 7, originalBaseSummary?.profile != 7 {
                throw DoviRemuxerError(localized("Profile 7 RPU requires a Profile 7 Base with an enhancement layer. Convert RPU to Profile 8 or choose level transfer."))
            }
            if resolvedOutput == .mp4, summary.profile == 7 { throw DoviRemuxerError(localized("DV Profile 7 requires MKV.")) }
        }
        let result = HybridPrepared(fixed: fixed, summary: summary, shift: generatedRPU == nil ? shift : options.shift, matches: input.sync.matches, automaticShift: input.sync.automaticShift,
                                    padded: input.sync.padded, trimmed: input.sync.trimmed, baseFrames: frameCount, baseProfile: originalBaseSummary?.profile,
                                    unchangedBaseRPU: unchangedBaseRPU)
        log(LogEvent(job: base.lastPathComponent, stage: "Hybrid RPU", source: base, level: .success, message: localized("\(summary.profileName) · shift \(shift) · RPU trimmed \(input.sync.trimmed) · RPU added \(input.sync.padded)")))
        log(LogEvent(job: base.lastPathComponent, stage: "L5", source: base, level: fixed.l5Warning ? .warning : .success, message: fixed.l5Source))
        if let l6 = fixed.l6 { log(LogEvent(job: base.lastPathComponent, stage: "L6", source: base, level: .success, message: l6.text + " · " + fixed.l6Source)) }
        guard try FileStamp(fixed.rpu) == fixed.file else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
        return result
    }
}
