import Foundation
import Synchronization
import DoviRemuxerCore

/// Six DV 8 frames as raw HEVC, with the RPU and the video without it.
struct HybridResumeFixture {
    let root: URL, raw: URL, source: URL, rpu: URL, asset: MediaAsset
    let config: Configuration, tools: Tools, service: RPUService, runner = ToolRunner(timeout: 90)

    init(_ root: URL) throws {
        self.root = root
        tools = try Tools(configuration: Configuration())
        raw = try hybridRaw(root, tools: tools, runner: runner)
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent("resume-temp").path
        self.config = config
        service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        source = root.appendingPathComponent("Resume.hevc")
        rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: runner)
        try service.inject(rpu, into: raw, output: source, source: raw, runner: runner)
        asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    }
}

func checkHybridResumption(_ root: URL) throws {
    let fixture = try HybridResumeFixture(root)
    let (raw, source, rpu, asset, config) = (fixture.raw, fixture.source, fixture.rpu, fixture.asset, fixture.config)
    let (tools, service, runner) = (fixture.tools, fixture.service, fixture.runner)
    var options = HybridOptions(input: source, configuration: config)
    options.useDonorRPU = false; options.output = .mkv; options.fps = "24"
    options.remux.outputDirectory = root.appendingPathComponent("resumed")
    options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
    var plan = try HybridPlan(base: source, asset: asset, options: options)
    let store = try plan.workingStore(), recipe = try plan.workingRecipe()
    let video = try store.path(.hybridHEVC, recipe: recipe), finalRPU = try store.path(.finalRPU, recipe: recipe)
    try FileManager.default.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: video)
    let metadata = WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8)
    // Recording both stages, then deleting only the earlier artifact, models last-use cleanup.
    try FileManager.default.createDirectory(at: finalRPU.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: rpu, to: finalRPU)
    try store.remember(.finalRPU, recipe: recipe, files: [finalRPU], owned: true, metadata: metadata)
    try store.remember(.hybridHEVC, recipe: recipe, files: [video], owned: false, metadata: metadata)
    try FileManager.default.removeItem(at: finalRPU)
    let mux = try store.path(.muxMKV, recipe: recipe)
    try Data("unreadable later checkpoint".utf8).write(to: mux)
    let mkv = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
    try expect(FileManager.default.fileExists(atPath: mkv.path) && service.cachedExtraction(source) == nil,
               "ready Hybrid HEVC muxes without reconstructing the missing Final or Original RPU")
    try expect(FileManager.default.fileExists(atPath: video.path), "borrowed Hybrid HEVC survives successful mux")
    try FileManager.default.removeItem(at: mux)
    try FileManager.default.copyItem(at: mkv, to: mux)
    try store.remember(.muxMKV, recipe: recipe, files: [mux], owned: false, metadata: metadata)
    try FileManager.default.removeItem(at: video)
    options.output = .mp4; plan = try HybridPlan(base: source, asset: asset, options: options)
    let mp4 = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
    try expect(FileManager.default.fileExists(atPath: mp4.path) && service.cachedExtraction(source) == nil,
               "ready Mux MKV finishes MP4 without recreating HEVC or RPU")
    let summary = try service.summary(service.extract(mp4, runner: runner), runner: runner)
    try expect(summary.profile == 8 && summary.frames == 6, "resumed mux preserves all DV frames")
    var generate = GenerateOptions(input: source, configuration: config)
    generate.output = .hevc; generate.remux.outputDirectory = root.appendingPathComponent("generate-resumed")
    generate.fix.l5Mode = .manual; generate.fps = "24"
    let generated = try GeneratePlan(source: source, options: generate)
    let generatedStore = try WorkingFileStore(source: source, output: generated.outputURL().deletingLastPathComponent(), temp: config.tempURL, options: generate.remux.workingFiles)
    let generatedRecipe = try generated.workingRecipe()
    let ready = try generatedStore.path(.hybridHEVC, recipe: generatedRecipe)
    try FileManager.default.copyItem(at: source, to: ready)
    try generatedStore.remember(.hybridHEVC, recipe: generatedRecipe, files: [ready], owned: false, metadata: metadata)
    try Data("unreadable later generated checkpoint".utf8).write(to: generatedStore.path(.muxMKV, recipe: generatedRecipe))
    let irrelevant = generatedStore.output.appendingPathComponent(source.lastPathComponent + ".Generated.bin")
    try FileManager.default.createDirectory(at: irrelevant.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("unreadable earlier RPU".utf8).write(to: irrelevant)
    let irrelevantFinal = try generatedStore.path(.finalRPU, recipe: generatedRecipe)
    try Data("unreadable earlier Final RPU".utf8).write(to: irrelevantFinal)
    let events = Recorder<LogEvent>()
    var noAnalysis = config; noAnalysis.tools["cm_analyze"] = "/missing/cm_analyze"
    let withoutCM = try Tools(configuration: noAnalysis)
    let resumed = try GenerateJob(plan: generated, tools: withoutCM, service: service, configuration: noAnalysis, runner: runner, log: events.fullLog).run()[0]
    try expect(FileManager.default.fileExists(atPath: resumed.path) && service.cachedExtraction(source) == nil,
               "Generate resumes ready Hybrid HEVC without cm_analyze, ProRes or Base RPU")
    try expect(!events.values.contains { $0.level == .command && ($0.message.contains(irrelevantFinal.lastPathComponent) || $0.message.contains(irrelevant.lastPathComponent)) },
               "ready video avoids even inspecting earlier Final and Generated RPU contents")
    generate.output = .rpu; generate.remux.outputDirectory = root.appendingPathComponent("generated-rpu-resumed")
    let rpuPlan = try GeneratePlan(source: source, options: generate)
    let cached = try WorkingFileStore(source: source, output: rpuPlan.outputURL().deletingLastPathComponent(), temp: config.tempURL, options: generate.remux.workingFiles)
    let generatedRPU = try cached.path(.generatedRPU, recipe: rpuPlan.workingRecipe())
    try FileManager.default.createDirectory(at: generatedRPU.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: rpu, to: generatedRPU)
    try cached.remember(.generatedRPU, recipe: rpuPlan.workingRecipe(), files: [generatedRPU], owned: false,
        metadata: WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8, l5: L5Configuration(area: ActiveArea()), fps: "24"))
    try Data("unreadable final RPU".utf8).write(to: cached.path(.finalRPU, recipe: rpuPlan.workingRecipe()))
    let finishedRPU = try GenerateJob(plan: rpuPlan, tools: withoutCM, service: service, configuration: noAnalysis, runner: runner).run()[0]
    try expect(try service.summary(finishedRPU, runner: runner).frames == 6, "ready Generated RPU completes without cm_analyze or a ProRes movie")
    var shifted = generate; shifted.donorShift = 17
    try expect(try GeneratePlan(source: source, options: shifted).workingRecipe() == rpuPlan.workingRecipe(), "track-only Donor timing must not invalidate generated video")
    var sample = generate; sample.fps = "25"
    try expect(try GeneratePlan(source: source, options: sample).workingRecipe() != rpuPlan.workingRecipe(), "different analysis FPS must not share a generated working artifact")
    let container = root.appendingPathComponent("Raw reuse Base.mkv")
    try FileManager.default.copyItem(at: mkv, to: container)
    let containerAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(container, runner: runner)
    var rawOptions = options
    rawOptions.output = .hevc; rawOptions.remux.outputDirectory = root.appendingPathComponent("raw-reused")
    rawOptions.fix.l5Mode = .manual; rawOptions.fix.area = ActiveArea(top: 2)
    let rawPlan = try HybridPlan(base: container, asset: containerAsset, options: rawOptions)
    let rawStore = try rawPlan.workingStore()
    let broken = try rawStore.path(.baseHEVC, recipe: rawPlan.baseHEVCRecipe(rawPlan.workingRecipe(), losesEL: false))
    try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("unreadable Base HEVC".utf8).write(to: broken)
    let borrowed = container.deletingLastPathComponent().appendingPathComponent(try MediaName.derivedName(container, suffix: "Base.hevc"))
    try FileManager.default.copyItem(at: source, to: borrowed)
    let borrowedStamp = try FileStamp(borrowed), brokenStamp = try FileStamp(broken)
    let restored = try HybridJob(plan: rawPlan, tools: tools, service: service, runner: runner).run()[0]
    try expect(try service.summary(service.extract(restored, runner: runner), runner: runner).frames == 6,
               "unreadable preferred Base HEVC falls back to a valid borrowed alternative")
    try expect(try FileStamp(borrowed) == borrowedStamp && FileStamp(broken) == brokenStamp,
               "recovery preserves both borrowed and rejected working files")
    try checkDonorShiftResumption(root, raw: raw, tools: tools, runner: runner)
    try checkGeneratedFrameRateResumption(root, source: source, rpu: rpu, tools: tools, runner: runner)
    try checkResumedGenerateCleanup(root, source: source, rpu: rpu, tools: tools, runner: runner)
    try checkPublishedHybridReuse(root, source: source, tools: tools, runner: runner)
    try checkResumedHEVCCleanup(root, source: source, tools: tools, runner: runner)
    print("✓ Backward resumption from Hybrid HEVC and Mux MKV passed with real muxers and missing upstream artifacts.")
}

private func checkResumedHEVCCleanup(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default
    for kind in [WorkingFileKind.hybridHEVC, .muxMKV] {
        for owned in [false, true] {
            let directory = root.appendingPathComponent("resume-hevc-cleanup-\(kind.rawValue)-\(owned)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let input = directory.appendingPathComponent("Movie.hevc")
            try fm.copyItem(at: source, to: input)
            var configuration = Configuration(); configuration.tempDirectory = directory.appendingPathComponent("work").path
            try TemporaryStorage.prepare(configuration.tempURL)
            let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
            let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(input, runner: runner)
            var options = HybridOptions(input: input, configuration: configuration)
            options.useDonorRPU = false; options.output = .hevc; options.fps = "24"
            options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
            options.remux.outputDirectory = directory.appendingPathComponent("output")
            let plan = try HybridPlan(base: input, asset: asset, options: options)
            let store = try plan.workingStore(), recipe = try plan.workingRecipe(), cached = try store.path(kind, recipe: recipe)
            try fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            func write(_ destination: URL) throws {
                if kind == .muxMKV {
                    try runner.media(tools["mkvmerge"], ["-o", destination.path, "--default-duration", "0:24fps", "=" + input.path])
                } else { try fm.copyItem(at: input, to: destination) }
            }
            let files: [FileStamp]
            if owned {
                let workspace = try TaskWorkspace(input: input, kind: "hybrid", root: configuration.tempURL, runner: runner, log: { _ in })
                files = try workspace.stage("Recovered video", inputs: [input], outputs: [cached]) { try write($0[0]) }
            } else { try write(cached); files = [try FileStamp(cached)] }
            try store.remember(kind, recipe: recipe, files: files, owned: owned,
                               metadata: WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8))
            let result = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
            try expect(fm.fileExists(atPath: cached.path) == !owned, "Finishing HEVC removes owned \(kind.title), retaining borrowed video")
            try expect(try FileChecksum.sha256(service.extract(result, runner: runner)) == FileChecksum.sha256(service.extract(input, runner: runner)),
                       "Resumed \(kind.title) preserves every RPU byte in final HEVC")
        }
    }
}

private func checkPublishedHybridReuse(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    for format in [HybridOutput.mkv, .mp4, .hevc] {
        var configuration = Configuration()
        configuration.tempDirectory = root.appendingPathComponent("published-\(format.rawValue)-temp").path
        let base = root.appendingPathComponent("Published-\(format.rawValue).hevc")
        try FileManager.default.copyItem(at: source, to: base)
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(base, runner: runner)
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        var options = HybridOptions(input: base, configuration: configuration)
        options.useDonorRPU = false; options.output = .hevc; options.fps = "24"
        options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
        options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
        let outputPath = root.appendingPathComponent("published-\(format.rawValue)-output").path
        options.remux.outputDirectory = URL(fileURLWithPath: outputPath)
        let first = try HybridPlan(base: base, asset: asset, options: options)
        let hevc = try HybridJob(plan: first, tools: tools, service: service, runner: runner).run()[0]
        let retained = try FileStamp(hevc)
        options.remux.outputDirectory = URL(fileURLWithPath: outputPath)
        let restarted = try HybridPlan(base: base, asset: asset, options: options)
        let reused = try HybridJob(plan: restarted, tools: tools, service: service, runner: runner).run()[0]
        try expect(try FileStamp(reused) == retained, "Rebuilding a Hybrid plan after its output directory was created reuses the result")
        options.output = format
        if format == .hevc { options.remux.outputDirectory.appendPathComponent("copy") }
        let next = try HybridPlan(base: base, asset: asset, options: options)
        let movie = try HybridJob(plan: next, tools: tools, service: service, runner: runner).run()[0]
        try expect((try? FileStamp(hevc)) == retained, "A published HEVC survives later \(format.rawValue) reuse")
        try expect(try FileChecksum.sha256(service.extract(movie, runner: runner)) == FileChecksum.sha256(service.extract(hevc, runner: runner)),
                   "Reusing a published HEVC preserves all RPU bytes")
        if format == .hevc {
            try FileManager.default.removeItem(at: hevc)
            _ = try TemporaryStorage.clean(configuration.tempURL)
            func injections(_ options: HybridOptions) throws -> Int {
                let commands = Mutex(0), fresh = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
                _ = try HybridJob(plan: HybridPlan(base: base, asset: asset, options: options), tools: tools, service: fresh, runner: runner) { event in
                    if event.level == .command, event.message.contains("inject-rpu") { commands.withLock { $0 += 1 } }
                }.run()
                return commands.withLock { $0 }
            }
            options.output = .mkv
            try expect(try injections(options) == 0, "A published copy is reused after the original result and working files are gone")
            options.fix.area = ActiveArea(top: 4); options.remux.filename = "Changed L5"
            try expect(try injections(options) == 1, "A published copy is not reused for different L5")
        }
    }
}

private func checkResumedGenerateCleanup(_ root: URL, source: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default
    var configuration = Configuration(); configuration.tempDirectory = root.appendingPathComponent("resume-cleanup-temp").path
    try TemporaryStorage.prepare(configuration.tempURL)
    var options = GenerateOptions(input: source, configuration: configuration)
    options.output = .mkv; options.fps = "24"; options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("resume-cleanup-output")
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
    let plan = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options), recipe = try plan.workingRecipe(), layersRecipe = try plan.felLayerRecipe()
    let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(), temp: configuration.tempURL, options: options.remux.workingFiles)
    let video = try store.path(.hybridHEVC, recipe: recipe), bl = try store.path(.felLayers, recipe: layersRecipe, component: "BL"), el = try store.path(.felLayers, recipe: layersRecipe, component: "EL")
    let borrowed = root.appendingPathComponent("borrowed-base.hevc"), generated = try store.path(.generatedRPU, recipe: recipe)
    let metadata = WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8)
    try fm.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: generated.deletingLastPathComponent(), withIntermediateDirectories: true)
    for file in [video, borrowed] { try fm.copyItem(at: source, to: file) }
    try fm.copyItem(at: rpu, to: generated)
    let retained = try [borrowed, generated].map(FileStamp.init)
    try store.remember(.hybridHEVC, recipe: recipe, files: [video], owned: false, metadata: metadata)
    try store.remember(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: false), files: [borrowed], owned: false)
    do {
        let workspace = try TaskWorkspace(input: source, kind: "generate", root: configuration.tempURL, runner: runner, log: { _ in })
        try workspace.stage("FEL BL and EL", inputs: [source], settings: layersRecipe, outputs: [bl, el]) { files in
            for file in files { try fm.copyItem(at: source, to: file) }
        }
        try store.remember(.felLayers, recipe: layersRecipe, files: [bl, el], owned: true)
        try store.remember(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: true), files: [bl], owned: true)
        try workspace.removeTemporary(el)
    }
    configuration.tools["cm_analyze"] = "/missing/cm_analyze"
    var failing = configuration; failing.tools["mkvmerge"] = "/usr/bin/false"
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    var failed = false
    do { _ = try GenerateJob(plan: plan, tools: Tools(configuration: failing), service: service, configuration: failing, runner: runner).run() }
    catch { failed = true }
    try expect(failed && fm.fileExists(atPath: bl.path), "Failed downstream mux retains owned Generate BL for retry")
    let produced = try GenerateJob(plan: plan, tools: Tools(configuration: configuration), service: service, configuration: configuration, runner: runner).run()[0]
    try expect(!fm.fileExists(atPath: bl.path) && (try [borrowed, generated].map(FileStamp.init)) == retained,
               "Successful downstream resumption removes owned BL, preserving borrowed video and RPU")
    try expect(try FileChecksum.sha256(service.extract(produced, runner: runner)) == FileChecksum.sha256(rpu),
               "Resumed mux keeps the original RPU bytes")
    let published = try FileStamp(produced)
    options.remux.outputDirectory = URL(fileURLWithPath: options.remux.outputDirectory.path)
    let restarted = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
    let reused = try GenerateJob(plan: restarted, tools: Tools(configuration: configuration), service: service, configuration: configuration, runner: runner).run()[0]
    try expect(try FileStamp(reused) == published, "Rebuilding a Generate plan after its output directory was created reuses the result")
}
