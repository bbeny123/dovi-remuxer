import Foundation
import DoviRemuxerCore

func checkExportIO(_ root: URL, source: URL, asset: MediaAsset, tools: Tools) throws {
    let base = root.appendingPathComponent("export-io")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let runner = ToolRunner(timeout: 45), reference = base.appendingPathComponent("reference.bin")
    _ = try runner.pipeline([ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
                            ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", reference.path, "-"])], job: "I/O reference", stage: "reference")
    var cases: [(String, HEVCLayer?, Bool, Bool)] = [
        ("implicit-rpu", nil, false, false), ("sample-and-full", .combined, true, false),
        ("sample-rpu-and-full", nil, true, true), ("sample-and-cached-full", .combined, true, true)
    ]
    if source.pathExtension.lowercased() == "mkv", asset.tracks.first(where: { $0.kind == .video })?.dvProfile == 7 {
        cases.append(("sample-bl-and-full", .base, false, false))
    }
    for (name, layer, sampledRPU, cacheFullRPU) in cases {
        let sampledVideo = layer != nil
        let folder = base.appendingPathComponent(name)
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        config.rpuLocation = .temp
        config.findRPUAtSource = false; config.findRPUInOutput = false
        if cacheFullRPU && !sampledVideo { config.rpuLocation = .output; config.findRPUInOutput = true }
        let service = RPUService(tools: tools, temp: URL(fileURLWithPath: config.tempDirectory), configuration: config)
        var options = ExportOptions(configuration: config)
        options.outputDirectory = folder.appendingPathComponent("outputs"); options.srtLanguages.all = true
        options.kinds = [.srt, .cuts, .l5]
        if let layer { options.kinds.insert(.hevc); options.layers = [layer] }
        if layer == .base { options.sampleSeconds = 0.75 }
        if sampledRPU { options.kinds.insert(.rpu); options.sampleSeconds = 0.5 }
        if cacheFullRPU { _ = try service.extract(source, outputDirectory: options.outputDirectory, runner: runner) }
        let plan = try ExportPlan(input: source, asset: asset, options: options), commands = Recorder<LogEvent>()
        let outputs = try plan.task(tools: tools, service: service).run(runner, commands.log)
        try expect(commands.values.filter { $0.stage == "Stream export" }.count == 1, "implicit full RPU and selected tracks share one source pass, including beside sampled HEVC")
        try expect(commands.values.filter { $0.stage == LogStage.metadata && $0.message.contains(" export -i ") }.count == 1, "Cuts and L5 share one RPU metadata export")
        guard let original = try service.existingOriginal(source, outputDirectory: options.outputDirectory, runner: runner) else {
            throw DoviRemuxerError("Export case \(name) did not retain a reusable original RPU")
        }
        try expect(try FileChecksum.sha256(original) == FileChecksum.sha256(reference), "shared implicit extraction preserves the complete original RPU bytes")
        try expect(try service.videoFrameCount(source, runner: runner) == service.summary(reference, runner: runner).frames, "the shared pass counts full video, not its first short HEVC sample")
        if layer == .base {
            let reads = commands.values.filter { $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(source.path) }
            try expect(reads.count == 1 && reads[0].message.contains("dovi_split=mode=bl") && reads[0].message.contains("dovi_split=mode=el_rpu"),
                       "Sampled BL and full DV7 metadata share one source read with a filtered RPU pipe")
        }
        if sampledVideo && cacheFullRPU {
            let cuts = plan.items.first { $0.kind == .cuts }!.output
            let sampleExtraction = commands.values.filter { $0.message.contains("extract-rpu") }
            try expect(sampleExtraction.count == 1 && sampleExtraction[0].stage == "Stream export"
                       && sampleExtraction[0].message.contains(source.path),
                       "With full RPU cached, sampled HEVC and RPU share one read of the source")
            try expect(try String(contentsOf: cuts, encoding: .utf8) == service.cuts(reference, runner: runner).txt,
                       "Cuts still come from the full RPU when its sample is exported separately")
        }
        if sampledRPU {
            let rpu = plan.items.first { $0.kind == .rpu }!.output
            let sampleSource = sampledVideo ? plan.items.first { $0.kind == .hevc }!.output : source
            let expected = folder.appendingPathComponent("sample-reference.bin")
            let arguments = ["-v", "error", "-i", sampleSource.path, "-map", "0:v:0"] + (sampledVideo ? [] : ["-t", "0.5"]) + ["-c:v", "copy", "-f", "hevc", "pipe:1"]
            _ = try runner.pipeline([ToolCommand(tools["ffmpeg"], arguments), ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", expected.path, "-"])], job: "Sample reference", stage: "reference")
            try expect(try FileChecksum.sha256(rpu) == FileChecksum.sha256(expected) && service.summary(rpu, runner: runner).frames < service.summary(reference, runner: runner).frames,
                       "sample RPU matches the actual sampled HEVC, including B-frame reorder packets")
        }
        let stamps = try outputs.map(FileStamp.init)
        commands.removeAll()
        _ = try plan.task(tools: tools, service: service).run(runner, commands.log)
        try expect(try outputs.map(FileStamp.init) == stamps && !commands.values.contains { $0.message.contains("ffmpeg") }, "completed metadata/track exports do not reread or rewrite the film")
    }
    try checkExportFullRPUReuse(base, source: source, asset: asset, reference: reference, tools: tools, runner: runner)
    try checkExportedRPUForMetadata(base, source: source, asset: asset, reference: reference, tools: tools, runner: runner)
    try checkCopiedRPUMetadataReuse(base, source: source, asset: asset, tools: tools, runner: runner)
    try checkExportedHEVCReuse(base, source: source, asset: asset, donor: reference, tools: tools)
    print("✓ Export implicit/full/sample stream grouping, exact RPU bytes and independent checkpoint reuse passed.")
}

private func checkExportFullRPUReuse(_ root: URL, source: URL, asset: MediaAsset, reference: URL, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("preserved-full-rpu-temp").path
    config.rpuLocation = .output; config.findRPUAtSource = false; config.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("preserved-full-rpu")
    options.kinds = [.hevc]; options.layers = [.enhancement]
    let el = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })[0]

    options.kinds = [.hevc, .rpu, .cuts]; options.layers = [.combined]; options.sampleSeconds = 0.5
    let sample = try ExportPlan(input: source, asset: asset, options: options)
    let commands = Recorder<String>()
    let files = try sample.task(tools: tools, service: service).run(runner, commands.log)
    let sourcePasses = commands.values.filter { $0.contains(tools["ffmpeg"].path) && $0.contains(source.path) }
    try expect(sourcePasses.count == 1 && sourcePasses[0].components(separatedBy: "-t 0.5").count == 3
               && commands.values.contains { $0.contains("extract-rpu") && $0.contains(el.path) },
               "Saved full EL supplies full RPU while both sample outputs share one bounded source pass")
    let cuts = files.first { $0.pathExtension == "txt" }!
    try expect(try String(contentsOf: cuts, encoding: .utf8) == service.cuts(reference, runner: runner).txt,
               "Full Cuts from the saved EL preserve the original frame numbers")

    options.kinds = [.rpu, .cuts]; options.sampleSeconds = nil
    let full = try ExportPlan(input: source, asset: asset, options: options)
    let rpu = full.items.first { $0.kind == .rpu }!.output, stamp = try FileStamp(rpu)
    try expect(full.reusableOutputs(in: Set(full.outputs)).contains(rpu),
               "Preflight accepts the verified full RPU previously published for Cuts")
    commands.removeAll()
    let reused = try full.task(tools: tools, service: service).run(runner, commands.log)
    try expect(try reused.contains(rpu) && FileStamp(rpu) == stamp && FileChecksum.sha256(rpu) == FileChecksum.sha256(reference)
               && commands.values.isEmpty, "Adding RPU preserves the verified Original.bin without tool calls")
    try Data(contentsOf: rpu).write(to: rpu, options: .atomic)
    let replaced = try FileStamp(rpu)
    var rejected = false
    do { _ = try full.task(tools: tools, service: service).run(runner, { _ in }) }
    catch { rejected = true }
    try expect(try !full.reusableOutputs(in: [rpu]).contains(rpu) && rejected && FileStamp(rpu) == replaced,
               "A replacement Original.bin still conflicts in preflight and execution")
}

private func checkExportedRPUForMetadata(_ root: URL, source: URL, asset: MediaAsset, reference: URL, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("exported-rpu-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("exported-rpu")
    options.kinds = [.rpu]
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let commands = Recorder<String>()
    let log = commands.log
    let rpu = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, log)[0]
    let stamp = try FileStamp(rpu)
    let reopened = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    try expect(try reopened.cachedSummary(rpu)?.frames == service.summary(reference, runner: runner).frames
               && commands.values.filter { $0.contains(" info -s ") }.count == 1,
               "The published RPU keeps its validated summary across services without being parsed twice")

    options.kinds = [.cuts, .l5]
    let metadata = try ExportPlan(input: source, asset: asset, options: options)
    commands.removeAll()
    let results = try metadata.task(tools: tools, service: reopened).run(runner, log)
    let cuts = results.first { $0.pathExtension == "txt" }!, l5 = results.first { $0.pathExtension == "json" }!
    try expect(try FileStamp(rpu) == stamp && String(contentsOf: cuts, encoding: .utf8) == service.cuts(reference, runner: runner).txt
               && commands.values.contains { $0.contains(" export -i ") && $0.contains(stamp.path) }
                   && !commands.values.contains { $0.contains(source.path) },
               "Cuts and L5 reuse the verified exported full RPU without searching for sidecars or rereading the movie")

    let expectedL5 = try Data(contentsOf: l5)
    try FileManager.default.removeItem(at: l5)
    try Data(contentsOf: rpu).write(to: rpu, options: .atomic)
    let replaced = try FileStamp(rpu)
    commands.removeAll()
    _ = try metadata.task(tools: tools, service: reopened).run(runner, log)
    try expect(try FileStamp(rpu) == replaced && Data(contentsOf: l5) == expectedL5
               && commands.values.contains { $0.contains("extract-rpu") && $0.contains(source.path) }
                   && !commands.values.contains { $0.contains(stamp.path) },
               "Metadata ignores a replaced, unselected Original.bin and recreates the same L5 from the movie")
}

private func checkCopiedRPUMetadataReuse(_ root: URL, source: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("cached-rpu-metadata-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let original = try service.extract(source, persistIntermediate: false, runner: runner)
    _ = try service.exportMetadata(original, types: [.l5, .cuts], runner: runner)
    let expectedCuts = try service.cuts(original, runner: runner).txt
    let expectedL5 = try service.activeArea(original, runner: runner).data()
    let expectedSummary = try service.summary(original, runner: runner).text

    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("cached-rpu-metadata")
    options.kinds = [.rpu, .cuts, .l5]
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let commands = Recorder<String>()
    let results = try plan.task(tools: tools, service: service).run(runner, commands.log)
    try expect(Set(results) == Set(plan.outputs) && commands.values.isEmpty,
               "Copying ready RPU alongside its cached L5/Cuts runs no tools")
    let copy = plan.items.first { $0.kind == .rpu }!.output
    let cuts = plan.items.first { $0.kind == .cuts }!.output
    let l5 = plan.items.first { $0.kind == .l5 }!.output
    let reopened = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    try expect(try FileChecksum.sha256(copy) == FileChecksum.sha256(original)
               && String(contentsOf: cuts, encoding: .utf8) == expectedCuts && Data(contentsOf: l5) == expectedL5
               && reopened.cachedSummary(copy)?.text == expectedSummary,
               "The copy preserves the original RPU, its summary, and both metadata exports")
}

private func checkExportedHEVCReuse(_ root: URL, source: URL, asset: MediaAsset, donor: URL, tools: Tools) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("hevc-reuse-temp").path
    let temp = URL(fileURLWithPath: config.tempDirectory), service = RPUService(tools: tools, temp: temp, configuration: config), runner = ToolRunner(timeout: 45)
    var export = ExportOptions(configuration: config)
    export.kinds = [.hevc]; export.outputDirectory = root.appendingPathComponent("hevc-export")
    let exported = try ExportPlan(input: source, asset: asset, options: export).task(tools: tools, service: service).run(runner, { _ in })[0]
    let exportedStamp = try FileStamp(exported)
    var options = HybridOptions(input: source, configuration: config)
    options.output = .hevc; options.sync = .manual; options.shift = 0
    options.remux.outputDirectory = root.appendingPathComponent("hybrid-using-export")
    let plan = try HybridPlan(base: source, donor: donor, asset: asset, options: options)
    let output = try plan.outputURL(), events = Recorder<LogEvent>()
    do {
        _ = try plan.task(tools: tools, service: service).run(runner) { event in
            events.append(event)
            if event.stage == "HEVC inject", event.level == .success { runner.cancel() }
        }
        throw DoviRemuxerError("Expected inject cancellation")
    } catch is CancellationError { }
    let retained = try FileStamp(output)
    try expect(!events.values.contains { $0.level == .command && $0.stage == "Base HEVC" } && events.values.contains { $0.level == .command && $0.stage == "HEVC inject" && $0.message.contains(exported.path) },
               "Hybrid inject uses the validated full Export HEVC without extracting or copying it")
    events.removeAll()
    _ = try plan.task(tools: tools, service: service).run(ToolRunner(timeout: 45), events.fullLog)
    try expect(try FileStamp(output) == retained && FileStamp(exported) == exportedStamp && !events.values.contains { $0.level == .command && $0.stage == "HEVC inject" },
               "published HEVC survives cancellation and restart, and Export-owned source is preserved")
    let folder = try TemporaryStorage.operationDirectory(source, kind: "export", root: temp)
    try expect(TaskWorkspace.cachedFiles("Streams", inputs: [source], settings: "full|BL", folder: folder).isEmpty,
               "a combined Export HEVC is never reused as BL-only")
    try FileManager.default.setAttributes([.modificationDate: exportedStamp.modified.addingTimeInterval(2)], ofItemAtPath: exported.path)
    try expect(TaskWorkspace.cachedFiles("Streams", inputs: [source], settings: "full|Full HEVC", folder: folder).isEmpty,
               "a changed exported HEVC is not reused")
    try FileManager.default.removeItem(at: exported)
    try expect(TaskWorkspace.cachedFiles("Streams", inputs: [source], settings: "full|Full HEVC", folder: folder).isEmpty,
               "a missing exported HEVC is not reused")
}
