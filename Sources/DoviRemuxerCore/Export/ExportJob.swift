import Foundation

struct ExportJob {
    let plan: ExportPlan
    let tools: Tools
    let service: RPUService
    let runner: ToolRunner
    let log: LogSink

    var expectedRPUProfile: Int? { plan.asset?.tracks.video?.dvProfile }

    func run() throws -> [URL] {
        for stamp in Set((plan.asset?.tracks ?? []).compactMap(\.sourceStamp)) {
            guard try FileStamp(URL(fileURLWithPath: stamp.path)) == stamp else { throw DoviRemuxerError(localized("Input changed since metadata was read. Reload the file before exporting.")) }
        }
        // PNG and samples do not need the end of the movie.
        if plan.items.contains(where: { $0.kind != .png && (plan.options.sampleSeconds == nil || !$0.kind.supportsSample) }) {
            try RemuxMux.checkContainerLength(FileStamp(plan.input))
        }
        let workspace = try TaskWorkspace(input: plan.input, kind: "export", root: plan.options.tempDirectory, runner: runner, log: log)
        if plan.needsLayerConfirmation {
            let resolved = try resolveLayers()
            return try ExportJob(plan: resolved, tools: tools, service: service, runner: runner, log: log).export(workspace: workspace)
        }
        return try export(workspace: workspace)
    }

    private func export(workspace: TaskWorkspace) throws -> [URL] {
        for reason in plan.skipped { workspace.emit(localized("Skipped"), plan.warnings.contains(reason) ? .warning : .stage, reason) }
        let input = plan.input, options = plan.options
        let cutsInput = ["txt", "edl"].contains(input.pathExtension.lowercased())
        let scope = options.sampleScope
        let lookup = plan.originalRPULookup(configuration: service.configuration)
        try workspace.requireInputs(lookup.inputs)
        let rpuKey = ExportPlan.originalRPUKey(lookup.inputs)
        try workspace.adoptRelocatedExports(plan.relocatableStreams(in: Set(plan.outputs), originalRPUKey: rpuKey))
        let streamResult = try streams(originalRPUKey: rpuKey, excludingOriginals: lookup.excludedExports, workspace: workspace)
        var rpus = streamResult.rpus
        var missingScopes = Set([streamResult.missingRPUScope].compactMap { $0 })
        var results = streamResult.files
        var pictureVideo: VideoDetails?
        let rpuItem = plan.items.first { $0.kind == .rpu }
        func rpu(sample: Bool) throws -> FileStamp {
            let rpuScope = sample ? scope : "full"
            if missingScopes.contains("full") || missingScopes.contains(rpuScope) { throw NoRPUMetadata() }
            if let cachedRPU = rpus[rpuScope] { return cachedRPU }
            let seconds = sample ? options.sampleSeconds : nil
            // EL retains RPU metadata. Published HEVC already has the exact sample boundaries.
            let hevc = try completedRPUVideo(sampleSeconds: seconds, workspace: workspace)
            let frameSample = seconds != nil && input.isRPU
            let fps = frameSample ? try MediaTime.fps(options.fps) : MediaTime.defaultFPS
            let file = try service.extractedFile(input, sampleSeconds: seconds, fps: fps, outputDirectory: plan.outputDirectory,
                                                 persistIntermediate: rpuItem == nil || rpuScope != scope,
                                                 expectedProfile: expectedRPUProfile, excludingOriginals: lookup.excludedExports,
                                                 directInput: hevc?.file, runner: runner, log: log)
            rpus[rpuScope] = file
            return file
        }
        var pendingMetadata: Set<RPUExport> = []
        for item in plan.items where [.l5, .cuts, .edl].contains(item.kind) && !cutsInput {
            let checkpoint = try plan.checkpoint(for: item, originalRPUKey: rpuKey)
            if try !workspace.completed(checkpoint.name, inputs: [input], settings: checkpoint.settings, outputs: [item.output]) {
                pendingMetadata.insert(item.kind == .l5 ? .l5 : .cuts)
            }
        }
        var prefetchedMetadata = false
        func withMetadataRPU<Value>(_ work: (URL) throws -> Value) throws -> Value {
            let full = try rpu(sample: false)
            return try workspace.withInputs([full]) {
                let file = URL(fileURLWithPath: full.path)
                if !prefetchedMetadata {
                    _ = try service.exportMetadata(file, types: Array(pendingMetadata), runner: runner, log: log)
                    prefetchedMetadata = true
                }
                return try work(file)
            }
        }
        for item in plan.items {
            try runner.checkCancellation()
            if item.kind == .hevc || item.track != nil && item.kind != .topsubs { continue }
            if item.kind == .rpu, results.contains(item.output) || streamResult.missingRPUScope != nil { continue }
            let checkpoint = try plan.checkpoint(for: item, originalRPUKey: rpuKey)
            if item.kind == .topsubs {
                results += try topsubs(item, extracted: streamResult.tracks[item.output], workspace: workspace)
                continue
            }
            do {
                if item.kind == .rpu {
                    var summary: RPUSummary?
                    var embedded: Bool?
                    let published = try workspace.stageFiles(checkpoint.name, inputs: [input], settings: [checkpoint.settings],
                                                             outputs: [item.output], exportedEmbeddedRPU: { _ in embedded }) { _, files in
                        let source = try rpu(sample: true)
                        summary = try copyRPU(source, to: files[0], workspace: workspace)
                        if scope == "full" { embedded = service.isFullExtraction(source, from: input) }
                    }
                    if let summary { try service.persistSummary(summary, for: published[0], runner: runner) }
                    results.append(item.output); continue
                }
                try workspace.stage(checkpoint.name, inputs: [input], settings: checkpoint.settings, outputs: [item.output]) { files in
                    switch item.kind {
                    case .l5:
                        try withMetadataRPU { try service.activeArea($0, runner: runner, log: log).data().write(to: files[0]) }
                    case .cuts, .edl:
                        let text: String
                        if cutsInput {
                            let cuts = try SceneCuts.read(input, fps: options.fps)
                            if item.kind == .edl, cuts.frames.count < 2 { throw ExportSkip.noEDLBounds }
                            text = try item.kind == .cuts ? cuts.txt : cuts.edl(fps: options.fps)
                        } else {
                            text = try withMetadataRPU { rpu in
                                let cuts = try service.cuts(rpu, runner: runner, log: log)
                                guard item.kind == .edl else { return cuts.txt }
                                let frameCount = try service.summary(rpu, runner: runner, log: log).frames
                                return try cuts.edl(fps: options.fps, frameCount: frameCount)
                            }
                        }
                        try Data(text.utf8).write(to: files[0])
                    case .png:
                        let video = try pictureVideo ?? service.videoDetails(input, frameMetadata: options.toneMap != .none, runner: runner, log: log)
                        pictureVideo = video
                        try picture(seconds: item.seconds!, output: files[0], video: video)
                    default: break
                    }
                }
                results.append(item.output)
            } catch is NoRPUMetadata {
                missingScopes.insert(item.kind == .rpu ? scope : "full"); workspace.emit(item.kind.rawValue, .warning, NoRPUMetadata().localizedDescription)
            } catch ExportSkip.noEDLBounds {
                workspace.emit("EDL", .warning, localized("Skipped EDL: fewer than two scene boundaries. TXT can still be exported."))
            }
        }
        return results
    }
    func copyRPU(_ source: FileStamp, to output: URL, workspace: TaskWorkspace) throws -> RPUSummary {
        try workspace.withInputs([source]) {
            let file = URL(fileURLWithPath: source.path)
            let summary = try service.summary(file, runner: runner, log: log)
            try FileManager.default.copyItem(at: file, to: output)
            return summary
        }
    }
    private func picture(seconds: Double, output: URL, video: VideoDetails) throws {
        if video.isHDR, let warning = plan.options.toneMap.warning { log(LogEvent(job: plan.input.lastPathComponent, stage: "PNG HDR", source: plan.input, level: .warning, message: warning)) }
        _ = try runner.run(plan.pictureCommand(seconds: seconds, output: output, video: video, tools: tools), job: plan.input.lastPathComponent, stage: "PNG", source: plan.input, log: log)
        guard FileManager.default.fileExists(atPath: output.path) else { throw DoviRemuxerError(localized("No PNG frame at \(seconds.formatted()) s. Choose an earlier timestamp.")) }
    }
}

private enum ExportSkip: Error { case noEDLBounds }
