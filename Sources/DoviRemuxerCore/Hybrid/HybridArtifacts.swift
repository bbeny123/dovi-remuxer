import Foundation

extension HybridPlan {
    public func workingStore() throws -> WorkingFileStore {
        try WorkingFileStore(source: base, output: outputURL().deletingLastPathComponent(), temp: options.remux.tempDirectory, options: options.remux.workingFiles)
    }
    func originalRPUInputs(configuration: Configuration) throws -> [FileStamp] {
        var sources = [base]
        if let donor, options.useDonorRPU || [.auto, .donor].contains(options.fix.l5Mode)
            || options.fix.fixL6 && [.auto, .donor].contains(options.fix.l6Mode) || donorTimingForMux {
            sources.append(donor)
        }
        return try RPUService.originalRPUInputs(sources, outputDirectory: outputURL().deletingLastPathComponent(),
                                                temp: options.remux.tempDirectory, configuration: configuration)
    }

    public func workingRecipe(generation: String? = nil, configuration: Configuration = Configuration()) throws -> String {
        if let generation { return generation }
        return try workingRecipe(originalRPUs: originalRPUInputs(configuration: configuration))
    }

    /// A full copy depends only on Base and its layers, so it survives changes to other settings.
    static func baseHEVCRecipe(_ base: URL, losesEL: Bool) throws -> String {
        try FileStamp.hash("base-hevc|\(losesEL ? "bl" : "full")|" + FileStamp(base).key)
    }
    public func baseHEVCRecipe(_ recipe: String, losesEL: Bool) throws -> String {
        try options.remux.sampleSeconds == nil ? Self.baseHEVCRecipe(base, losesEL: losesEL) : recipe
    }

    func workingRecipe(originalRPUs: [FileStamp]) throws -> String {
        var value = options
        let mayUseDonorL6 = donor != nil && value.fix.fixL6 && [.auto, .donor].contains(value.fix.l6Mode)
        let timedDonorL6 = !value.useDonorRPU && mayUseDonorL6
        let sample = value.remux.sampleSeconds
        value.remux = RemuxOptions(input: base, configuration: Configuration())
        value.remux.title = ""; value.remux.filename = ""; value.remux.outputDirectory = URL(fileURLWithPath: "/")
        value.remux.tempDirectory = URL(fileURLWithPath: "/"); value.remux.sampleSeconds = sample
        value.remux.createSubfolder = false; value.remux.keepYear = false; value.output = .rpu; value.donorSources = []
        if value.fix.l5Mode != .file { value.fix.l5File = nil }
        if value.sync == .auto { value.shift = 0 }
        else { value.automaticShift = nil }
        if !value.useDonorRPU, ![L5Mode.auto, .donor].contains(value.fix.l5Mode), !timedDonorL6 {
            value.sync = .manual; value.shift = 0; value.automaticShift = nil
        }

        struct Recipe: Encodable { let sources: [FileStamp]; let options: HybridOptions; let timedDonorL6: Bool }
        var dependencies = [base, donor, value.fix.l5File, value.fix.editorFile].compactMap { $0 }
        if let generatedRPU { dependencies.append(generatedRPU) }
        if let json = options.fix.editorFile, let source = try EditorJSON.sourceRPU(in: json) { dependencies.append(source) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var version = ""
        if sample != nil {
            version = resolvedOutput == .rpu ? "hybrid-rpu-sample-interval-v2|" : "hybrid-video-sample-frame-order|"
            if value.useDonorRPU, value.sync == .auto, value.fix.l5Mode == .auto, donor != nil {
                version += "auto-l5-full-overlap|"
            }
        }
        if mayUseDonorL6 && (!value.useDonorRPU || sample != nil) {
            version += "hybrid-aligned-l6|"
        }
        let recipe = try encoder.encode(Recipe(sources: dependencies.map(FileStamp.init) + originalRPUs, options: value, timedDonorL6: timedDonorL6))
        return FileStamp.hash(version + String(decoding: recipe, as: UTF8.self))
    }
    public func resumeArtifacts(generation: String? = nil) throws -> [WorkingFileCandidate] {
        guard resolvedOutput != .rpu else { return [] }
        let store = try workingStore(), recipe = try workingRecipe(generation: generation)
        return try store.candidates(.muxMKV, recipe: recipe) + store.candidates(.hybridHEVC, recipe: recipe)
    }
}
