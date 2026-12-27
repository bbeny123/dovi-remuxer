import Foundation

extension GeneratePlan {
    var donorL6TimingVersion: String {
        options.fix.fixL6 && [.auto, .donor].contains(options.fix.l6Mode) && donorTimingForMux ? "timed-donor-l6|" : ""
    }

    public func felLayerRecipe() throws -> String {
        try FileStamp.hash("fel-layers|" + FileStamp(source).key)
    }
    public func baseHEVCRecipe(losesEL: Bool) throws -> String {
        try HybridPlan.baseHEVCRecipe(source, losesEL: losesEL)
    }
    func exportedMKVLayer(_ layer: HEVCLayer) -> FileStamp? {
        guard source.pathExtension.lowercased() == "mkv" else { return nil }
        let color = asset?.tracks.video?.exportHEVCColorFilter
        return ExportPlan.publishedFullHEVC(layer, from: source, temp: options.remux.tempDirectory, colorFilter: color)
    }

    package func exportedFELLayers() -> WorkingFileCandidate? {
        // DV7 Matroska exports use the same BL and EL filters as FEL reconstruction.
        guard let bl = exportedMKVLayer(.base), let el = exportedMKVLayer(.enhancement) else { return nil }
        return WorkingFileCandidate(kind: .felLayers, files: [bl, el], verified: true, owned: false, metadata: .init())
    }

    func originalRPUInputs(configuration: Configuration) throws -> [FileStamp] {
        var sources = [source]
        if let donor, options.cuts == .donor || [.auto, .donor].contains(options.fix.l5Mode)
            || options.fix.fixL6 && [.auto, .donor].contains(options.fix.l6Mode) || donorTimingForMux {
            sources.append(donor)
        }
        return try RPUService.originalRPUInputs(sources, outputDirectory: outputURL().deletingLastPathComponent(),
                                                temp: options.remux.tempDirectory, configuration: configuration)
    }

    public func workingRecipe(configuration: Configuration = Configuration()) throws -> String {
        try workingRecipe(originalRPUs: originalRPUInputs(configuration: configuration))
    }

    func workingRecipe(originalRPUs: [FileStamp]) throws -> String {
        var value = options
        let sample = value.remux.sampleSeconds
        value.remux = RemuxOptions(input: source, configuration: Configuration())
        value.remux.title = ""; value.remux.filename = ""; value.remux.outputDirectory = URL(fileURLWithPath: "/")
        value.remux.tempDirectory = URL(fileURLWithPath: "/"); value.remux.createSubfolder = false; value.remux.keepYear = false; value.remux.sampleSeconds = sample
        value.output = .rpu; value.donorSources = []
        if value.fix.l5Mode != .file { value.fix.l5File = nil }
        if !value.separateAnalysisL5 { value.analysisL5 = RPUFixOptions() }
        if value.analysisL5.l5Mode != .file { value.analysisL5.l5File = nil }
        if value.newProResID != nil { value.prores = nil }
        value.profile = value.profile ?? value.encoder.defaultProfile
        // A shorter ProRes can have a different automatic shift from the full pair.
        let scopedShift = !value.validateRPUFrames && donor != nil && value.donorSync == .auto
        if !scopedShift { value.donorSync = .manual }
        if value.cuts != .donor, ![L5Mode.auto, .donor].contains(value.fix.l5Mode), donorL6TimingVersion.isEmpty,
           !(scopedShift && donorTimingForMux) { value.donorShift = nil }

        struct Recipe: Encodable { let sources: [FileStamp]; let options: GenerateOptions }
        var dependencies = [source, donor, value.cuts.url, value.fix.l5File, value.fix.editorFile, value.analysisL5.l5File].compactMap { $0 }
        if let json = options.fix.editorFile, let source = try EditorJSON.sourceRPU(in: json) { dependencies.append(source) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let recipe = try encoder.encode(Recipe(sources: dependencies.map(FileStamp.init) + originalRPUs, options: value))
        return FileStamp.hash(donorL6TimingVersion + String(decoding: recipe, as: UTF8.self))
    }
    public func resumeArtifacts(recipe: String? = nil) throws -> [WorkingFileCandidate] {
        guard [.hevc, .mkv, .mp4].contains(resolvedOutput) else { return [] }
        return try hybridPlan(generatedRPU: nil, fix: options.fix).resumeArtifacts(generation: recipe ?? workingRecipe())
    }
}
