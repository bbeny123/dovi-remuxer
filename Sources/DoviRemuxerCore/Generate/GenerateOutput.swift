import Foundation

extension GeneratePlan {
    func workingStore() throws -> WorkingFileStore {
        try WorkingFileStore(source: source, output: outputURL().deletingLastPathComponent(),
            temp: options.remux.tempDirectory, options: options.remux.workingFiles)
    }
}

extension GenerateJob {
    func temporaryLayers(workspace: TaskWorkspace, recipe: String) throws -> [URL] {
        let store = try plan.workingStore()
        let layers = try store.candidates(.felLayers, recipe: plan.felLayerRecipe())
            + store.candidates(.baseHEVC, recipe: recipe)
            + store.candidates(.baseHEVC, recipe: plan.felLayerRecipe())
        return Array(Set(layers.flatMap { $0.files.map { URL(fileURLWithPath: $0.path) } })).filter { workspace.owns($0) }
    }
    func donorShiftForMux(cached: Int?) throws -> Int? {
        // With flexible frame counts the prepared shift can be specific to the ProRes.
        if !plan.options.validateRPUFrames, plan.options.donorSync == .auto, let cached { return cached }
        if let shift = plan.options.donorShift { return shift }
        guard plan.donorTimingForMux, let donor = plan.donor else { return nil }
        if let cached { return cached }
        let output = try plan.outputURL().deletingLastPathComponent()
        guard let base = try service.existingOriginal(plan.source, outputDirectory: output, runner: runner, log: log),
              let other = try service.existingOriginal(donor, outputDirectory: output, runner: runner, log: log) else { throw DonorShiftRequired() }
        do { return try service.cuts(base, runner: runner, log: log).alignment(donor: service.cuts(other, runner: runner, log: log)).shift }
        catch is CancellationError { throw CancellationError() }
        catch { throw DonorShiftRequired(reason: error.localizedDescription) }
    }
    func reusableBaseLayer(store: WorkingFileStore, recipe: String) throws -> FileStamp? {
        let felRecipe = try plan.felLayerRecipe()
        for key in [recipe, felRecipe] {
            if let candidate = try store.candidates(.baseHEVC, recipe: key).first(where: { try service.reusableWorkingFile($0, runner: runner, log: log) }) {
                return candidate.files[0]
            }
        }
        return try store.candidates(.felLayers, recipe: felRecipe)
            .first(where: { try service.reusableWorkingFile($0, runner: runner, log: log) })?.files.first
    }

    func finishGenerated(_ stamp: FileStamp, metadata: WorkingFileMetadata, outputs: [URL], workspace: TaskWorkspace, recipe: String, baseHEVC: FileStamp? = nil) throws -> [FileStamp] {
        let rpu = URL(fileURLWithPath: stamp.path)
        var fix = plan.options.fix
        if fix.l5Mode != .keep, let area = metadata.l5 {
            let data = try area.data(), l5 = workspace.artifact("Output L5", settings: String(decoding: data, as: UTF8.self), extension: "json")
            if !FileManager.default.fileExists(atPath: l5.path) { try data.write(to: l5, options: .atomic) }
            fix.l5Mode = .file; fix.l5File = l5
        }
        if plan.source.pathExtension.lowercased() == "mov" {
            guard plan.resolvedOutput == .rpu else { throw DoviRemuxerError(localized("ProRes input can only produce RPU output.")) }
            // L5 is already resolved; load Donor RPU only if L6 reaches that fallback.
            return try workspace.withInputs([stamp]) {
                let fixed = try service.fixed(rpu, base: nil, donor: nil, baseVideo: plan.source, donorVideo: plan.donor,
                    outputDirectory: plan.outputURL().deletingLastPathComponent(), options: fix, runner: runner, log: log)
                let stamps = try workspace.withInputs([fixed.file]) {
                    try workspace.stage("Generate RPU", inputs: [fixed.rpu], outputs: outputs) { try FileManager.default.copyItem(at: fixed.rpu, to: $0[0]) }
                }
                let store = try plan.workingStore()
                try store.remember(.finalRPU, recipe: recipe, files: stamps, owned: true, metadata: metadata)
                return stamps
            }
        } else {
            let shift = try donorShiftForMux(cached: metadata.automaticShift)
            let preview = try plan.hybridPlan(generatedRPU: rpu, fix: fix, donorShift: shift, fps: metadata.fps)
            var options = preview.options
            options.remux.outputDirectory = outputs[0].deletingLastPathComponent(); options.remux.createSubfolder = false
            options.remux.filename = outputs[0].deletingPathExtension().lastPathComponent
            let hybrid = try HybridPlan(base: preview.base, donor: preview.donor, asset: preview.asset, tracks: preview.tracks, options: options,
                donorAsset: preview.donorAsset, generatedRPU: preview.generatedRPU, destination: plan.outputURL())
            let layers = try layerFiles()
            let store = try plan.workingStore()
            let bl = try baseHEVC ?? (keepsBL ? reusableBaseLayer(store: store, recipe: recipe) : nil)
            let files = try HybridJob(plan: hybrid, tools: tools, service: service, runner: runner, log: log).run(outputs: outputs, decodedBaseFrames: metadata.frames,
                validateRPUFrames: plan.options.validateRPUFrames, baseHasNoEmbeddedRPU: metadata.baseProfile == nil, generation: recipe, baseHEVC: bl, generatedStamp: stamp,
                automaticShift: (plan.options.donorSync == .auto ? shift : nil) ?? metadata.automaticShift, additionalInputs: workspace.inputStamps,
                preserveBaseTiming: plan.options.fps.isEmpty)
            let temporary = Array(Set(layers + [bl].compactMap { $0.map { URL(fileURLWithPath: $0.path) } }))
            try removeIndexes(for: temporary, workspace: workspace)
            for layer in temporary where workspace.owns(layer) { try workspace.removeTemporary(layer) }
            return files
        }
    }
}
