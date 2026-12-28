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
        try replacement.expectRejection("A valid L5 replaced after \(level.rawValue) cannot enter either parsed or cached metadata") {
            _ = try service.activeArea(input, runner: runner, log: $0)
        }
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
    try replacement.expectRejection(output: reusedPlan.items[0].output, "An existing Original RPU replaced after validation cannot supply movie metadata") {
        _ = try reusedPlan.task(tools: tools, service: service).run(runner, $0)
    }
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
        try replacement.expectRejection(output: plan.items.first { $0.kind == .l5 }!.output, "A replaced joint RPU cannot supply L5/Cuts for the original movie, including beside a sample RPU") {
            _ = try plan.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, $0)
        }
    }
}

func checkTopsubsPublication(_ root: URL, source: URL, asset: MediaAsset?, tools: Tools, runner: ToolRunner) throws {
    try checkTopsubsSymlinks(root, source: source, asset: asset, tools: tools, runner: runner)
    let folder = root.appendingPathComponent("topsubs-publication-\(asset == nil)")
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
    var options = ExportOptions(configuration: config)
    options.outputDirectory = folder.appendingPathComponent("output"); options.kinds = [.topsubs]
    options.maximumY = 600; options.topsubsLanguages.all = true; options.topsubsOutput = .imagesAndSUP
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let sup = plan.items[0].output
    let replacement = PublishedFileReplacement(sup, stage: asset == nil ? "SUP" : "Tracks")
    let index = plan.items[0].images!.appendingPathComponent(TopsubsIndex.filename)
    try replacement.expectRejection(output: index, "A replacement SUP cannot supply a Topsubs index") {
        _ = try plan.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, $0)
    }
}

func checkRemuxWorkingPublication(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("remux-publication")
    var request = original
    request.options.tempDirectory = folder.appendingPathComponent("temp")
    request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mkv
    let replacement = PublishedFileReplacement(stage: "HEVC inject") { try publishedArtifact(in: folder, containing: ".Hybrid-") }
    try replacement.expectRejection(output: request.plan().output, "A replaced fixed-video input cannot publish a remux") {
        _ = try RemuxJob(tools: tools, runner: runner).run(request, log: $0)
    }
}

func checkPreparedRemuxPublication(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    try checkPreparedRemuxRecovery(root, asset: asset, tools: tools, runner: runner)
    try checkPreparedStagingOwnership(root, asset: asset, tools: tools, runner: runner)
    let folder = root.appendingPathComponent("prepared-remux-publication")
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
    var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
    request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
    let replacement = PublishedFileReplacement(stage: LogStage.mux, level: .command) {
        try publishedArtifact(in: folder, containing: ".Mux-")
    }
    try replacement.expectRejection(output: request.plan().output, "A replaced prepared MKV cannot supply an ordinary MP4 remux") {
        _ = try RemuxJob(tools: tools, runner: runner).run(request, log: $0)
    }
}

func checkChapterPublication(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("chapter-publication")
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
    var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
    request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mkv
    request.options.keepChapters = true
    request.options.sourceOffsets[asset.url.resolvingSymlinksInPath().path] = -0.25
    let replacement = PublishedFileReplacement(stage: LogStage.mux, level: .command) { try publishedArtifact(in: folder, containing: ".Chapters.") }
    try replacement.expectRejection(output: request.plan().output, "A mux cannot publish replaced generated chapters") {
        _ = try RemuxJob(tools: tools, runner: runner).run(request, log: $0)
    }
}
