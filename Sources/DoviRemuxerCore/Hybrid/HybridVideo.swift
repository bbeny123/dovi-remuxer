import Foundation

private struct BaseCopyDeferred: Error {}

extension HybridPlan {
    func videoTimeline(_ video: Track, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> VideoTimeline {
        try VideoTimeline.read(video: video, remainingTracks: tracks.filter(\.selected),
                               output: resolvedOutput == .mp4 ? .mp4 : .mkv, sample: false, clipsSubtitles: options.remux.sampleSeconds != nil,
                               tools: tools, runner: runner, log: log)
    }

    func baseTimeline(tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> VideoTimeline? {
        guard let video = asset?.tracks.video else { return nil }
        return try videoTimeline(video, tools: tools, runner: runner, log: log)
    }

    func donorFrameOffset(shift: Int, fps: String, baseTimeline: VideoTimeline?) throws -> Double {
        let baseStart = baseTimeline.map { $0.firstFrame - $0.muxOrigin } ?? 0
        return try baseStart - Double(shift) / MediaTime.fps(fps)
    }

    func baseHEVCFilter(profile: Int?, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws
        -> (filter: String?, hdr: DolbyVisionHDR?) {
        guard let hdr = expectedMKVHDR(profile: profile), let video = asset?.tracks.video else {
            return (outputHEVCColorFilter, nil)
        }
        let filter = try RemuxVideoMetadata.hdrFilter(for: video, matching: hdr, tools: tools, runner: runner, log: log)
        return (filter, hdr)
    }

    static func baseLayerFilter(after hdrFilter: String?) -> String {
        // Convert container headers before stripping RPU (62) and EL (63).
        (hdrFilter ?? "hevc_mp4toannexb") + ",filter_units=remove_types=62|63"
    }

    func exportedBaseHEVC(losesEL: Bool) -> FileStamp? {
        guard options.remux.sampleSeconds == nil else { return nil }
        return ExportPlan.publishedFullHEVC(losesEL ? .base : .combined, from: base,
                                            temp: options.remux.tempDirectory, colorFilter: outputHEVCColorFilter)
    }

    func expectedMKVHDR(profile: Int?) -> DolbyVisionHDR? {
        guard resolvedOutput == .mkv, profile == 8, let base = asset?.tracks.video else { return nil }
        if base.dvProfile == 8, let id = base.dvBLCompatibilityID { return DolbyVisionHDR(rawValue: id) }
        return base.dolbyVisionHDR
    }
}

extension HybridJob {
    static let videoMuxVersion = "hybrid-video-mux-v7"
    static func outputMuxVersion(_ output: HybridOutput) -> String {
        switch output {
        case .mkv: RemuxMKVMetadata.muxVersion
        case .mp4: videoMuxVersion
        default: ""
        }
    }
    func copyProfile5Sample(metadata: WorkingFileMetadata, store: WorkingFileStore, recipe: String,
                            workspace: TaskWorkspace) throws -> (file: FileStamp, isMKV: Bool) {
        guard metadata.frames == 1 else {
            return (try rawHEVC(metadata: metadata, losesEL: false, reusedBL: nil, store: store, recipe: recipe, workspace: workspace).file, false)
        }
        // mkvmerge cannot identify a one-picture elementary stream. Keep the
        // source's Dolby Vision configuration in a Matroska copy in this case.
        let output = workspace.artifact("Base sample", settings: recipe, extension: "mkv")
        let file = try workspace.stage("Base sample", inputs: [plan.base], settings: recipe, outputs: [output]) { staging in
            let args = ["-v", "error", "-nostdin", "-i", plan.base.path, "-map", "0:V:0", "-frames:v", "1",
                        "-c:v", "copy", "-bsf:v", "setts=pts=0:dts=0", "-f", "matroska", staging[0].path]
            _ = try runner.run(ToolCommand(tools["ffmpeg"], args), job: plan.base.lastPathComponent,
                               stage: "Base sample", source: plan.base, log: log)
        }[0]
        return (file, true)
    }

    func accepted(_ candidate: WorkingFileCandidate, store: WorkingFileStore, recipe: String, workspace: TaskWorkspace,
                  automaticShift: Int? = nil) throws -> WorkingFileMetadata {
        try workspace.withInputs(candidate.files) {
            var metadata = candidate.metadata
            if !candidate.verified {
                var layer: String?
                if candidate.kind == .finalRPU {
                    let summary = try service.summary(candidate.url, runner: runner, log: log)
                    layer = summary.enhancementLayer
                    metadata.profile = summary.profile; metadata.frames = summary.frames
                    metadata.baseProfile = plan.asset?.tracks.video?.dvProfile
                    if metadata.profile == 7 && metadata.baseProfile == nil && plan.resolvedOutput != .rpu {
                        metadata.baseProfile = try service.videoDetails(plan.base, runner: runner, log: log).dvProfile
                        if metadata.baseProfile == nil {
                            let baseRPU = try service.validationRPU(plan.base, runner: runner, log: log)
                            metadata.baseProfile = try service.summary(baseRPU, runner: runner, log: log).profile
                        }
                    }
                } else if candidate.kind == .hybridHEVC || candidate.kind == .muxMKV {
                    metadata.profile = try service.videoDetails(candidate.url, runner: runner, log: log).dvProfile
                    if metadata.profile == nil {
                        let sample = try service.validationRPU(candidate.url, outputDirectory: store.output, runner: runner, log: log)
                        let summary = try service.summary(sample, runner: runner, log: log)
                        metadata.profile = summary.profile
                        layer = summary.enhancementLayer
                    }
                }
                if metadata.profile == 7 {
                    let source = plan.options.wholeRPU ? plan.donorAsset : plan.asset
                    if plan.options.fix.convertP7.converts(profile: 7, layer: source?.tracks.video?.enhancementLayer ?? layer) {
                        throw DoviRemuxerError(localized("Cannot reuse \(candidate.url.lastPathComponent). It contains DV Profile 7, but conversion to Profile 8.1 is enabled."))
                    }
                }
                if candidate.kind == .hybridHEVC || candidate.kind == .muxMKV {
                    guard metadata.profile != 5, plan.resolvedOutput != .mp4 || metadata.profile != 7 else {
                        throw DoviRemuxerError(localized("Cached working video is incompatible with the selected output."))
                    }
                }
                workspace.emit(candidate.kind.title, .warning, localized("Run accepted a matching working file without provenance: ") + candidate.url.path)
            }
            if [.finalRPU, .hybridHEVC, .muxMKV].contains(candidate.kind) {
                try plan.validateBaseForRPUReplacement(profile: metadata.baseProfile)
                if let automaticShift { metadata.automaticShift = automaticShift }
                else if plan.options.sync == .auto, plan.donorTimingForMux, metadata.automaticShift == nil {
                    metadata.automaticShift = try donorShiftForMux()
                }
            }
            try workspace.checkInputs()
            if !candidate.verified || metadata.automaticShift != candidate.metadata.automaticShift {
                try store.remember(candidate.kind, recipe: recipe, files: candidate.files,
                                   owned: candidate.verified && candidate.owned, metadata: metadata)
            }
            workspace.emit(candidate.kind.title, .reused, candidate.url.path)
            return metadata
        }
    }
    func donorShiftForMux() throws -> Int {
        guard let donor = plan.donor, plan.donorTimingForMux else { return 0 }
        if plan.options.sync == .manual { return plan.options.shift }
        if let shift = plan.options.automaticShift { return shift }
        let output = try plan.outputURL().deletingLastPathComponent()
        let base = try service.extract(plan.base, outputDirectory: output, runner: runner, log: log)
        let other = try service.extract(donor, outputDirectory: output, runner: runner, log: log)
        return try service.alignment(service.cuts(base, runner: runner, log: log), donor: other, of: donor, runner: runner, log: log).shift
    }
    func copyBaseWhileExtractingRPU(store: WorkingFileStore, recipe: String, workspace: TaskWorkspace, preserveTiming: Bool) throws -> FileStamp? {
        let container = plan.base.pathExtension.lowercased()
        // Without Donor RPU, only a certain conversion always needs new video.
        guard plan.options.useDonorRPU ? plan.donor != nil : plan.options.fix.convertP7.converts(plan.asset?.tracks.video),
              plan.resolvedOutput != .rpu, plan.options.remux.sampleSeconds == nil, container != "hevc",
              let video = plan.asset?.tracks.video,
              service.cachedExtraction(plan.base, outputDirectory: store.output) == nil else { return nil }
        let convertP7 = plan.options.fix.convertP7
        let profileCheck: Int?
        let outputProfile: Int
        let originalDonor: FileStamp?
        if plan.options.fix.editorFile == nil, !service.hasNoRPU(plan.base), let baseProfile = video.dvProfile,
           baseProfile == 8 || baseProfile == 7 && container == "mkv" {
            profileCheck = baseProfile
            if plan.options.wholeRPU {
                guard let donor = plan.donor, donor.resolvingSymlinksInPath() != plan.base.resolvingSymlinksInPath() else { return nil }
                // Select BL or combined HEVC using the actual Donor RPU, including when it comes from a sidecar.
                let stamp = try service.extractedFile(donor, outputDirectory: store.output, runner: runner, log: log)
                let summary = try service.summary(stamp.url, runner: runner, log: log)
                let profile = convertP7.converts(profile: summary.profile, layer: summary.enhancementLayer) ? 8 : summary.profile
                guard profile == 8 || profile == 7 && baseProfile == 7 && plan.resolvedOutput != .mp4 else { return nil }
                outputProfile = profile
                originalDonor = stamp
            } else {
                // Run reads an unnamed layer from the RPU first.
                guard !convertP7.mayConvert(video) || convertP7.converts(video) else { return nil }
                outputProfile = convertP7.converts(video) ? 8 : baseProfile
                guard outputProfile != 7 || plan.resolvedOutput != .mp4 else { return nil }
                originalDonor = nil
            }
        } else if plan.options.wholeRPU, plan.options.sync == .manual || plan.options.automaticShift != nil,
                  video.dolbyVisionHDR != nil, video.dvProfile == nil, !video.dvSignalled {
            // dovi_tool stops at the first video data without RPU, so it cannot share the full copy.
            do {
                _ = try service.extract(plan.base, outputDirectory: store.output, runner: runner, log: log)
                return nil
            } catch is NoRPUMetadata { profileCheck = nil }
            outputProfile = 8
            originalDonor = nil
        } else { return nil }
        do {
            try workspace.withInputs([originalDonor].compactMap { $0 }) {
                _ = try rawHEVC(metadata: WorkingFileMetadata(profile: outputProfile), losesEL: video.dvProfile == 7 && outputProfile != 7,
                                reusedBL: nil, store: store, recipe: recipe, workspace: workspace, preserveTiming: preserveTiming, originalProfile: profileCheck)
            }
        } catch is BaseCopyDeferred {
            // An unexpected Original RPU may change which HEVC layers the plan needs.
        }
        return originalDonor
    }

    func rawHEVC(metadata: WorkingFileMetadata, losesEL: Bool, reusedBL: FileStamp?, store: WorkingFileStore, recipe: String,
                 workspace: TaskWorkspace, preserveTiming: Bool = false, originalProfile: Int? = nil) throws -> (file: FileStamp, hdr: DolbyVisionHDR?) {
        let outputColor = plan.outputHEVCColorFilter
        if let reusedBL, losesEL, outputColor == nil { workspace.emit(localized("Base HEVC"), .reused, reusedBL.path); return (reusedBL, nil) }
        if plan.base.pathExtension.lowercased() == "hevc", plan.options.remux.sampleSeconds == nil, !losesEL {
            return (try FileStamp(plan.base), nil)
        }
        let recipe = try plan.baseHEVCRecipe(recipe, losesEL: losesEL)
        if let candidate = try store.candidates(.baseHEVC, recipe: recipe).first(where: { candidate in
            // A Profile 5 sample is copied without injection to enforce the final frame limit.
            // Unknown borrowed video may contain the whole film, even after being accepted.
            if metadata.profile == 5, plan.options.remux.sampleSeconds != nil, !candidate.verified || !candidate.owned { return false }
            return try service.reusableWorkingFile(candidate, runner: runner, log: log)
        }) {
            if originalProfile != nil { throw BaseCopyDeferred() }
            let saved = try accepted(candidate, store: store, recipe: recipe, workspace: workspace)
            guard let outputColor, saved.appliedHEVCColorFilter != outputColor else {
                return (candidate.files[0], saved.bitstreamHDR)
            }
            let target = workspace.artifact("Base HEVC color", settings: candidate.files[0].key + "|" + outputColor, extension: "hevc")
            let prepared = try workspace.withInputs(candidate.files) {
                try workspace.stage("HEVC headers", inputs: [candidate.url], settings: outputColor, outputs: [target]) { staging in
                    try copyHEVC(candidate.url, to: staging[0], filter: outputColor, stage: localized("Base HEVC"))
                }[0]
            }
            return (prepared, saved.bitstreamHDR)
        }
        if let existing = plan.exportedBaseHEVC(losesEL: losesEL) {
            if originalProfile != nil { throw BaseCopyDeferred() }
            let raw = existing.url
            workspace.emit(localized("Base HEVC"), .reused, localized("Existing HEVC from Export: ") + raw.path)
            return (existing, nil)
        }
        let (filter, hdr) = try plan.baseHEVCFilter(profile: metadata.profile, tools: tools, runner: runner, log: log)
        let settings = filter.map { recipe + "|" + $0 } ?? recipe
        let raw = try store.path(.baseHEVC, recipe: recipe)
        let stamps: [FileStamp]
        if preserveTiming {
            let timing = baseTimingFile(workspace)
            // Separate receipts let the small timeline survive cleanup of the raw video.
            stamps = try workspace.stageFiles("Base HEVC", inputs: [plan.base], settings: ["", settings], outputs: [timing, raw]) { indices, staging in
                let pending = Dictionary(uniqueKeysWithValues: zip(indices, staging))
                try extractBase(raw: pending[1], timing: pending[0], losesEL: losesEL, frames: metadata.frames,
                                hdrFilter: filter, originalProfile: originalProfile, outputDirectory: store.output, workspace: workspace)
            }
        } else {
            stamps = try workspace.stage("Base HEVC", inputs: [plan.base], settings: settings, outputs: [raw]) { staging in
                try extractBase(raw: staging[0], timing: nil, losesEL: losesEL, frames: metadata.frames,
                                hdrFilter: filter, originalProfile: originalProfile, outputDirectory: store.output, workspace: workspace)
            }
        }
        let video = stamps.last!
        var saved = WorkingFileMetadata()
        saved.bitstreamHDR = hdr
        saved.appliedHEVCColorFilter = outputColor
        try store.remember(.baseHEVC, recipe: recipe, files: [video], owned: true, metadata: saved)
        return (video, hdr)
    }

    /// Edits the RPU while copying Base and its timestamps, without a raw copy on disk. Returns nil when the raw video exists or needs inject-rpu.
    func convertBase(edits: Data, output: URL, metadata: WorkingFileMetadata, losesEL: Bool, store: WorkingFileStore, recipe: String,
                     workspace: TaskWorkspace) throws -> (file: FileStamp, hdr: DolbyVisionHDR?)? {
        guard let video = plan.asset?.tracks.video, plan.exportedBaseHEVC(losesEL: losesEL) == nil,
              try store.candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(recipe, losesEL: losesEL)).isEmpty,
              try service.startsWithDelimiter(video, runner: runner, log: log) else { return nil }
        let (filter, hdr) = try plan.baseHEVCFilter(profile: metadata.profile, tools: tools, runner: runner, log: log)
        let config = workspace.artifact("editor", settings: recipe, extension: "json")
        // The frame count of the timestamps also proves that every frame had an RPU.
        let files = try workspace.stageFiles("Base HEVC", logStage: "HEVC inject", inputs: [plan.base], settings: ["", recipe],
                                             outputs: [baseTimingFile(workspace), output]) { indices, staging in
            let pending = Dictionary(uniqueKeysWithValues: zip(indices, staging))
            try extractBase(raw: pending[1], timing: pending[0], losesEL: losesEL, frames: metadata.frames, hdrFilter: filter,
                            edits: (edits, config), outputDirectory: store.output, workspace: workspace)
        }
        return (files[1], hdr)
    }

    private func baseTimingFile(_ workspace: TaskWorkspace) -> URL {
        workspace.artifact("Base timestamps", settings: "hybrid-video-mux-v2", extension: "txt")
    }

    private func extractBase(raw: URL?, timing: URL?, losesEL: Bool, frames: Int?, hdrFilter: String? = nil,
                             originalProfile: Int? = nil, edits: (data: Data, config: URL)? = nil, outputDirectory: URL, workspace: TaskWorkspace) throws {
        let timeline = try timing == nil ? nil : plan.baseTimeline(tools: tools, runner: runner, log: log)
        var args: [String] = []
        if timeline?.copyTimestamps == true { args.append("-copyts") }
        args += ["-i", plan.base.path]
        if let raw {
            args += ["-map", "0:V:0"]
            if plan.options.remux.sampleSeconds != nil, let frames { args += ["-frames:v", String(frames)] }
            if losesEL {
                workspace.emit("HEVC", .warning, localized("Output uses BL without EL; the FEL/MEL layer will be lost."))
            }
            // dovi_tool needs the RPU and removes EL itself.
            if let filter = losesEL && edits == nil ? HybridPlan.baseLayerFilter(after: hdrFilter) : hdrFilter { args += ["-bsf:v", filter] }
            args += ["-c:v", "copy", "-f", "hevc", edits == nil ? raw.path : "pipe:1"]
        }
        if let timing { args += VideoTimestamps.frameCRCArguments(timing) }
        let stage = raw == nil ? localized("Base timestamps") : losesEL ? "HEVC BL" : localized("Base HEVC")
        var frameCount = frames
        if let edits, let raw {
            try service.convert(ffmpeg: ["-v", "error", "-nostdin", "-stats"] + args, edits: edits.data, output: raw, source: plan.base,
                                discardingEL: losesEL, config: edits.config, runner: runner, log: log)
        } else if let originalProfile {
            guard let raw else { throw BaseCopyDeferred() }
            do {
                let original = try service.extractedFile(plan.base, outputDirectory: outputDirectory, ffmpegCopy: args, runner: runner, log: log)
                // Extraction may have found an existing sidecar instead of running the shared pass.
                guard FileManager.default.fileExists(atPath: raw.path) else { throw BaseCopyDeferred() }
                let summary = try service.summary(original.url, runner: runner, log: log)
                guard summary.profile == originalProfile else { throw BaseCopyDeferred() }
                frameCount = summary.frames
            } catch is NoRPUMetadata { throw BaseCopyDeferred() }
        } else {
            let sampling = plan.options.remux.sampleSeconds != nil
            let counted = try service.runCountingFrames(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + FFmpegProgress.arguments + args),
                                                        source: plan.base, stage: stage, sample: sampling, runner: runner, log: log)
            if !sampling, frames == nil { try service.rememberFrameCount(plan.base, stamp: counted.stamp, frames: counted.frames) }
        }
        if let timing {
            try VideoTimestamps.convertFrameCRC(timing, expectedFrames: frameCount, offset: timeline?.extractionOrigin ?? 0)
        }
    }

    private func copyHEVC(_ input: URL, to output: URL, filter: String?, stage: String) throws {
        var args = ["-v", "error", "-nostdin", "-stats", "-xerror", "-i", input.path, "-map", "0:V:0", "-c:v", "copy"]
        if let filter { args += ["-bsf:v", filter] }
        args += ["-f", "hevc", output.path]
        try RemuxMux.run(ToolCommand(tools["ffmpeg"], args), tools: tools, runner: runner, job: plan.base, stage: stage, source: plan.base, log: log)
    }

    private func normalizeMKVInput(_ video: URL, to hdr: DolbyVisionHDR, store: WorkingFileStore, recipe: String,
                                   workspace: TaskWorkspace) throws -> FileStamp? {
        let isContainer = video.pathExtension.lowercased() == "mkv"
        if isContainer {
            // A Matroska input with the correct record keeps it on a container-to-container copy.
            let data = try tools.metadata.read(video, query: .probe, tools: tools, runner: runner, log: log)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let picture = VideoDetails.primaryStream(in: json?["streams"] as? [[String: Any]] ?? [])
            let records = picture?["side_data_list"] as? [[String: Any]] ?? []
            if records.contains(where: {
                $0["dv_profile"] as? Int == 8 && $0["dv_bl_signal_compatibility_id"] as? Int == hdr.rawValue
            }) { return nil }
        }
        let track = Track(source: video, index: 0, kind: .video, codec: "hevc")
        let filter = try RemuxVideoMetadata.hdrFilter(for: track, matching: hdr, tools: tools, runner: runner, log: log)
        guard isContainer || filter != nil else { return nil }
        let settings = filter ?? ""
        let input = try FileStamp(video)
        let output = try store.path(.hybridHEVC, recipe: FileStamp.hash(recipe + "|" + input.key + "|" + settings), component: "HDR")
        return try workspace.stage("HEVC headers", inputs: [video], settings: settings, outputs: [output]) { staging in
            try copyHEVC(video, to: staging[0], filter: filter, stage: localized("HEVC"))
        }[0]
    }

    func finish(video: URL, isMKV: Bool, metadata: WorkingFileMetadata, outputs: [URL], store: WorkingFileStore, recipe: String, workspace: TaskWorkspace,
                expected: [FileStamp] = [], preserveTiming: Bool = false) throws -> (temporary: [URL], files: [FileStamp]) {
        guard metadata.profile != 5 || video == plan.base || metadata.unchangedBaseRPU && [.mkv, .mp4].contains(plan.resolvedOutput) else {
            throw DoviRemuxerError(localized("Profile 5 RPU injection is blocked. Use level transfer or RPU output."))
        }
        if plan.resolvedOutput == .mp4, metadata.profile == 7 { throw DoviRemuxerError(localized("DV Profile 7 requires MKV.")) }
        if plan.resolvedOutput == .hevc {
            if video.resolvingSymlinksInPath() != outputs[0].resolvingSymlinksInPath() {
                let filter = plan.outputHEVCColorFilter.flatMap { $0 == metadata.appliedHEVCColorFilter ? nil : $0 }
                let files = try workspace.withInputs(expected) {
                    try workspace.stage("HEVC output", inputs: [video], settings: filter ?? "", outputs: outputs) { staging in
                        if isMKV || filter != nil {
                            try copyHEVC(video, to: staging[0], filter: filter, stage: "HEVC output")
                        } else { try runner.copyFile(video, to: staging[0]) }
                    }
                }
                // Without a record, a later job could not tell which settings produced this copy.
                var published = metadata
                published.appliedHEVCColorFilter = plan.outputHEVCColorFilter
                published.baseVideoStart = nil; published.usesBaseTimestamps = nil
                try store.remember(.hybridHEVC, recipe: recipe, files: files, owned: true, metadata: published)
                return ([video], files)
            }
            return ([], expected)
        }
        let shift = try plan.options.sync == .manual ? plan.options.shift : metadata.automaticShift ?? donorShiftForMux()
        let replaced = video != plan.base
        let original = replaced ? plan.asset?.tracks.video : nil
        let properties = try original.flatMap { try RemuxVideoMetadata.read($0, tools: tools, runner: runner, log: log) }
        let sampling = plan.options.remux.sampleSeconds != nil
        let needsBaseTimeline = sampling ? replaced : properties != nil || plan.donorTimingForMux
        let baseTimeline = try needsBaseTimeline ? plan.baseTimeline(tools: tools, runner: runner, log: log) : nil
        let frameRate = try fpsRate()
        if plan.donorTimingForMux {
            let baseFPS = preserveTiming || !replaced || plan.options.fps.isEmpty ? plan.asset?.tracks.video?.frameRate : frameRate
            let donorFPS = plan.donorAsset?.tracks.video?.frameRate
            if let warning = HybridPlan.donorFPSWarning(base: baseFPS, donor: donorFPS) {
                workspace.emit(localized("Donor shift"), .warning, warning)
            }
        }
        // An unchanged Base keeps its own timing despite an FPS override.
        let shiftRate = try replaced ? frameRate : HybridPlan.fpsRate("", detected: plan.asset?.tracks.video?.frameRate)
        let donorOffset = try plan.donorFrameOffset(shift: shift, fps: shiftRate, baseTimeline: sampling ? nil : baseTimeline)
        try plan.checkSubtitleCopies(donorOffset: donorOffset)
        let timeline = sampling || properties == nil ? nil : baseTimeline
        let isMP4 = plan.resolvedOutput == .mp4
        let hasPreparedTimeline = metadata.baseVideoStart != nil && (!preserveTiming || metadata.usesBaseTimestamps == true)
        let needsWrapper = isMP4 && (!isMKV || properties != nil && !hasPreparedTimeline)
        let hdr = replaced ? plan.expectedMKVHDR(profile: metadata.profile) : nil
        var muxVideo = video, muxInputs = expected
        if let hdr, metadata.bitstreamHDR != hdr,
           let normalized = try workspace.withInputs(expected, work: { try normalizeMKVInput(video, to: hdr, store: store, recipe: recipe, workspace: workspace) }) {
            muxVideo = normalized.url
            muxInputs = [normalized]
        }
        var firstPTS = preserveTiming ? metadata.baseVideoStart ?? 0 : timeline?.videoStart ?? 0
        var timestamps: FileStamp?
        if preserveTiming, let timeline, !isMP4 || needsWrapper {
            let timing = baseTimingFile(workspace)
            timestamps = try workspace.stage("Base HEVC", logStage: localized("Base timestamps"), inputs: [plan.base], outputs: [timing]) { staging in
                if let captured = GenerateJob.cachedBaseFrameCRC(plan.base, root: plan.options.remux.tempDirectory) {
                    try workspace.withInputs([captured]) {
                        try VideoTimestamps.convertFrameCRC(captured.url, to: staging[0],
                                                           expectedFrames: metadata.frames, offset: timeline.extractionOrigin)
                    }
                } else {
                    try extractBase(raw: nil, timing: staging[0], losesEL: false, frames: metadata.frames, outputDirectory: store.output, workspace: workspace)
                }
            }[0]
        }
        if needsWrapper {
            muxVideo = try store.path(.muxMKV, recipe: recipe, component: isMKV ? "WithBase" : nil)
            let timing = timestamps.map(\.url)
            let inputs = expected + [timestamps].compactMap { $0 }
            muxInputs = try workspace.withInputs(inputs) {
                if let timing { firstPTS = try VideoTimestamps.first(in: timing) }
                return try workspace.stage("DV configuration", inputs: [video] + [timing].compactMap { $0 },
                                           settings: Self.videoMuxVersion + recipe, outputs: [muxVideo]) { staging in
                    var args = ["-o", staging[0].path, "--default-duration", "0:\(frameRate)fps",
                                "--video-tracks", "0", "--no-audio", "--no-subtitles", "--no-chapters", "--no-attachments"]
                    if let timing { args += ["--timestamps", "0:" + timing.path] }
                    args += properties?.arguments(id: 0) ?? []
                    args += ["=" + video.path]
                    _ = try runner.run(ToolCommand(tools["mkvmerge"], args, allowedExitCodes: [0, 1]), job: plan.base.lastPathComponent, stage: localized("DV configuration"), source: plan.base, log: log)
                }
            }
            var prepared = metadata
            prepared.baseVideoStart = firstPTS
            prepared.usesBaseTimestamps = timing != nil
            try store.remember(.muxMKV, recipe: recipe, files: muxInputs, owned: true, metadata: prepared)
            timestamps = nil
            if workspace.owns(video) { try workspace.removeTemporary(video) }
        }
        var request = try muxRequest(video: muxVideo, profile: metadata.profile, frameRate: frameRate, donorOffset: donorOffset, output: outputs[0])
        if sampling, let baseTimeline {
            // The prepared sample starts at Base frame zero, while embedded tracks still use the original timeline.
            request.options.sourceOffsets[plan.base.resolvingSymlinksInPath().path] = baseTimeline.muxOrigin + baseTimeline.sourceOffset - baseTimeline.videoStart
            if request.chaptersSource == plan.base { request.options.chapterTimestampOffset = -baseTimeline.videoStart }
        }
        if let requested = request.options.sampleSeconds, let frames = metadata.frames {
            request.options.sampleSeconds = min(requested, Double(frames) / (try MediaTime.fps(frameRate)))
        }
        request.options.replacementVideoMetadata = properties
        if let hdr { request.tracks[0].dvBLCompatibilityID = hdr.rawValue }
        if let original {
            request.tracks[0].mkvLanguageTag = properties?.mkvLanguageTag
            if isMP4 {
                if original.mp4HEVCSampleEntry == "hev1" { request.tracks[0].inBandHEVCParameters = true }
                if try original.writesMP4ColorRecord(tools: tools, runner: runner, log: log) { request.tracks[0].needsMP4ColorRecord = true }
                if metadata.profile == 8 {
                    let originalID = original.dvProfile == 8 ? original.dvBLCompatibilityID : nil
                    request.tracks[0].dvBLCompatibilityID = originalID ?? original.dolbyVisionHDR?.rawValue
                }
            }
        }
        if let timeline, let stamp = timestamps, timeline.muxOrigin != 0 {
            let origin = String(timeline.muxOrigin)
            let shifted = workspace.artifact("Mux timestamps", settings: stamp.key + "|" + origin, extension: "txt")
            let input = stamp.url
            timestamps = try workspace.withInputs([stamp]) {
                try workspace.stage("Mux timestamps", inputs: [input], settings: origin, outputs: [shifted]) { staging in
                    try VideoTimestamps.shift(input, by: -timeline.muxOrigin, to: staging[0])
                }[0]
            }
        }
        request.options.videoTimestamps = timestamps.map(\.url)
        if let timeline {
            request.options.replacementSourceOffset = timeline.sourceOffset
            if isMP4 {
                request.options.replacementVideoOffset = timeline.videoStart - timeline.muxOrigin
            } else if !preserveTiming {
                // Prepared CFR video starts at zero. Borrowed Matroska may already have an offset.
                let inputStart = if isMKV && muxVideo == video && metadata.baseVideoStart == nil {
                    try VideoTimeline.read(video: request.tracks[0], remainingTracks: [], output: .mkv, sample: false, clipsSubtitles: false,
                                           tools: tools, runner: runner, log: log).videoStart
                } else { 0.0 }
                request.options.sourceOffsets[muxVideo.resolvingSymlinksInPath().path] = firstPTS - timeline.muxOrigin - inputStart
            }
        }
        let recovery = try RemuxRecovery(request.plan(), additionalInputs: workspace.inputStamps + muxInputs + [timestamps].compactMap { $0 })
        let result = try RemuxJob(tools: tools, runner: runner, service: service).run(request, recovery: recovery, log: log)
        let copies = result.plan.subtitles.filter { $0.source.resolvingSymlinksInPath() != $0.destination.resolvingSymlinksInPath() }
        guard result.plan.output == outputs[0], copies.map(\.destination) == Array(outputs.dropFirst()) else { throw DoviRemuxerError(localized("Invalid Hybrid muxing outputs.")) }
        let destinations = Set(outputs.map { $0.resolvingSymlinksInPath().path })
        let temporary = muxVideo == video ? [video] : [video, muxVideo]
        return (temporary, result.files.filter { destinations.contains($0.path) })
    }
}
