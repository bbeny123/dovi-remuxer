import Foundation
import Synchronization
import DoviRemuxerCore

func checkReusedRPUIdentity(_ root: URL, source: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    for generated in [false, true] {
        let folder = root.appendingPathComponent(generated ? "replaced-generated-rpu" : "replaced-final-rpu")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        try TemporaryStorage.prepare(configuration.tempURL)
        let service = RPUService(tools: tools, temp: configuration.tempURL)
        let base = folder.appendingPathComponent("Base.mkv"), cuts = folder.appendingPathComponent("cuts.txt")
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["--quiet", "-o", base.path, "--default-duration", "0:24fps", "=" + source.path], allowedExitCodes: [0, 1]), job: "Fixture", stage: "Fixture")
        try "0\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
        let output = folder.appendingPathComponent("output")
        let store = try WorkingFileStore(source: base, output: output, temp: configuration.tempURL, options: WorkingFiles())
        var hybrid = HybridOptions(input: base, configuration: configuration)
        hybrid.output = .hevc; hybrid.remux.outputDirectory = output; hybrid.remux.createSubfolder = false
        var generate = GenerateOptions(input: base, configuration: configuration)
        generate.output = .rpu; generate.cuts = .file(cuts); generate.mastering = .p3_1000
        generate.fix.l5Mode = .manual; generate.fix.fixL6 = false
        generate.remux.outputDirectory = output; generate.remux.createSubfolder = false
        let hybridPlan = try HybridPlan(base: base, options: hybrid)
        let generatePlan = try GeneratePlan(source: base, options: generate)
        let recipe = try generated ? generatePlan.workingRecipe() : hybridPlan.workingRecipe()
        let kind: WorkingFileKind = generated ? .generatedRPU : .finalRPU
        let cached = try store.path(kind, recipe: recipe)
        try manager.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: rpu, to: cached)
        let bytes = try Data(contentsOf: cached)
        let replaced = Mutex(false), mutationError = Mutex<String?>(nil)
        let log: LogSink = { event in
            guard event.level == .command,
                  generated ? event.tool == "ffprobe" : event.tool == "ffmpeg" && event.stage == "Base HEVC",
                  replaced.withLock({ value in if value { return false }; value = true; return true }) else { return }
            do { try bytes.write(to: cached, options: .atomic) }
            catch { mutationError.withLock { $0 = error.localizedDescription } }
        }
        var rejected = false, failure: String?
        do {
            if generated { _ = try GenerateJob(plan: generatePlan, tools: tools, service: service, configuration: configuration, runner: runner, log: log).run() }
            else { _ = try HybridJob(plan: hybridPlan, tools: tools, service: service, runner: runner, log: log).run() }
        } catch { rejected = true; failure = error.localizedDescription }
        let final = try generated ? generatePlan.outputURL() : hybridPlan.outputFiles()[0]
        try expect(replaced.withLock { $0 } && mutationError.withLock { $0 == nil }, "Reused \(kind.title) reaches its replacement point: \(failure ?? "no failure")")
        try expect(rejected && !manager.fileExists(atPath: final.path), "Replaced RPU cannot publish a result using its old metadata")
        try expect(try store.candidates(kind, recipe: recipe).allSatisfy { !$0.verified }, "Old metadata cannot verify the replacement RPU")
    }
}

func checkAutomaticProResIdentity(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("replaced-auto-prores"), manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let base = folder.appendingPathComponent("Base.hevc"), cuts = folder.appendingPathComponent("cuts.txt"), l5 = folder.appendingPathComponent("l5.json")
    try manager.copyItem(at: source, to: base)
    let movie = folder.appendingPathComponent(base.lastPathComponent + ".ProRes.mov")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-r", "24", "-i", base.path, "-c:v", "prores_ks", "-profile:v", "0", "-pix_fmt", "yuv422p10le", movie.path]), job: "Fixture", stage: "Fixture")
    _ = try MOVMasteringMinimum.repairInPlace(movie)
    let stamp = try FileStamp(movie)
    try "0\n4\n8\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    try Data(#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":8,"bottom":8,"left":0,"right":0}],"edits":{"all":0,"4-7":1}}"#.utf8).write(to: l5)
    var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
    var options = GenerateOptions(input: base, configuration: configuration)
    options.encoder = .software; options.profile = 0; options.cuts = .file(cuts); options.mastering = .p3_1000
    options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.separateAnalysisL5 = true; options.analysisL5.l5Mode = .file; options.analysisL5.l5File = l5
    options.remux.outputDirectory = folder.appendingPathComponent("output"); options.remux.createSubfolder = false
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let plan = try GeneratePlan(source: base, options: options)
    let replaced = Mutex(false), mutationError = Mutex<String?>(nil)
    let log: LogSink = { event in
        guard event.level == .success, event.stage.hasPrefix("cm_analyze"),
              replaced.withLock({ value in if value { return false }; value = true; return true }) else { return }
        do { try FileManager.default.setAttributes([.modificationDate: stamp.modified.addingTimeInterval(10)], ofItemAtPath: movie.path) }
        catch { mutationError.withLock { $0 = error.localizedDescription } }
    }
    var rejected = false, failure: String?
    do { _ = try GenerateJob(plan: plan, tools: tools, service: service, configuration: configuration, runner: runner, log: log).run() }
    catch { rejected = true; failure = error.localizedDescription }
    try expect(replaced.withLock { $0 } && mutationError.withLock { $0 == nil }, "The automatic ProRes reaches the analysis replacement point: \(failure ?? "no failure")")
    try expect(rejected && !manager.fileExists(atPath: try plan.outputURL().path), "Analysis cannot combine different automatic ProRes revisions")
    let store = try WorkingFileStore(source: base, output: options.remux.outputDirectory, temp: configuration.tempURL, options: options.remux.workingFiles)
    try expect(try store.candidates(.generatedRPU, recipe: plan.workingRecipe()).isEmpty, "Mixed ProRes analysis cannot register a Generated RPU")
}
