import Foundation
import DoviRemuxerCore

func publishedArtifact(in root: URL, containing name: String) throws -> URL {
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        .filter { $0.lastPathComponent.contains(name) && !$0.lastPathComponent.hasPrefix(".dovi_remuxer-") }
    guard files.count == 1 else { throw DoviRemuxerError("Expected one published \(name) in \(root.path), found \(files.count)") }
    return files[0]
}

func checkMetadataPublication(_ root: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    for level: LogLevel in [.success, .reused] {
        let folder = root.appendingPathComponent("metadata-publication-" + level.rawValue)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Input.bin")
        try FileManager.default.copyItem(at: rpu, to: input)
        let service = RPUService(tools: tools, temp: folder)
        _ = try service.activeArea(input, runner: runner)
        let file = try service.exportMetadata(input, types: [.l5], runner: runner)[.l5]!
        if level == .success { try FileManager.default.removeItem(at: file) }
        let replacement = PublishedFileReplacement(file, stage: LogStage.metadata, level: level)
        var rejected = false
        do { _ = try service.activeArea(input, runner: runner, log: replacement.observe) }
        catch { rejected = true }
        try expect(replacement.succeeded && rejected, "A valid L5 replaced after \(level.rawValue) cannot enter either parsed or cached metadata")
    }
}

func checkExportRPUPublication(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let reused = root.appendingPathComponent("export-existing-rpu-publication")
    var configuration = Configuration(); configuration.tempDirectory = reused.appendingPathComponent("temp").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let original = try service.extract(source, persistIntermediate: false, runner: runner)
    var reusedOptions = ExportOptions(configuration: configuration)
    reusedOptions.outputDirectory = reused.appendingPathComponent("output"); reusedOptions.kinds = [.l5, .cuts]
    let reusedAsset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
    let reusedPlan = try ExportPlan(input: source, asset: reusedAsset, options: reusedOptions)
    let replacement = PublishedFileReplacement(original, stage: LogStage.rpuExtraction, level: .reused)
    var rejected = false
    do { _ = try reusedPlan.task(tools: tools, service: service).run(runner, replacement.observe) }
    catch { rejected = true }
    try expect(replacement.succeeded && rejected && !FileManager.default.fileExists(atPath: reusedPlan.items[0].output.path),
               "An existing Original RPU replaced after validation cannot supply movie metadata")
    for sample in [false, true] {
        let folder = root.appendingPathComponent("export-rpu-publication-\(sample)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Input." + source.pathExtension)
        try FileManager.default.copyItem(at: source, to: input)
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        var options = ExportOptions(configuration: config)
        options.outputDirectory = folder.appendingPathComponent("output"); options.kinds = [.rpu, .l5, .cuts]
        options.sampleSeconds = sample ? 0.25 : nil
        let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let replacement = PublishedFileReplacement(stage: "Streams") { try publishedArtifact(in: folder, containing: ".Original.bin") }
        var rejected = false, failure: String?
        do { _ = try plan.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Full metadata RPU reaches publication with sampled export \(sample): \(failure ?? "no error")")
        try expect(rejected && !FileManager.default.fileExists(atPath: plan.items.first { $0.kind == .l5 }!.output.path),
                   "A replaced joint RPU cannot supply L5/Cuts for the original movie, including beside a sample RPU")
    }
}

func checkTopsubsPublication(_ root: URL, source: URL, asset: MediaAsset?, tools: Tools, runner: ToolRunner) throws {
    try checkTopsubsSymlinks(root, source: source, asset: asset, tools: tools, runner: runner)
    for maximumY in [100, 600] {
        let folder = root.appendingPathComponent("topsubs-publication-\(asset == nil)-\(maximumY)")
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        var options = ExportOptions(configuration: config)
        options.outputDirectory = folder.appendingPathComponent("output"); options.kinds = [.topsubs]
        options.maximumY = maximumY; options.topsubsLanguages.all = true
        let plan = try ExportPlan(input: source, asset: asset, options: options)
        let sup = plan.items[0].output
        let replacement = PublishedFileReplacement(sup, stage: asset == nil ? "SUP" : "Tracks")
        var rejected = false, failure: String?
        do { _ = try plan.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Standalone/embedded SUP reaches publication: \(failure ?? "no error")")
        let index = sup.deletingPathExtension().appendingPathComponent("Y-\(maximumY)").appendingPathComponent(TopsubsIndex.filename)
        try expect(rejected && !FileManager.default.fileExists(atPath: index.path), "A replacement SUP cannot supply a Topsubs index, even with no qualifying PNG")
    }
}

func checkRemuxWorkingPublication(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    let cases: [(String, String, OutputFormat)] = [
        ("Base HEVC and timestamps", "Extracted timestamps-", .mkv), ("HEVC inject", ".Hybrid-", .mkv), ("DV configuration", ".Mux-", .mp4)
    ]
    for (stage, name, format) in cases {
        let folder = root.appendingPathComponent("remux-publication-" + name)
        var request = original
        request.options.tempDirectory = folder.appendingPathComponent("temp")
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = format
        let replacement = PublishedFileReplacement(stage: stage) { try publishedArtifact(in: folder, containing: name) }
        var rejected = false, failure: String?
        do { _ = try RemuxJob(tools: tools, runner: runner).run(request, log: replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Fixed Remux reaches \(stage): \(failure ?? "no error")")
        try expect(rejected && !FileManager.default.fileExists(atPath: try request.plan().output.path), "A replaced fixed-video input cannot publish a remux")
    }
}

func checkPreparedRemuxPublication(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    try checkPreparedRemuxRecovery(root, asset: asset, tools: tools, runner: runner)
    try checkPreparedStagingOwnership(root, asset: asset, tools: tools, runner: runner)
    try checkPreparedRemuxSymlink(root, asset: asset, tools: tools, runner: runner)
    for reuse in [false, true] {
        let folder = root.appendingPathComponent("prepared-remux-publication-\(reuse)")
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
        if reuse {
            let interrupted = ToolRunner()
            do {
                _ = try RemuxJob(tools: tools, runner: interrupted).run(request) { event in
                    if event.stage == LogStage.mux && event.level == .command { interrupted.cancel() }
                }
                throw DoviRemuxerError("Expected interruption before mux")
            } catch is CancellationError {}
        }
        let replacement = PublishedFileReplacement(stage: reuse ? "HEVC" : LogStage.mux, level: reuse ? .reused : .command) {
            try publishedArtifact(in: folder, containing: ".Mux-")
        }
        var rejected = false, failure: String?
        do { _ = try RemuxJob(tools: tools, runner: runner).run(request, log: replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Prepared MP4 input reaches \(reuse ? "reuse" : "mux"): \(failure ?? "no error")")
        try expect(rejected && !FileManager.default.fileExists(atPath: try request.plan().output.path), "A replaced prepared MKV cannot supply an ordinary MP4 remux")
    }
}

func checkChapterPublication(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    for format: OutputFormat in [.mkv, .mp4] {
        let folder = root.appendingPathComponent("chapter-publication-" + format.rawValue)
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = format
        request.options.keepChapters = true
        request.options.sourceOffsets[asset.url.resolvingSymlinksInPath().path] = format == .mkv ? -0.25 : 0.25
        let replacement = PublishedFileReplacement(stage: LogStage.mux, level: .command) { try publishedArtifact(in: folder, containing: ".Chapters.") }
        var rejected = false, failure: String?
        do { _ = try RemuxJob(tools: tools, runner: runner).run(request, log: replacement.observe) }
        catch { rejected = true; failure = error.localizedDescription }
        try expect(replacement.succeeded, "Shifted \(format.rawValue) chapters reach mux: \(failure ?? "no error")")
        try expect(rejected && !FileManager.default.fileExists(atPath: try request.plan().output.path), "A mux cannot publish replaced generated chapters")
    }
}
