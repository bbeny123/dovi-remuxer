import Foundation

/// Prepares replacement video for an RPU edit, a missing Matroska DV record, or separate DV7 layers.
struct RemuxRPUJob {
    static let timestampVersion = 6

    private struct PreparedVideo {
        let video: FileStamp
        let timestamps: FileStamp?
        let offset: Double
        let temporary: [URL]
    }

    let request: RemuxRequest
    let recovery: RemuxRecovery
    let tools: Tools
    let service: RPUService?
    let runner: ToolRunner
    let log: LogSink

    func run() throws -> (plan: RemuxPlan, files: [FileStamp]) {
        let plan = try request.plan()
        let service = service ?? RPUService(tools: tools, temp: request.options.tempDirectory)
        let (kind, settings) = try Self.operation(plan)
        let workspace = try TaskWorkspace(input: request.asset.url, kind: kind, root: request.options.tempDirectory, runner: runner, log: log,
                                          additionalInputs: recovery.inputs)
        var temporary: [URL] = []
        let inputs = Set(plan.inputFiles.map { $0.resolvingSymlinksInPath() })
        let outputs = plan.outputFiles.filter { !inputs.contains($0.resolvingSymlinksInPath()) }
        let stage = if plan.joinsDV7 { "Remux dual-track Dolby Vision" }
                    else { plan.fixesRPU ? "Fix RPU remux" : "Restore MKV Dolby Vision" }
        let files = try workspace.delegatedStage(stage, inputs: plan.inputFiles, settings: settings, outputs: outputs, removing: { temporary }) { _ in
            for stamp in Set((request.asset.tracks + request.chosen).compactMap(\.sourceStamp)) {
                guard try FileStamp(stamp.url) == stamp else { throw DoviRemuxerError(localized("Input files changed since the job was added. Reload them and add a new job.")) }
            }
            var video = request.chosen.video!
            if let pair = video.dualTrackDV7 {
                try VideoTimestamps.validateDualTrackMP4(video.source, baseIndex: pair.base, tools: tools, runner: runner, log: log)
            }
            let rawRate = try plan.fixesRPU && video.source.pathExtension.lowercased() == "hevc" ? plan.rawFrameRate(video) : nil
            let correction = try plan.fixesRPU ? fixRPU(video, plan: plan, rawRate: rawRate, service: service, workspace: workspace) : nil
            let convertsP7 = correction?.convertsP7 ?? false
            let needsInjection = correction.map { $0.original != $0.fixed.rpu } ?? false
            if let correction, video.dvProfile == nil {
                video.dvProfile = try service.summary(correction.original, runner: runner, log: log).profile
                video.dvUncertain = false
            }
            let repairsMKVDVRecord = plan.format == .mkv && video.dvProfile != nil && video.canRestoreMKVDVRecord
            if video.dvProfile == 8, video.dvBLCompatibilityID == nil, plan.format == .mp4 || repairsMKVDVRecord {
                video.dvBLCompatibilityID = video.dolbyVisionHDR?.rawValue
            }
            var child = request
            child.options.rpu.enabled = false
            // Auto is already resolved. Confirming the profile must not change the output or timeline.
            child.options.format = plan.format
            var childInputs: [FileStamp] = []
            if needsInjection || plan.joinsDV7 || repairsMKVDVRecord {
                var timeline = try VideoTimeline.read(video: video, remainingTracks: request.chosen, output: plan.format,
                                                      sample: request.options.sampleSeconds != nil, clipsSubtitles: plan.clipsMKVSubtitles,
                                                      tools: tools, runner: runner, log: log)
                // mkvmerge ignores --sync for a track with external timestamps, so the offset must be part of them.
                timeline.muxOrigin -= request.options.sourceOffsets[video.source.resolvingSymlinksInPath().path] ?? 0
                let metadata = try RemuxVideoMetadata.read(video, tools: tools, runner: runner, log: log)
                let prepared: PreparedVideo
                if let correction, needsInjection {
                    if convertsP7 {
                        workspace.emit("Fix RPU", correction.enhancementLayer == "MEL" ? .stage : .warning,
                                       localized("Converting P7 to P8.1 and removing \(correction.enhancementLayer ?? "EL")."))
                    } else {
                        workspace.emit("Fix RPU", .stage, localized("RPU changed; preparing video with the same DV profile and enhancement layer."))
                    }
                    prepared = try prepareVideo(video, rpu: correction.original, fixed: correction.fixed.rpu, edits: correction.convertEdits, plan: plan, rawRate: rawRate,
                                                convertsP7: convertsP7, timeline: timeline, metadata: metadata, service: service, workspace: workspace)
                } else {
                    if correction != nil {
                        workspace.emit("Fix RPU", .stage, localized("RPU already matches the rules; preparing video to restore the Matroska Dolby Vision record."))
                    }
                    let store = try WorkingFileStore(source: video.source, output: plan.output.deletingLastPathComponent(),
                                                     temp: request.options.tempDirectory, options: request.options.workingFiles)
                    let filter = try RemuxVideoMetadata.hdrFilter(for: video, tools: tools, runner: runner, log: log)
                    let recipe = FileStamp.hash("MKV Dolby Vision \(Self.timestampVersion)|\(workspace.folder.path)" + (filter ?? ""))
                    let raw = try store.path(.baseHEVC, recipe: recipe)
                    let timing = workspace.artifact("Timestamps", settings: recipe, extension: "txt")
                    let files = try videoAndTimestamps(video, raw: raw, timestamps: timing, timeline: timeline, filter: filter, workspace: workspace)
                    prepared = PreparedVideo(video: files[0], timestamps: files[1], offset: 0, temporary: [raw, timing])
                }
                let replacementURL = prepared.video.url
                child.options.videoTimestamps = prepared.timestamps.map(\.url)
                child.options.replacementVideoOffset = prepared.offset
                if timeline.sourceOffset != 0 { child.options.replacementSourceOffset = timeline.sourceOffset }
                child.options.replacementVideoMetadata = metadata
                childInputs = [prepared.video] + [prepared.timestamps].compactMap { $0 }
                var replacement = Track(source: replacementURL, index: 0, kind: .video, codec: "hevc")
                replacement.selected = true; replacement.mkvID = 0
                replacement.dvProfile = convertsP7 ? 8 : video.dvProfile
                replacement.hasDVConfiguration = plan.format == .mp4
                replacement.dvBLCompatibilityID = convertsP7 ? DolbyVisionHDR.hdr10.rawValue : video.dvBLCompatibilityID
                if plan.format == .mp4, try video.writesMP4ColorRecord(tools: tools, runner: runner, log: log) {
                    replacement.needsMP4ColorRecord = true
                }
                if video.mp4HEVCSampleEntry == "hev1" { replacement.inBandHEVCParameters = true }
                replacement.frameRate = rawRate ?? video.frameRate; replacement.title = video.title; replacement.language = video.language
                replacement.mkvLanguageTag = metadata?.mkvLanguageTag
                replacement.languageOverride = video.languageOverride; replacement.isExternal = true
                replacement.isDefault = video.isDefault; replacement.forced = video.forced; replacement.hearingImpaired = video.hearingImpaired
                replacement.sourceStamp = prepared.video
                child.tracks = request.tracks.map { $0.id == video.id ? replacement : $0 }
                temporary = prepared.temporary
            } else {
                child.tracks = request.tracks.map { $0.id == video.id ? video : $0 }
                workspace.emit("Fix RPU", .reused, localized("RPU already matches the rules; skipping video extraction and injection."))
            }
            let result = try RemuxJob(tools: tools, runner: runner, service: service).run(child, recovery: recovery.requiring(childInputs), log: log)
            try workspace.requireInputs(result.files)
            var files = result.files.filter { !inputs.contains($0.url) }
            if let output = plan.rpuOutput, let correction {
                // Stream-copy sample boundaries depend on keyframes and B-frame order. Only the small
                // sample is reread so its sidecar matches the actual result; full films reuse prepared RPU.
                let savedRPU = try request.options.sampleSeconds == nil ? correction.fixed.file
                    : service.extractedFile(plan.output, persistIntermediate: false, embeddedOnly: true, runner: runner, log: log)
                files += try workspace.withInputs([savedRPU]) {
                    try workspace.stage("Save fixed RPU", inputs: [savedRPU.url], outputs: [output]) { files in
                        try FileManager.default.copyItem(at: savedRPU.url, to: files[0])
                        try recovery.record(FileStamp(files[0]), destination: output)
                    }
                }
            }
            return files
        }
        try recovery.checkInputs()
        return (plan, files)
    }

    static func operation(_ plan: RemuxPlan) throws -> (kind: String, settings: String) {
        struct Settings: Encodable {
            let options: RemuxOptions
            let tracks: [Track]
            let attachments: [RemuxRequest.AttachmentSelection]
            let repairsRecord: Bool?
            let fixesOnlyStartingConsecutiveCuts: Bool?
        }
        let request = plan.request
        // The checkpoint used this flag for both MP4 restoration and a dual-track MP4 join.
        let writesMissingRecord = plan.rebuildsMKVVideo && request.chosen.contains(where: \.canRestoreMKVDVRecord)
        let value = Settings(options: request.options.checkpointOptions, tracks: request.tracks,
                             attachments: request.recoveryAttachments, repairsRecord: writesMissingRecord ? true : nil,
                             fixesOnlyStartingConsecutiveCuts: plan.fixesOnlyStartingConsecutiveCuts)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let settings = String(decoding: try encoder.encode(value), as: UTF8.self)
        // Change the final mux checkpoint while keeping the directory used by earlier preparation stages.
        let muxSettings = plan.format == .mkv ? RemuxMKVMetadata.muxVersion + settings : settings
        return ("remux-rpu-" + FileStamp.hash(settings).prefix(16), muxSettings)
    }

    private func fixRPU(_ video: Track, plan: RemuxPlan, rawRate: String?, service: RPUService,
                        workspace: TaskWorkspace) throws -> (original: URL, fixed: RPUFixed, convertEdits: Data?, convertsP7: Bool, enhancementLayer: String?) {
        // RPU extraction currently addresses the primary video stream.
        let media = video.source == request.asset.url ? request.asset : try Inspector(tools: tools, temp: request.options.tempDirectory).inspect(video.source, runner: runner, log: log)
        guard media.tracks.video?.index == video.index else {
            throw DoviRemuxerError(localized("Fix RPU requires the primary video track. Other tracks can be remuxed with Fix RPU off."))
        }
        let output = plan.output.deletingLastPathComponent()
        func readSample(_ seconds: Double, videoRate: String? = nil, missingRPU: String) throws -> FileStamp {
            do { return try service.extractedFile(video.source, sample: RPUSample(seconds: seconds, videoRate: videoRate), runner: runner, log: log) }
            catch is NoRPUMetadata {
                throw DoviRemuxerError(missingRPU)
            }
        }
        let rpuFile: FileStamp
        var joined: [URL] = []
        if let seconds = request.options.sampleSeconds {
            rpuFile = try readSample(seconds, videoRate: rawRate,
                                     missingRPU: localized("No RPU found within the sample. Increase the sample duration or turn off Fix RPU."))
        } else if video.dvUncertain,
                  let existing = try service.existingOriginalFile(video.source, embeddedOnly: true, runner: runner, log: log) {
            rpuFile = existing
        } else {
            if video.dvUncertain {
                _ = try readSample(Double(Inspector.dvProfileSampleSeconds),
                                   missingRPU: localized("No RPU found in the initial sample. Extract full RPU first or turn off Fix RPU."))
            }
            joined = try copyVideoWhileExtractingRPU(video, plan: plan, service: service, workspace: workspace)
            rpuFile = try service.extractedFile(video.source, outputDirectory: output, expectedProfile: video.dvProfile,
                                                embeddedOnly: true, runner: runner, log: log)
        }
        let rpu = rpuFile.url
        try workspace.requireInputs([rpuFile])
        let options = request.options.appliedRPU
        var prepared = rpu
        if request.options.sampleSeconds == nil || video.dvProfile != nil {
            let summary = try service.summary(rpu, runner: runner, log: log)
            if let expected = video.dvProfile, summary.profile != expected {
                throw DoviRemuxerError(localized("Extracted RPU has DV profile \(summary.profile). Expected profile \(expected)."))
            }
            if request.options.sampleSeconds == nil {
                do {
                    let frames = try service.videoFrameCount(video.source, runner: runner, log: log)
                    guard summary.frames == frames else { throw DoviRemuxerError(localized("Video and RPU frame counts differ.")) }
                } catch is VideoScanRequired {
                    // This check uses header or cached counts only.
                }
            }
            if let offset = options.offset {
                let count = summary.frames
                guard offset > -count, offset < count else {
                    throw DoviRemuxerError(localized("RPU offset must be smaller than the frame count (\(count))."))
                }
                workspace.emit("Fix RPU", .stage, options.offsetDescription)
                // sync maps output N to input N + shift. A positive offset delays metadata.
                prepared = try service.sync(rpu, donorFrames: count, baseFrames: count, shift: -offset, runner: runner, log: log)
            }
        }
        var convertsP7 = false, enhancementLayer: String?
        if options.convertP7 != .off {
            let summary = try service.summary(rpu, runner: runner, log: log)
            enhancementLayer = summary.enhancementLayer
            convertsP7 = options.convertP7.converts(profile: summary.profile, layer: enhancementLayer)
        }
        let fixed = try service.fixed(prepared, base: prepared, donor: nil, baseVideo: video.source, options: Self.fixOptions(options),
                                      includeConsecutiveEndCuts: request.options.sampleSeconds == nil,
                                      runner: runner, log: log)
        try workspace.requireInputs([fixed.file])
        if fixed.rpu == rpu { for file in joined where workspace.owns(file) { try workspace.removeTemporary(file) } }
        return (rpu, fixed, prepared == rpu ? fixed.convertEdits : nil, convertsP7, enhancementLayer)
    }

    private static func fixOptions(_ options: RemuxRPUOptions) -> RPUFixOptions {
        var fix = RPUFixOptions()
        fix.l5Mode = .keep; fix.fixL6 = options.fixL6; fix.convertP7 = options.convertP7; fix.firstCut = options.firstCut || options.offset != nil; fix.edgeCuts = options.edgeCuts; fix.lastCut = options.lastCut
        switch options.l5 {
        case .keep: break
        case .constant: fix.l5Mode = .manual; fix.area = options.area
        case .file: fix.l5Mode = .file; fix.l5File = options.l5File
        }
        return fix
    }

    /// Extracts the RPU and the video for injection in one read of the source. Does nothing unless injection is certain,
    /// because an unchanged RPU needs no copy of the video. Later stages find both results as if they were extracted separately.
    private func copyVideoWhileExtractingRPU(_ video: Track, plan: RemuxPlan, service: RPUService, workspace: TaskWorkspace) throws -> [URL] {
        let container = video.source.pathExtension.lowercased(), output = plan.output.deletingLastPathComponent()
        guard container != "hevc", video.dualTrackDV7 == nil, !video.dvUncertain, let profile = video.dvProfile,
              profile == 5 || profile == 8 && (video.dvBLCompatibilityID != nil || !video.canRestoreMKVDVRecord) || profile == 7 && container == "mkv",
              // Only the RPU shows whether an unnamed layer is converted, and so which layers to copy.
              plan.convertsP7 || !request.options.appliedRPU.convertP7.mayConvert(video),
              !service.hasNoRPU(video.source),
              try service.existingOriginalFile(video.source, outputDirectory: output, expectedProfile: profile, embeddedOnly: true, runner: runner, log: log) == nil,
              // An exported enhancement layer already holds the RPU in a much smaller file.
              profile != 7 || ExportPlan.publishedFullHEVC(.enhancement, from: video.source, temp: request.options.tempDirectory,
                                                           colorFilter: video.exportHEVCColorFilter) == nil,
              try changesOpeningRPU(video, service: service) else { return [] }
        let timeline = try VideoTimeline.read(video: video, remainingTracks: request.chosen, output: plan.format,
                                              sample: false, clipsSubtitles: false, tools: tools, runner: runner, log: log)
        let source = try sourceVideo(video, plan: plan, rawRate: nil, convertsP7: plan.convertsP7, timeline: timeline, workspace: workspace)
        guard source.exported == nil else { return [] }
        _ = try videoAndTimestamps(video, raw: source.raw, timestamps: source.timestamps, timeline: source.timeline,
                                   filter: source.filter, workspace: workspace, extractingRPU: (service, output))
        return [source.raw, source.timestamps]
    }

    /// Whether the fixes change the first seconds of RPU, or an offset moves all of it.
    private func changesOpeningRPU(_ video: Track, service: RPUService) throws -> Bool {
        let options = request.options.appliedRPU
        if options.offset != nil || options.converts(video) { return true }
        var fix = Self.fixOptions(options)
        // These depend on the end or the length of the film.
        fix.lastCut = false
        // Only a known layer, handled above, guarantees the conversion.
        fix.convertP7 = .off
        if fix.l5Mode == .file { fix.l5Mode = .keep }
        do {
            let opening = try service.extract(video.source, sampleSeconds: Double(Inspector.dvProfileSampleSeconds), runner: runner, log: log)
            return try service.fixed(opening, base: opening, donor: nil, baseVideo: video.source, options: fix,
                                     includeConsecutiveEndCuts: false, runner: runner, log: log).rpu != opening
        } catch is NoRPUMetadata { return false }
    }

    private struct SourceVideo {
        let raw: URL
        let timestamps: URL
        let timeline: VideoTimeline
        let colorFilter: String?
        let filter: String?
        let scope: String
        /// The same video already saved by Export.
        let exported: FileStamp?
    }

    private func sourceVideo(_ video: Track, plan: RemuxPlan, rawRate: String?, convertsP7: Bool, timeline: VideoTimeline,
                             workspace: TaskWorkspace) throws -> SourceVideo {
        // Extraction depends on the selected stream and sample boundary. The last A/V rebase belongs to the mux.
        let colorFilter = try convertsP7 || plan.format == .mkv && rawRate == nil
            ? RemuxVideoMetadata.hdrFilter(for: video, matching: convertsP7 ? .hdr10 : nil, tools: tools, runner: runner, log: log) : nil
        let filter = convertsP7 ? HybridPlan.baseLayerFilter(after: colorFilter) : colorFilter
        let exported = request.options.sampleSeconds == nil
            ? ExportPlan.publishedFullHEVC(convertsP7 ? .base : .combined, from: video.source, temp: request.options.tempDirectory, colorFilter: colorFilter) : nil
        let scope = try FileStamp.hash(["Remux HEVC \(Self.timestampVersion)", String(video.index), rawRate ?? video.frameRate ?? "",
                                       request.options.sampleSeconds.map { String($0) } ?? "full",
                                       String(timeline.copyTimestamps), String(timeline.extractionOrigin),
                                       filter ?? "",
                                       FileStamp(tools["ffmpeg"]).key, FileStamp(tools["dovi_tool"]).key].joined(separator: "|"))
        let recipe = try FileStamp.hash([scope, workspace.folder.path, FileStamp(video.source).key].joined(separator: "|"))
        let store = try WorkingFileStore(source: video.source, output: plan.output.deletingLastPathComponent(), temp: request.options.tempDirectory, options: request.options.workingFiles)
        var extraction = timeline
        extraction.muxOrigin = timeline.extractionOrigin
        return try SourceVideo(raw: store.path(.baseHEVC, recipe: recipe),
                               timestamps: workspace.artifact("Extracted timestamps", settings: recipe, extension: "txt"),
                               timeline: extraction, colorFilter: colorFilter, filter: filter, scope: scope, exported: exported)
    }

    private func prepareVideo(_ video: Track, rpu: URL, fixed: URL, edits: Data?, plan: RemuxPlan, rawRate: String?, convertsP7: Bool, timeline: VideoTimeline,
                              metadata: RemuxVideoMetadata?, service: RPUService, workspace: TaskWorkspace) throws
        -> PreparedVideo {
        let frameRate = rawRate ?? video.frameRate
        let source = try sourceVideo(video, plan: plan, rawRate: rawRate, convertsP7: convertsP7, timeline: timeline, workspace: workspace)
        let filter = source.filter, scope = source.scope, raw = source.raw, extractedTiming = source.timestamps
        let stageInputs = [video.source, fixed, rpu]
        let jobScope = try FileStamp.hash(([scope, workspace.folder.path] + stageInputs.map { try FileStamp($0).key }).joined(separator: "|"))
        let store = try WorkingFileStore(source: video.source, output: plan.output.deletingLastPathComponent(), temp: request.options.tempDirectory, options: request.options.workingFiles)
        let borrowedTiming = workspace.artifact("Exported HEVC timestamps", settings: jobScope, extension: "txt")
        let originalTiming = workspace.artifact("HEVC timestamps", settings: jobScope, extension: "txt")
        let injected = try store.path(.hybridHEVC, recipe: jobScope)
        let prepared = try store.path(.muxMKV, recipe: jobScope)
        let stage = "HEVC inject"
        let stageOutputs = [injected, originalTiming]
        let offset = timeline.extractionOrigin - timeline.muxOrigin
        let hasPrepared = try plan.format == .mp4 && workspace.completed("DV configuration", inputs: stageInputs, outputs: [prepared])
        let workingKey = try request.workingFileKey(for: plan)
        let injectedFiles = try hasPrepared
            ? workspace.recordedFiles(stage, inputs: stageInputs, settings: scope, outputs: stageOutputs)
            : workspace.stage(stage, inputs: stageInputs, settings: scope, outputs: stageOutputs, workingFile: (.hybridHEVC, workingKey, [])) { files in
                if try linkPreparedVideo(stage: stage, inputs: stageInputs, settings: scope, staging: files, workspace: workspace) {
                    workspace.emit(stage, .reused, localized("Reusing verified HEVC from another remux."))
                    return
                }
                if let edits, rawRate == nil, request.options.sampleSeconds == nil, source.exported == nil, !workspace.owns(raw),
                   try service.startsWithDelimiter(video, runner: runner, log: log) {
                    let config = workspace.artifact("editor", settings: jobScope, extension: "json")
                    try copyVideo(video, timestamps: files[1], timeline: source.timeline, converting: { args in
                        try service.convert(ffmpeg: args + (source.colorFilter.map { ["-bsf:v", $0] } ?? []) + ["-f", "hevc", "pipe:1"], edits: edits,
                                            output: files[0], source: video.source, discardingEL: convertsP7, config: config, runner: runner, log: log)
                    }) { try service.summary(rpu, runner: runner, log: log).frames }
                    _ = try muxStart(in: files[1], shiftedBy: offset)
                    return
                }
                let rawFile: URL
                var sourceFiles: [FileStamp] = []
                if let rawRate, request.options.sampleSeconds == nil, !convertsP7 {
                    rawFile = video.source
                    let count = try service.summary(rpu, runner: runner, log: log).frames
                    let fps = try MediaTime.fps(rawRate)
                    let times = (0..<count).map { String(Double($0) * 1000 / fps) }
                    try ("# timestamp format v2\n" + times.joined(separator: "\n") + "\n").write(to: files[1], atomically: true, encoding: .utf8)
                } else {
                    if let exported = source.exported {
                        let times = try workspace.stage("Base timestamps", inputs: [video.source], outputs: [borrowedTiming]) { staging in
                            try copyVideo(video, timestamps: staging[0], timeline: source.timeline, rawRate: rawRate) {
                                try service.summary(rpu, runner: runner, log: log).frames
                            }
                        }
                        sourceFiles = [exported] + times
                        workspace.emit("HEVC", .reused, localized("Existing HEVC from Export: ") + exported.path)
                    } else {
                        sourceFiles = try videoAndTimestamps(video, raw: raw, timestamps: extractedTiming, timeline: source.timeline,
                                                             rawRate: rawRate, filter: filter, workspace: workspace) {
                            try request.options.sampleSeconds == nil ? service.summary(rpu, runner: runner, log: log).frames : nil
                        }
                    }
                    rawFile = URL(fileURLWithPath: sourceFiles[0].path)
                }
                try workspace.withInputs(sourceFiles) {
                    if !sourceFiles.isEmpty {
                        try FileManager.default.copyItem(at: URL(fileURLWithPath: sourceFiles[1].path), to: files[1])
                    }
                    do {
                        _ = try muxStart(in: files[1], shiftedBy: offset)
                    } catch {
                        for file in [raw, extractedTiming, borrowedTiming] where workspace.owns(file) { try? workspace.removeTemporary(file) }
                        throw error
                    }
                    var injectionRPU = fixed
                    if request.options.sampleSeconds != nil {
                        let times = try String(contentsOf: files[1], encoding: .utf8).split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
                        injectionRPU = try service.sync(fixed, baseFrames: times.count, shift: 0, runner: runner, log: log)
                    }
                    try service.inject(injectionRPU, into: rawFile, output: files[0], source: video.source, runner: runner, log: log)
                }
            }
        for file in [raw, extractedTiming, borrowedTiming] where workspace.owns(file) { try workspace.removeTemporary(file) }
        var timing = injectedFiles[1]
        var workingTimestamps = [originalTiming]
        if offset != 0 {
            let timestamps = workspace.artifact("Mux timestamps", settings: timing.key + "|" + String(offset), extension: "txt")
            timing = try workspace.withInputs([timing]) {
                try workspace.stage("Remux timestamps", inputs: [originalTiming], settings: String(offset), outputs: [timestamps]) { files in
                    try VideoTimestamps.shift(originalTiming, by: offset, to: files[0])
                }[0]
            }
            workingTimestamps.append(timestamps)
        }
        let timingFile = timing.url
        let start = try workspace.withInputs([timing]) { try muxStart(in: timingFile) }
        if plan.format == .mp4 {
            let videoFiles: [FileStamp]
            if hasPrepared {
                videoFiles = try workspace.recordedFiles("DV configuration", inputs: stageInputs, outputs: [prepared])
            } else {
                videoFiles = try workspace.withInputs([injectedFiles[0], timing]) {
                    try workspace.stage("DV configuration", inputs: stageInputs, outputs: [prepared], workingFile: (.muxMKV, workingKey, [timingFile])) { files in
                        let args = ["-o", files[0].path, "--timestamps", "0:" + timingFile.path,
                                    "--default-duration", "0:\(frameRate ?? "24000/1001")fps"]
                            + (metadata?.arguments(id: 0) ?? []) + ["=" + injectedFiles[0].path]
                        try RemuxMux.run(RemuxMux.matroska(tools, args), tools: tools, runner: runner, job: request.asset.url,
                                         stage: "DV configuration", source: video.source, log: log)
                    }
                }
            }
            if (try? FileStamp(injected)) == injectedFiles[0] { try workspace.removeTemporary(injected) }
            return PreparedVideo(video: videoFiles[0], timestamps: nil, offset: start + timeline.videoStart - timeline.firstFrame, temporary: [prepared] + workingTimestamps)
        }
        return PreparedVideo(video: injectedFiles[0], timestamps: timing, offset: 0, temporary: [injected] + workingTimestamps)
    }

    private func muxStart(in timestamps: URL, shiftedBy offset: Double = 0) throws -> Double {
        let start = try VideoTimestamps.first(in: timestamps, shiftedBy: offset)
        guard start >= 0 else {
            throw DoviRemuxerError(localized("Fix RPU cannot remux video with negative presentation timestamps. Use the untrimmed source or turn off Fix RPU."))
        }
        return start
    }

    private func linkPreparedVideo(stage: String, inputs: [URL], settings: String, staging: [URL], workspace: TaskWorkspace) throws -> Bool {
        let manager = FileManager.default
        let root = request.options.tempDirectory
        let source = try TemporaryStorage.sourceDirectory(request.asset.url, root: root)
        let folders = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        for entry in folders where entry.lastPathComponent.hasPrefix("remux-rpu-") {
            try runner.checkCancellation()
            let folder = try TemporaryStorage.operationDirectory(request.asset.url, kind: entry.lastPathComponent, root: root)
            guard folder.path != workspace.folder.path else { continue }
            let files = TaskWorkspace.cachedFiles(stage, inputs: inputs, settings: settings, folder: folder)
            if try linkPreparedVideo(files, to: staging) { return true }
        }
        return false
    }

    private func linkPreparedVideo(_ files: [FileStamp], to staging: [URL]) throws -> Bool {
        guard files.count == 2, files[0].identity != nil else { return false }
        let video = URL(fileURLWithPath: files[0].path), timing = URL(fileURLWithPath: files[1].path)
        guard let timestamps = try? Data(contentsOf: timing), (try? FileStamp(timing)) == files[1] else { return false }
        // Each job owns a name for the same inode. Its cleanup cannot unlink another job's name.
        let manager = FileManager.default
        guard (try? manager.linkItem(at: video, to: staging[0])) != nil else { return false }
        let link = try? FileStamp(staging[0])
        let linkPath = staging[0].deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(staging[0].lastPathComponent).path
        guard let link, link.path == linkPath, link.matchesMovedFile(files[0]) else {
            try manager.removeItem(at: staging[0])
            return false
        }
        try timestamps.write(to: staging[1], options: .atomic)
        return true
    }

    private func videoAndTimestamps(_ video: Track, raw: URL, timestamps: URL, timeline: VideoTimeline, rawRate: String? = nil,
                                    filter: String? = nil, workspace: TaskWorkspace, extractingRPU: (service: RPUService, output: URL)? = nil,
                                    expectedFrames: () throws -> Int? = { nil }) throws -> [FileStamp] {
        let pair = video.dualTrackDV7
        let stage = pair == nil ? "Base HEVC and timestamps" : "Join DV7 layers and keep BL timestamps"
        let sharingKey = pair == nil ? nil : request.dualTrackSharingKey
        return try workspace.stage(stage, inputs: [video.source], outputs: [raw, timestamps],
                                   workingFile: (.baseHEVC, try request.workingFileKey, []), sharingKey: sharingKey) { staging in
            if let sharingKey {
                let candidates = try request.reusableDualTrackVideo(key: sharingKey, directory: raw.deletingLastPathComponent(), excluding: workspace.folder)
                for files in candidates {
                    try runner.checkCancellation()
                    if try linkPreparedVideo(files, to: staging) {
                        workspace.emit(stage, .reused, localized("Reusing verified HEVC from another remux."))
                        return
                    }
                }
            }
            let base = pair == nil ? staging[0] : staging[0].deletingPathExtension().appendingPathExtension("bl.hevc")
            let enhancement = staging[0].deletingPathExtension().appendingPathExtension("el.hevc")
            let layers = pair == nil ? [] : [base, enhancement]
            for file in layers where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            defer {
                for file in layers { try? FileManager.default.removeItem(at: file) }
            }
            try copyVideo(video, base: base, enhancement: pair == nil ? nil : enhancement, timestamps: staging[1],
                          timeline: timeline, rawRate: rawRate, filter: filter, extractingRPU: extractingRPU, expectedFrames: expectedFrames)
            if pair != nil {
                _ = try runner.run(DualTrackDV7.muxCommand(base: base, enhancement: enhancement, output: staging[0], tools: tools),
                                   job: request.asset.url.lastPathComponent, stage: "HEVC", source: video.source, log: log)
            }
        }
    }

    private func copyVideo(_ video: Track, base: URL? = nil, enhancement: URL? = nil, timestamps: URL, timeline: VideoTimeline,
                           rawRate: String? = nil, filter: String? = nil, extractingRPU: (service: RPUService, output: URL)? = nil,
                           converting: (([String]) throws -> Void)? = nil, expectedFrames: () throws -> Int?) throws {
        var args = ["-xerror"]
        if timeline.copyTimestamps {
            // Match video-only sample extraction, then apply the final mux origin to framecrc.
            args += ["-copyts"]
            if timeline.extractionOrigin != 0 { args += ["-itsoffset", String(-timeline.extractionOrigin)] }
        }
        if let rawRate { args += ["-r", rawRate] }
        args += ["-i", video.source.path]
        var stream = ["-map", "0:\(video.index)", "-c:v", "copy"]
        if let seconds = request.options.sampleSeconds { stream += ["-t", String(seconds)] }
        if let base {
            args += stream
            if let filter { args += ["-bsf:v", filter] }
            args += ["-f", "hevc", base.path]
        }
        if let pair = video.dualTrackDV7, let enhancement {
            args += ["-map", "0:\(pair.enhancement)", "-c:v", "copy", "-f", "hevc", enhancement.path]
        }
        args += stream + VideoTimestamps.presentationOnly + [timestamps.path]
        var frames: Int?
        if let (service, output) = extractingRPU {
            let rpu = try service.extractedFile(video.source, outputDirectory: output, expectedProfile: video.dvProfile, ffmpegCopy: args,
                                                embeddedOnly: true, runner: runner, log: log)
            frames = try service.summary(rpu.url, runner: runner, log: log).frames
        }
        // Another job may have extracted the RPU meanwhile, in which case the shared command did not run.
        if let converting {
            try converting(["-v", "error", "-nostdin", "-stats"] + args + stream)
        } else if extractingRPU == nil || !FileManager.default.fileExists(atPath: timestamps.path) {
            try RemuxMux.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-stats"] + args), tools: tools, runner: runner, job: request.asset.url,
                             stage: "HEVC", source: video.source, log: log)
        }
        try VideoTimestamps.convertFrameCRC(timestamps, rawFPS: rawRate.map(MediaTime.fps), expectedFrames: frames ?? expectedFrames(),
                                            offset: timeline.extractionOrigin - timeline.muxOrigin)
    }
}
