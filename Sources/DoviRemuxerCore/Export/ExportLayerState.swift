import Foundation

/// Layer decisions belong with recovery, not the disposable metadata cache.
struct ExportLayerState {
    let input: URL
    let stamp: FileStamp
    let scope: String

    init(_ plan: ExportPlan) throws {
        input = plan.input; stamp = try FileStamp(input)
        scope = plan.options.sampleScope
    }
    private func file(create: Bool) throws -> URL {
        try AppDataStorage.directory(source: input, kind: "export-layers|\(stamp.key)|\(scope)", recovery: true, create: create).appendingPathComponent("layers.json")
    }
    func load() -> Bool? {
        guard let data = try? Data(contentsOf: file(create: false)) else { return nil }
        return try? JSONDecoder().decode(Bool.self, from: data)
    }
    func save(_ layered: Bool) throws {
        guard try FileStamp(input) == stamp else { throw DoviRemuxerError(localized("Input file changed since the job started.")) }
        try JSONEncoder().encode(layered).write(to: file(create: true), options: .atomic)
    }
}

extension ExportJob {
    func checkRPUPrefix(stamp: FileStamp, sampleSeconds: Double?) throws {
        let input = plan.input
        if service.hasNoRPU(input, sampleSeconds: sampleSeconds) { throw NoRPUMetadata() }
        // A raw HEVC read also records its independent video frame count for Hybrid.
        guard !plan.hasDolbyVision, input.pathExtension.lowercased() != "hevc" else { return }
        let limit = Double(Inspector.dvProfileSampleSeconds)
        if try sampleHEVCUnits(62, seconds: min(limit, sampleSeconds ?? limit), stage: localized("Dolby Vision RPU sample")) == 0 {
            try service.rememberNoRPU(input, stamp: stamp, scope: ExportOptions.sampleScope(seconds: sampleSeconds))
            throw NoRPUMetadata()
        }
    }

    func resolveLayers() throws -> ExportPlan {
        let state = try ExportLayerState(plan)
        var layered = state.load()
        if layered == nil {
            let seconds = min(2, plan.options.sampleSeconds ?? 2)
            guard let bytes = try sampleHEVCUnits(63, seconds: seconds, stage: localized("HEVC layers")) else {
                throw DoviRemuxerError(localized("Could not determine whether HEVC contains an enhancement layer."))
            }
            // Only streams that signal Dolby Vision need a fallback beyond an EL-free prefix.
            if bytes > 0 { layered = true }
            else if !plan.hasDolbyVision || plan.options.sampleSeconds == seconds { layered = false }
            if let layered { try state.save(layered) }
        }
        return try ExportPlan(input: plan.input, asset: plan.asset, options: plan.options, enhancementLayer: layered)
    }

    private func sampleHEVCUnits(_ type: Int, seconds: Double, stage: String) throws -> Int64? {
        let progress = FFmpegProgress(), input = plan.input
        let args = ["-v", "error", "-nostdin", "-i", input.path, "-map", "0:V:0", "-t", String(seconds), "-c:v", "copy",
                    "-bsf:v", "filter_units=pass_types=\(type)"] + FFmpegProgress.arguments + ["-f", "hevc", "-y", "/dev/null"]
        _ = try runner.run(ToolCommand(tools["ffmpeg"], args), job: input.lastPathComponent, stage: stage, source: input,
                           log: progress.sink(tool: tools["ffmpeg"].lastPathComponent, log: log))
        return progress.outputBytes
    }

    /// Never checkpoint a combined candidate as BL before establishing its layers.
    /// A completed Full output may supply demux input; it is never modified.
    func finishLayerOutputs(_ hevc: [HEVCLayer: URL], existingFull: URL?) throws {
        let manager = FileManager.default
        guard let candidate = hevc[.base] ?? hevc[.combined] ?? existingFull else { return } // EL-only was demuxed by the pipe consumer.
        let folder = candidate.deletingLastPathComponent().appendingPathComponent(".dovi_remuxer-layers-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source: URL
        if let combined = hevc[.combined] ?? existingFull { source = combined }
        else {
            source = folder.appendingPathComponent("combined.hevc")
            try manager.moveItem(at: candidate, to: source)
        }
        if let bl = hevc[.base], manager.fileExists(atPath: bl.path) { try manager.removeItem(at: bl) }
        _ = try runner.run(plan.demuxCommand(source: source.path, outputs: hevc, tools: tools), job: plan.input.lastPathComponent, stage: localized("HEVC layers"), source: plan.input, log: log)
    }
}
