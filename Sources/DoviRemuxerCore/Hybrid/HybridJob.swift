import Foundation

public struct HybridJob: Sendable {
    public let plan: HybridPlan
    public let tools: Tools
    public let service: RPUService
    public let runner: ToolRunner
    public let log: LogSink
    public init(plan: HybridPlan, tools: Tools, service: RPUService, runner: ToolRunner, log: @escaping LogSink = { _ in }) {
        self.plan = plan; self.tools = tools; self.service = service; self.runner = runner; self.log = log
    }
    public func run() throws -> [URL] {
        let outputs = try plan.outputFiles()
        _ = try run(outputs: outputs)
        return outputs
    }
    // Generate supplies its original recipe, independent of temporary RPU/L5 files.
    func run(outputs: [URL], decodedBaseFrames: Int? = nil, validateRPUFrames: Bool = true, baseHasNoEmbeddedRPU: Bool = false,
             generation: String? = nil, baseHEVC: FileStamp? = nil, generatedStamp: FileStamp? = nil, resumeOnly: Bool = false, automaticShift: Int? = nil,
             additionalInputs: [FileStamp] = [], resumeFiles: [FileStamp] = [], preserveBaseTiming: Bool? = nil) throws -> [FileStamp] {
        let automaticShift = automaticShift ?? (plan.options.sync == .auto ? plan.options.automaticShift : nil)
        let knownShift = plan.options.sync == .manual ? plan.options.shift : automaticShift
        let muxesContainer = [.mkv, .mp4].contains(plan.resolvedOutput)
        // An FPS override applies to the shift only if the fixes turn out to replace the Base video.
        let knowsTiming = plan.options.useDonorRPU || plan.options.fps.isEmpty || plan.base.pathExtension.lowercased() == "hevc"
        let muxDonorTracks = muxesContainer ? plan.donorAsset?.tracks ?? [] : []
        for stamp in Set(((plan.asset?.tracks ?? []) + muxDonorTracks + plan.tracks).compactMap(\.sourceStamp)) {
            guard try FileStamp(stamp.url) == stamp else { throw DoviRemuxerError(localized("Input changed since metadata was read. Reload it before Hybrid.")) }
        }
        let allInputs = try plan.inputFiles()
        let originalRPUs = try generation == nil ? plan.originalRPUInputs(configuration: service.configuration) : []
        let inputs = allInputs.filter { generation == nil || $0 != plan.generatedRPU && $0 != plan.options.fix.l5File }
        let stamps = try inputs.map(FileStamp.init)
        if plan.options.remux.sampleSeconds == nil { for input in stamps { try RemuxMux.checkContainerLength(input) } }
        let store = try plan.workingStore(), recipe = try generation ?? plan.workingRecipe(originalRPUs: originalRPUs)
        guard try plan.inputFiles() == allInputs else { throw DoviRemuxerError(localized("Input file changed since the job started.")) }
        let workspace = try TaskWorkspace(input: plan.base, kind: "hybrid", root: plan.options.remux.tempDirectory, runner: runner, log: log,
            additionalInputs: additionalInputs + stamps + originalRPUs)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Settings: Encodable { let options: HybridOptions; let tracks: [Track]; let attachments: [Int]; let donorAttachments: [Int]; let recipe: String }
        var options = plan.options
        options.remux = options.remux.normalizedCheckpointDirectories
        let values = Settings(options: options, tracks: plan.tracks, attachments: plan.asset?.attachments.filter(\.selected).map(\.id) ?? [],
                              donorAttachments: plan.donorAsset?.attachments.filter(\.selected).map(\.id) ?? [], recipe: recipe)
        let version = Self.outputMuxVersion(plan.resolvedOutput)
        let settings = version + String(decoding: try encoder.encode(values), as: UTF8.self)
        // Generate passes a resolved analysis FPS even when the final video uses Base timing.
        let preserveTiming = (preserveBaseTiming ?? plan.options.fps.isEmpty) && plan.options.remux.sampleSeconds == nil
            && muxesContainer && plan.base.pathExtension.lowercased() != "hevc"
        func checkResume(_ files: [FileStamp]) throws {
            guard resumeFiles.isEmpty || files == resumeFiles else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
        }
        func checkBasePreroll() throws {
            if muxesContainer, plan.options.remux.sampleSeconds == nil {
                try VideoTimestamps.validateMP4Preroll(plan.base, tools: tools, runner: runner, log: log)
            }
        }
        var temporary: [URL] = []
        return try workspace.delegatedStage("Hybrid output", inputs: inputs, settings: settings, outputs: outputs, removing: { temporary }) { files in
            for cached in try plan.resumeArtifacts(generation: recipe) where try service.reusableWorkingFile(cached, runner: runner, log: log) {
                try checkResume(cached.files)
                if cached.kind == .hybridHEVC { try checkBasePreroll() }
                let metadata = try accepted(cached, store: store, recipe: recipe, workspace: workspace, automaticShift: automaticShift)
                let result = try finish(video: cached.url, isMKV: cached.kind == .muxMKV, metadata: metadata, outputs: files,
                                     store: store, recipe: recipe, workspace: workspace, expected: cached.files, preserveTiming: preserveTiming)
                temporary = result.temporary.filter(workspace.owns)
                return result.files
            }
            if muxesContainer, knowsTiming, let knownShift {
                try plan.checkSubtitleCopies(shift: knownShift, fps: fpsRate(), tools: tools, runner: runner, log: log)
            }
            if plan.options.useDonorRPU { try checkBasePreroll() }
            var metadata: WorkingFileMetadata
            var convertEdits: Data?
            let rpu: URL
            let rpuStamp: FileStamp
            if let cached = try service.reusableWorkingFile(.finalRPU, recipe: recipe, in: store, runner: runner, log: log) {
                try checkResume(cached.files)
                metadata = try accepted(cached, store: store, recipe: recipe, workspace: workspace, automaticShift: automaticShift)
                rpu = cached.url; rpuStamp = cached.files[0]
            } else {
                guard !resumeOnly else { throw DoviRemuxerError(localized("The cached working file is no longer available. Review Working files and start again.")) }
                let detectedL5 = try plan.detectSelectedL5(service: service, runner: runner, log: log)
                let extractedDonor: FileStamp? = if generation == nil, !baseHasNoEmbeddedRPU {
                    try copyBaseWhileExtractingRPU(store: store, recipe: recipe, workspace: workspace, preserveTiming: preserveTiming)
                } else { nil }
                let resolved = try workspace.withInputs([generatedStamp, extractedDonor].compactMap { $0 }) {
                    let prepared = try plan.prepare(service: service, decodedBaseFrames: decodedBaseFrames, validateRPUFrames: validateRPUFrames,
                                                    videoSampleFrames: sampleVideoFrames(), baseHasNoEmbeddedRPU: baseHasNoEmbeddedRPU,
                                                    extractedDonor: extractedDonor, detectedL5: detectedL5, runner: runner, log: log)
                    convertEdits = prepared.convertEdits
                    let detected = automaticShift ?? prepared.automaticShift
                    var metadata = WorkingFileMetadata(profile: prepared.summary.profile, frames: prepared.summary.frames,
                                                       automaticShift: detected, baseProfile: prepared.baseProfile,
                                                       fps: generation == nil ? nil : try fpsRate(), unchangedBaseRPU: prepared.unchangedBaseRPU)
                    if plan.options.sync == .auto, plan.donorTimingForMux, metadata.automaticShift == nil {
                        metadata.automaticShift = try donorShiftForMux()
                    }
                    let rpu = plan.resolvedOutput == .rpu ? files[0] : try store.path(.finalRPU, recipe: recipe)
                    let stamps = try workspace.withInputs([prepared.fixed.file]) {
                        try workspace.stage("Final RPU", inputs: [prepared.fixed.rpu], settings: recipe, outputs: [rpu]) { staging in
                            try FileManager.default.copyItem(at: prepared.fixed.rpu, to: staging[0])
                        }
                    }
                    let stamp = stamps[0]
                    try store.remember(.finalRPU, recipe: recipe, files: [stamp], owned: true, metadata: metadata)
                    return (rpu: rpu, stamp: stamp, metadata: metadata)
                }
                rpu = resolved.rpu; rpuStamp = resolved.stamp; metadata = resolved.metadata
                if plan.resolvedOutput == .rpu { return [rpuStamp] }
            }
            if plan.resolvedOutput == .rpu {
                return try workspace.withInputs([rpuStamp]) {
                    let copies = try workspace.stage("Hybrid RPU", inputs: [rpu], outputs: files) { try FileManager.default.copyItem(at: rpu, to: $0[0]) }
                    try store.remember(.finalRPU, recipe: recipe, files: copies, owned: true, metadata: metadata)
                    return copies
                }
            }
            // Preserve the direct-remux path on retry, even without the earlier Original RPU.
            if metadata.unchangedBaseRPU, muxesContainer, plan.base.pathExtension.lowercased() != "hevc",
               metadata.profile == 5 || plan.options.remux.sampleSeconds == nil {
                if metadata.profile == 5, plan.options.remux.sampleSeconds != nil {
                    let sampled = try copyProfile5Sample(metadata: metadata, store: store, recipe: recipe, workspace: workspace)
                    let result = try finish(video: sampled.file.url, isMKV: sampled.isMKV, metadata: metadata, outputs: files,
                                            store: store, recipe: recipe, workspace: workspace, expected: [sampled.file])
                    temporary = result.temporary.filter(workspace.owns)
                    return result.files
                }
                return try finish(video: plan.base, isMKV: true, metadata: metadata, outputs: files, store: store, recipe: recipe, workspace: workspace).files
            }
            guard metadata.profile != 5 else { throw DoviRemuxerError(localized("Profile 5 RPU injection is blocked. Use level transfer or RPU output.")) }
            if metadata.profile == 7, metadata.baseProfile != 7 { throw DoviRemuxerError(localized("Profile 7 RPU requires a Profile 7 Base with an enhancement layer.")) }
            if plan.resolvedOutput == .mp4, metadata.profile == 7 { throw DoviRemuxerError(localized("DV Profile 7 requires MKV.")) }
            if plan.resolvedOutput == .hevc, plan.options.remux.sampleSeconds == nil, metadata.unchangedBaseRPU {
                let isRaw = plan.base.pathExtension.lowercased() == "hevc"
                if try isRaw || store.candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(recipe, losesEL: false)).isEmpty {
                    return try finish(video: plan.base, isMKV: !isRaw, metadata: metadata, outputs: files, store: store,
                                      recipe: recipe, workspace: workspace, expected: [rpuStamp]).files
                }
            }
            if muxesContainer, !knowsTiming || knownShift == nil {
                let shift = try knownShift ?? metadata.automaticShift ?? donorShiftForMux()
                try plan.checkSubtitleCopies(shift: shift, fps: fpsRate(), tools: tools, runner: runner, log: log)
            }
            // Base mode can only tell it needs a rebuild after applying the RPU rules.
            if !plan.options.useDonorRPU { try checkBasePreroll() }
            let video = plan.resolvedOutput == .hevc ? files[0] : try store.path(.hybridHEVC, recipe: recipe)
            let losesEL = metadata.baseProfile == 7 && metadata.profile != 7
            let videoStamps: [FileStamp]
            var rawToRemove: URL?
            if preserveTiming, let convertEdits, let converted = try convertBase(edits: convertEdits, output: video, metadata: metadata, losesEL: losesEL,
                                                                                 store: store, recipe: recipe, workspace: workspace) {
                videoStamps = [converted.file]
                metadata.bitstreamHDR = converted.hdr
            } else {
                let (rawStamp, hdr) = try rawHEVC(metadata: metadata, losesEL: losesEL, reusedBL: baseHEVC, store: store, recipe: recipe,
                                                  workspace: workspace, preserveTiming: preserveTiming)
                let raw = rawStamp.url
                let injectionInputs = Set([plan.base, rpu, raw]).sorted { $0.path < $1.path }
                videoStamps = try workspace.withInputs([rpuStamp, rawStamp]) {
                    try workspace.stage("HEVC inject", inputs: injectionInputs, settings: recipe, outputs: [video]) { destination in
                        try service.inject(rpu, into: raw, output: destination[0], source: plan.base, runner: runner, log: log)
                    }
                }
                metadata.bitstreamHDR = hdr
                rawToRemove = raw
            }
            metadata.appliedHEVCColorFilter = plan.outputHEVCColorFilter
            try store.remember(.hybridHEVC, recipe: recipe, files: videoStamps, owned: true, metadata: metadata)
            if let rawToRemove, workspace.owns(rawToRemove) { try workspace.removeTemporary(rawToRemove) }
            if plan.resolvedOutput == .hevc { return videoStamps }
            let result = try finish(video: video, isMKV: false, metadata: metadata, outputs: files, store: store, recipe: recipe,
                                    workspace: workspace, expected: videoStamps, preserveTiming: preserveTiming)
            temporary = result.temporary.filter(workspace.owns)
            return result.files
        }
    }
    func fpsRate() throws -> String {
        try HybridPlan.fpsRate(plan.options.fps, detected: plan.asset?.tracks.video?.frameRate)
    }
    func muxRequest(video: URL, profile: Int?, frameRate: String, donorOffset: Double, output: URL) throws -> RemuxRequest {
        guard var asset = plan.asset else { throw DoviRemuxerError(localized("No base video metadata.")) }
        var options = plan.options.remux
        for source in plan.options.donorSources { options.sourceOffsets[source.resolvingSymlinksInPath().path] = donorOffset }
        if plan.donorTimingForMux, let donor = plan.donorAsset?.tracks.video {
            let timing = try plan.videoTimeline(donor, tools: tools, runner: runner, log: log)
            let absoluteOffset = donorOffset - timing.firstFrame
            // Embedded streams are rebased by the muxer. SRT files start from Donor frame zero.
            options.sourceOffsets[donor.source.resolvingSymlinksInPath().path] = absoluteOffset + timing.muxOrigin + timing.sourceOffset
            if options.chapterSource == donor.source { options.chapterTimestampOffset = absoluteOffset }
        }
        options.format = plan.resolvedOutput == .mp4 ? .mp4 : .mkv
        options.outputDirectory = output.deletingLastPathComponent()
        options.createSubfolder = false
        let name = output.deletingPathExtension().lastPathComponent
        options.filename = options.sampleSeconds != nil && name.hasSuffix(".sample") ? String(name.dropLast(7)) : name

        var track: Track
        let original = asset.tracks.video
        if video == plan.base, let original {
            track = original
        } else {
            track = Track(source: video, index: 0, kind: .video, codec: "hevc")
            if let original {
                track.title = original.title; track.language = original.language; track.isExternal = true
                track.forced = original.forced
            }
        }
        track.selected = true
        track.isDefault = true
        track.mkvID = video == plan.base ? track.mkvID : 0
        track.dvProfile = profile
        track.frameRate = frameRate
        track.sourceStamp = try? FileStamp(video)
        if let first = asset.tracks.firstIndex(where: { $0.kind == .video }) { asset.tracks[first].frameRate = frameRate }

        var request = RemuxRequest(asset: asset, tracks: [track] + plan.tracks.filter { $0.kind != .video }, options: options, additionalAssets: [plan.donorAsset].compactMap { $0 })
        request.includesEmptySampleSubtitleCopies = true
        return request
    }
}
