import Foundation

public struct GenerateJob: Sendable {
    public let plan: GeneratePlan
    public let tools: Tools
    public let service: RPUService
    public let configuration: Configuration
    public let runner: ToolRunner
    public let log: LogSink
    public init(plan: GeneratePlan, tools: Tools, service: RPUService, configuration: Configuration, runner: ToolRunner, log: @escaping LogSink = { _ in }) {
        self.plan = plan; self.tools = tools; self.service = service; self.configuration = configuration; self.runner = runner; self.log = log
    }
    private func resume(_ snapshot: GenerateSnapshot) throws -> [FileStamp]? {
        let outputs = try plan.outputFiles(), inputs = snapshot.inputs.map(\.url)
        let workspace = try TaskWorkspace(input: plan.source, kind: "generate", root: plan.options.remux.tempDirectory, runner: runner, log: log,
            additionalInputs: snapshot.inputs)
        let settings = try finalSettings()
        if try workspace.completed("Generate output", inputs: inputs, settings: settings, outputs: outputs) {
            return try workspace.delegatedStage("Generate output", inputs: inputs, settings: settings, outputs: outputs) { _ in
                throw DoviRemuxerError(localized("The cached working file is no longer available. Review Working files and start again."))
            }
        }
        let recipe = snapshot.recipe
        let store = try plan.workingStore()
        let readyVideo = try plan.source.pathExtension.lowercased() != "mov"
            ? plan.resumeArtifacts(recipe: recipe).first(where: { try service.reusableWorkingFile($0, runner: runner, log: log) }) : nil
        let readyRPU = try readyVideo == nil ? service.reusableWorkingFile(.finalRPU, recipe: recipe, in: store, runner: runner, log: log) : nil
        var generated = try readyVideo == nil && readyRPU == nil ? service.reusableWorkingFile(.generatedRPU, recipe: recipe, in: store, runner: runner, log: log) : nil
        if let candidate = generated, !candidate.verified || plan.options.fix.l5Mode != .keep && candidate.metadata.l5 == nil {
            let metadata = try workspace.withInputs(candidate.files) {
                let summary = try service.summary(candidate.url, runner: runner, log: log)
                var options = plan.options; options.prores = nil
                let preparation = try GeneratePlan(source: plan.source, asset: plan.asset, tracks: plan.tracks, options: options, donor: plan.donor, donorAsset: plan.donorAsset)
                let prepared = try preparation.prepare(service: service, decodedFrames: summary.frames, runner: runner, log: log)
                let automaticShift = (plan.options.donorSync == .auto ? prepared.donorShift : nil) ?? candidate.metadata.automaticShift
                var metadata = WorkingFileMetadata(profile: summary.profile, frames: summary.frames, automaticShift: automaticShift,
                    baseProfile: prepared.summary?.profile, l5: prepared.outputL5, fps: try frameRate(prepared))
                metadata.generatedDonorShift = prepared.donorShift
                if !candidate.verified { workspace.emit(localized("Generated RPU"), .warning, localized("Run accepted a matching working file without provenance: ") + candidate.url.path) }
                try workspace.checkInputs()
                try store.remember(.generatedRPU, recipe: recipe, files: candidate.files, owned: candidate.owned, metadata: metadata)
                return metadata
            }
            generated = WorkingFileCandidate(kind: .generatedRPU, files: candidate.files, verified: true, owned: candidate.owned, metadata: metadata)
        }
        if readyVideo != nil || readyRPU != nil || generated != nil {
            return try workspace.delegatedStage("Generate output", inputs: inputs, settings: settings, outputs: outputs,
                removing: { try temporaryLayers(workspace: workspace) }) { files in
                if plan.source.pathExtension.lowercased() != "mov", let ready = readyVideo ?? readyRPU {
                    let cachedShift = ready.metadata.automaticShift
                    let shift = try donorShiftForMux(cached: cachedShift)
                    let hybrid = try plan.hybridPlan(generatedRPU: nil, fix: plan.options.fix, donorShift: shift, fps: ready.metadata.fps)
                    return try HybridJob(plan: hybrid, tools: tools, service: service, runner: runner, log: log).run(
                        outputs: files, generation: recipe, resumeOnly: true,
                        automaticShift: (plan.options.donorSync == .auto ? shift : nil) ?? cachedShift, additionalInputs: snapshot.inputs,
                        resumeFiles: ready.files, preserveBaseTiming: plan.options.fps.isEmpty)
                } else if plan.resolvedOutput == .rpu, let readyRPU {
                    return try workspace.withInputs(readyRPU.files) {
                        var metadata = readyRPU.metadata
                        if !readyRPU.verified {
                            let summary = try service.summary(readyRPU.url, runner: runner, log: log)
                            try workspace.checkInputs()
                            metadata = WorkingFileMetadata(profile: summary.profile, frames: summary.frames)
                            try store.remember(.finalRPU, recipe: recipe, files: readyRPU.files, owned: false, metadata: metadata)
                            workspace.emit(localized("Final RPU"), .warning, localized("Run accepted a matching working file without provenance: ") + readyRPU.url.path)
                        }
                        let copies = try workspace.stage("Generate RPU", inputs: [readyRPU.url], outputs: files) { try FileManager.default.copyItem(at: readyRPU.url, to: $0[0]) }
                        try store.remember(.finalRPU, recipe: recipe, files: copies, owned: true, metadata: metadata)
                        return copies
                    }
                } else if let generated {
                    workspace.emit(localized("Generated RPU"), .reused, generated.url.path)
                    return try finishGenerated(generated.files[0], metadata: generated.metadata, outputs: files, workspace: workspace, recipe: recipe)
                }
                throw DoviRemuxerError(localized("The cached working file is no longer available. Review Working files and start again."))
            }
        }
        if configuration.generateXMLInOutput {
            let xml = try plan.xmlOutput()
            if FileManager.default.fileExists(atPath: xml.path),
               try !workspace.completed("Generate XML", inputs: [plan.source], settings: recipe, outputs: [xml]) {
                throw DoviRemuxerError(localized("Stage \("Generate XML") would overwrite an existing file: \(xml.path)"))
            }
        }
        return nil
    }
    /// cm_analyze rejects a zero minimum.
    private func repairMinimum(_ movie: URL) throws -> Bool {
        guard try MOVMasteringMinimum.repairInPlace(movie) > 0 else { return false }
        log(LogEvent(job: plan.source.lastPathComponent, stage: "MDL", source: plan.source, level: .warning,
                     message: localized("ProRes: minimum MDL repaired in place (0.0000 → 0.0001 nits). No MOV copy; video and maximum luminance are unchanged.")))
        return true
    }
    private func needsMinimumRepair(_ movie: URL) -> Bool {
        (try? MOVMasteringMinimum.zeroOffsets(movie))?.isEmpty == false
    }
    public func run() throws -> [URL] {
        if let repaired = try plan.acceptingRepairedProRes() {
            return try GenerateJob(plan: repaired, tools: tools, service: service, configuration: configuration, runner: runner, log: log).run()
        }
        try plan.validateProResSelection()
        var snapshot = try GenerateSnapshot(plan, configuration: service.configuration)
        // FFmpeg at most warns about a truncated input, so analysis would cover just a part of the movie.
        for input in snapshot.inputs { try RemuxMux.checkContainerLength(input) }
        if try resume(snapshot) != nil { return try plan.outputFiles() }
        try GenerateDependencies.requireAnalysis(tools: tools)
        try plan.validateSources()
        // Repair only a ProRes that belongs to this Base, then bind the job to its new stamp.
        if plan.options.newProResID == nil, let selected = plan.options.prores {
            let movie = selected.url
            if needsMinimumRepair(movie), try plan.availableProRes(service: service, runner: runner, log: log).contains(where: { $0.stamp == selected }),
               try repairMinimum(movie) { return try run() }
        }
        try VideoTimestamps.validateMP4Preroll(plan.source, tools: tools, runner: runner, log: log)
        try runner.checkCancellation()
        if plan.source.pathExtension.lowercased() == "mov" {
            try plan.validateVideo(service.videoDetails(plan.source, runner: runner, log: log))
            try snapshot.check(plan)
            _ = try repairMinimum(plan.source)
            try snapshot.acceptRepair(plan)
        }
        try snapshot.check(plan)
        // A cuts/JSON change must not discard an independently reusable ProRes render.
        let renderInputs = snapshot.inputs.filter { $0.path == plan.source.resolvingSymlinksInPath().path || $0 == plan.options.prores }
        let workspace = try TaskWorkspace(input: plan.source, kind: "generate", root: plan.options.remux.tempDirectory, runner: runner, log: log,
            additionalInputs: renderInputs)
        let inputs = snapshot.inputs.map(\.url), outputs = try plan.outputFiles()
        let settings = try finalSettings()
        try workspace.delegatedStage("Generate output", inputs: inputs, settings: settings, outputs: outputs,
            removing: { try temporaryLayers(workspace: workspace) }) { files in
            var prepared = try plan.prepare(service: service, runner: runner, log: log)
            if plan.options.prores == nil, let movie = prepared.prores?.url, needsMinimumRepair(movie), try repairMinimum(movie) {
                prepared = try plan.prepare(service: service, runner: runner, log: log)
            }
            if prepared.mastering == nil { throw DoviRemuxerError(localized("Mastering display metadata is incomplete. Choose an MDL preset before analysis.")) }
            try GenerateDependencies.requireFEL(prepared: prepared, reconstruct: plan.options.reconstructFEL, configuration: configuration)
            let rate = try frameRate(prepared)
            if [.mkv, .mp4].contains(plan.resolvedOutput) {
                let shift = try donorShiftForMux(cached: prepared.donorShift)
                let hybrid = try plan.hybridPlan(generatedRPU: nil, fix: plan.options.fix, donorShift: shift)
                try hybrid.checkSubtitleCopies(shift: shift ?? 0, fps: rate, tools: tools, runner: runner, log: log)
            }
            let movie = try prores(prepared, rate: rate, workspace: workspace)
            try workspace.requireInputs(snapshot.inputs)
            let donorNeedsFrames = prepared.frames == 0 && (plan.options.cuts == .donor || prepared.usesDonorL5 && prepared.outputL5.isVariable)
            let rpuNeedsResizing = !plan.options.validateRPUFrames && prepared.summary.map({ $0.frames != movie.frames }) == true
            if donorNeedsFrames || rpuNeedsResizing {
                prepared = try plan.prepare(service: service, movie: prepared.prores, decodedFrames: movie.frames, runner: runner, log: log)
            }
            prepared = try prepared.forAnalysis(frames: movie.frames, validateRPUFrames: plan.options.validateRPUFrames)
            try plan.options.fix.validate(frames: movie.frames)
            if let warning = prepared.frameCountWarning { workspace.emit(localized("Frame count"), .warning, warning) }
            var metadata = WorkingFileMetadata(profile: 8, frames: prepared.frames, automaticShift: plan.options.donorSync == .auto ? prepared.donorShift : nil,
                                               baseProfile: prepared.summary?.profile, l5: prepared.outputL5, fps: rate)
            metadata.generatedDonorShift = prepared.donorShift
            let raw = try workspace.withInputs([movie.stamp]) {
                try analyze(prepared, movie: movie.url, rate: rate, metadata: metadata, workspace: workspace, recipe: snapshot.recipe)
            }
            return try finishGenerated(raw, metadata: metadata, outputs: files, workspace: workspace, recipe: snapshot.recipe, baseHEVC: movie.baseHEVC)
        }
        return outputs
    }
    private func finalSettings() throws -> String {
        let source = try FileStamp(plan.source)
        let tracks = plan.tracks.map { track in
            var value = track
            if value.sourceStamp?.path == source.path { value.sourceStamp = source }
            return value
        }
        struct Settings: Encodable { let options: GenerateOptions; let tracks: [Track]; let attachments: [Int]; let donorAttachments: [Int] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var options = plan.options
        options.remux = options.remux.normalizedCheckpointDirectories
        let values = Settings(options: options, tracks: tracks, attachments: plan.asset?.attachments.filter(\.selected).map(\.id) ?? [],
                              donorAttachments: plan.donorAsset?.attachments.filter(\.selected).map(\.id) ?? [])
        let version = HybridJob.outputMuxVersion(plan.resolvedOutput)
        return version + plan.donorL6TimingVersion + String(decoding: try encoder.encode(values), as: UTF8.self)
    }
    private func frameRate(_ prepared: GeneratePrepared) throws -> String {
        if !plan.options.fps.isEmpty { return try MediaTime.fpsArgument(plan.options.fps) }
        if let rate = plan.asset?.tracks.video?.frameRate, let fps = try? MediaTime.fps(rate), abs(fps - prepared.fps) < 0.0000001 { return rate }
        return abs(prepared.fps - MediaTime.defaultFPS) < 0.0000001 ? "24000/1001" : String(prepared.fps)
    }
}
