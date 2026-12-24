import Foundation
import Synchronization
import DoviRemuxerCore

final class PublishedFileReplacement: Sendable {
    let file: @Sendable () throws -> URL
    let stage: String
    let level: LogLevel
    private let state = Mutex((attempted: false, error: String?.none))

    convenience init(_ file: URL, stage: String, level: LogLevel = .success) { self.init(stage: stage, level: level, file: { file }) }
    init(stage: String, level: LogLevel = .success, file: @escaping @Sendable () throws -> URL) {
        self.file = file; self.stage = stage; self.level = level
    }
    var succeeded: Bool { state.withLock { $0.attempted && $0.error == nil } }
    func observe(_ event: LogEvent) {
        guard event.level == level, event.stage == stage,
              state.withLock({ value in if value.attempted { return false }; value.attempted = true; return true }) else { return }
        do { let file = try file(); try Data(contentsOf: file).write(to: file, options: .atomic) }
        catch { state.withLock { $0.error = error.localizedDescription } }
    }
}

func checkPublishedHybridIdentity(_ root: URL, source: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    let cases: [(String, WorkingFileKind, HybridOutput)] = [
        ("Hybrid RPU", .finalRPU, .mkv), ("Final RPU", .finalRPU, .mkv), ("Base HEVC", .baseHEVC, .mkv),
        ("HEVC inject", .hybridHEVC, .mkv), ("DV configuration", .muxMKV, .mp4)
    ]
    for (stage, kind, output) in cases {
        let folder = root.appendingPathComponent("published-" + stage)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        let service = RPUService(tools: tools, temp: configuration.tempURL)
        let raw = folder.appendingPathComponent("DV.hevc"), base = folder.appendingPathComponent("Base.mkv")
        try service.inject(rpu, into: source, output: raw, source: source, runner: runner)
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["--quiet", "-o", base.path, "--default-duration", "0:24fps", "=" + raw.path], allowedExitCodes: [0, 1]), job: "Fixture", stage: "Fixture")
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(base, runner: runner)
        var options = HybridOptions(input: base, configuration: configuration)
        options.output = output; options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2, bottom: 2, left: 0, right: 0)
        options.fix.fixL6 = false; options.remux.outputDirectory = folder.appendingPathComponent("output"); options.remux.createSubfolder = false
        let plan = try HybridPlan(base: base, asset: asset, options: options)
        let store = try plan.workingStore(), planRecipe = try plan.workingRecipe()
        let recipe = kind == .baseHEVC ? try plan.baseHEVCRecipe(planRecipe, losesEL: false) : planRecipe
        let file = try stage == "Hybrid RPU" ? plan.prepare(service: service, runner: runner).fixed.rpu : store.path(kind, recipe: recipe)
        let replacement = PublishedFileReplacement(file, stage: stage)
        var rejected = false, failure: String?
        do {
            _ = try HybridJob(plan: plan, tools: tools, service: service, runner: runner) { event in
                // The shared extraction can publish timestamps before the Base HEVC.
                if kind != .baseHEVC || FileManager.default.fileExists(atPath: file.path) { replacement.observe(event) }
            }.run()
        }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Fresh \(kind.title) reaches publication: \(failure ?? "no error")")
        try expect(rejected && !manager.fileExists(atPath: try plan.outputFiles()[0].path), "A replacement \(kind.title) cannot become the final movie")
        try expect(try store.candidates(kind, recipe: recipe).allSatisfy { !$0.verified }, "Publication cannot bless a replacement with the produced artifact's metadata")
    }
}

func checkPublishedGenerateIdentity(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    for stage in ["ProRes", "cm_analyze 0–11", "Merge XML", "Generate RPU", "Generated RPU"] {
        let folder = root.appendingPathComponent("published-" + stage)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = folder.appendingPathComponent("Base.hevc"), cuts = folder.appendingPathComponent("cuts.txt")
        try manager.copyItem(at: source, to: base)
        try (stage == "Merge XML" ? "0\n6\n12\n" : "0\n12\n").write(to: cuts, atomically: true, encoding: .utf8)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        var options = GenerateOptions(input: base, configuration: configuration)
        options.encoder = .software; options.profile = 0; options.cuts = .file(cuts); options.mastering = .p3_1000
        options.fix.l5Mode = .manual; options.fix.fixL6 = false
        if stage == "Merge XML" {
            let l5 = folder.appendingPathComponent("analysis-l5.json")
            try Data(#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":8,"bottom":8,"left":0,"right":0}],"edits":{"all":0,"6-11":1}}"#.utf8).write(to: l5)
            options.separateAnalysisL5 = true
            options.analysisL5.l5Mode = .file; options.analysisL5.l5File = l5
        }
        options.remux.outputDirectory = folder.appendingPathComponent("output"); options.remux.createSubfolder = false
        let plan = try GeneratePlan(source: base, options: options)
        let store = try WorkingFileStore(source: base, output: options.remux.outputDirectory, temp: configuration.tempURL, options: options.remux.workingFiles)
        // ProRes names include provenance; find the published MOV in this fixture’s namespace.
        let temp = configuration.tempURL
        let replaced = Mutex(false), mutationError = Mutex<String?>(nil)
        let log: LogSink = { event in
            guard event.level == .success, event.stage == stage,
                  replaced.withLock({ value in if value { return false }; value = true; return true }) else { return }
            do {
                let file: URL
                if stage == "Generated RPU" { file = try store.path(.generatedRPU, recipe: plan.workingRecipe()) }
                else if stage == "ProRes" {
                    let files = FileManager.default.enumerator(at: TemporaryStorage.namespace(temp), includingPropertiesForKeys: nil)!
                    guard let movie = files.compactMap({ $0 as? URL }).first(where: { $0.pathExtension == "mov" }) else { throw DoviRemuxerError("No published MOV") }
                    file = movie
                } else {
                    let name = stage == "Merge XML" ? "Analysis complete-" : stage == "Generate RPU" ? "XML RPU-" : "Analysis 0-11-"
                    file = try publishedArtifact(in: folder, containing: name)
                }
                try Data(contentsOf: file).write(to: file, options: .atomic)
            } catch { mutationError.withLock { $0 = error.localizedDescription } }
        }
        let service = RPUService(tools: tools, temp: configuration.tempURL)
        var rejected = false, failure: String?
        do { _ = try GenerateJob(plan: plan, tools: tools, service: service, configuration: configuration, runner: runner, log: log).run() }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replaced.withLock { $0 } && mutationError.withLock { $0 == nil }, "Fresh \(stage) reaches publication: \(failure ?? "no error")")
        try expect(rejected && !manager.fileExists(atPath: try plan.outputURL().path), "A replacement \(stage) cannot publish the generated result")
        try expect(try store.candidates(.generatedRPU, recipe: plan.workingRecipe()).allSatisfy { !$0.verified }, "A replacement cannot acquire the generated recipe")
    }
}

func checkPublishedExportIdentity(_ root: URL, source: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    var configuration = Configuration(); configuration.tempDirectory = root.appendingPathComponent("published-export-temp").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    var options = ExportOptions(configuration: configuration)
    options.outputDirectory = root.appendingPathComponent("published-export"); options.sampleSeconds = 0.25
    options.kinds = [.hevc, .rpu, .cuts]; options.layers = [.combined]
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let full = plan.items.first { $0.kind == .hevc }!.output, rpu = plan.items.first { $0.kind == .rpu }!.output
    let replacement = PublishedFileReplacement(full, stage: "Streams")
    var rejected = false, failure: String?
    do { _ = try plan.task(tools: tools, service: service).run(runner, replacement.observe) }
    catch { rejected = true; failure = error.localizedDescription }
    try expect(replacement.succeeded, "Full HEVC reaches the dependent RPU export: \(failure ?? "no error")")
    try expect(rejected && !manager.fileExists(atPath: rpu.path), "Export cannot derive source RPU from a replaced Full HEVC")
    options.kinds = [.rpu]
    let fallback = try ExportPlan(input: source, asset: asset, options: options)
    let commands = Mutex<[String]>([])
    let files = try fallback.task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }
    try expect(files == [rpu] && commands.withLock { $0.contains { $0.contains(source.path) && $0.contains("extract-rpu") }
                                                   && !$0.contains { $0.contains(full.path) } },
               "An unselected, replaced Full HEVC is ignored and RPU comes from the source")
}

func checkPublishedFELIdentity(_ root: URL, source: URL, tools: Tools, configuration defaults: Configuration, runner: ToolRunner) throws {
    let manager = FileManager.default
    for (stage, component) in [("ProRes", "BL"), ("cm_analyze 0–3", "BL"), ("ProRes", "EL")] {
        let folder = root.appendingPathComponent("replaced-fel-" + component + "-" + stage)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let base = folder.appendingPathComponent("Base.hevc")
        try manager.copyItem(at: source, to: base)
        var configuration = defaults; configuration.tempDirectory = folder.appendingPathComponent("temp").path
        var options = GenerateOptions(input: base, configuration: configuration)
        options.output = .hevc; options.encoder = .software; options.profile = 0
        options.fix.l5Mode = .manual; options.fix.fixL6 = false
        options.remux.outputDirectory = folder.appendingPathComponent("output"); options.remux.createSubfolder = false
        let plan = try GeneratePlan(source: base, options: options)
        let store = try WorkingFileStore(source: base, output: options.remux.outputDirectory, temp: configuration.tempURL, options: options.remux.workingFiles)
        let layer = try store.path(.felLayers, recipe: plan.felLayerRecipe(), component: component)
        let replacement = PublishedFileReplacement(layer, stage: stage)
        let service = RPUService(tools: tools, temp: configuration.tempURL)
        var rejected = false, failure: String?
        do { _ = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "FEL \(component) reaches \(stage) replacement: \(failure ?? "no error")")
        if component == "BL" {
            try expect(rejected && !manager.fileExists(atPath: try plan.outputURL().path), "Generate cannot inject analysis from the old render into a replacement BL")
            try expect(try store.candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: true)).allSatisfy { !$0.verified }, "A BL changed after rendering cannot be registered under the old recipe")
        } else {
            try expect(!rejected && manager.fileExists(atPath: try plan.outputURL().path), "A completed FEL render does not need its discarded EL for later injection: \(failure ?? "no error")")
            try expect(manager.fileExists(atPath: layer.path), "Cleanup preserves a replaced EL it no longer owns")
            let indexes = manager.enumerator(at: folder, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "ffindex" }
            try expect(indexes.isEmpty, "Successful rendering removes the original private EL index after EL replacement")
        }
    }
}
