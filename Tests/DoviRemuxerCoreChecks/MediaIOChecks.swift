import Foundation
import Synchronization
import DoviRemuxerCore

func checkDelegatedCheckpoint(_ root: URL) throws {
    let input = root.appendingPathComponent("delegated-input.txt"), output = root.appendingPathComponent("delegated-output.txt")
    try Data("complete child".utf8).write(to: input)
    var writes = 0
    func run(_ runner: ToolRunner, interrupt: Bool) throws {
        let parent = try TaskWorkspace(input: input, kind: "parent", root: root, runner: runner, log: { _ in })
        try parent.delegatedStage("result", inputs: [input], outputs: [output]) { files in
            let child = try TaskWorkspace(input: input, kind: "child", root: root, runner: runner, log: { _ in })
            let published = try child.stage("copy", inputs: [input], outputs: files) { staging in
                writes += 1; try FileManager.default.copyItem(at: input, to: staging[0])
            }
            if interrupt { runner.cancel(); throw CancellationError() }
            return published
        }
    }
    do { try run(ToolRunner(), interrupt: true); throw DoviRemuxerError("Expected cancellation") }
    catch is CancellationError { }
    let retained = try FileStamp(output)
    try run(ToolRunner(), interrupt: false)
    try expect(writes == 1 && (try FileStamp(output)) == retained, "parent cancellation retains and recovers the completed child without a new copy")
    try FileManager.default.removeItem(at: output)
    do { try run(ToolRunner(), interrupt: true); throw DoviRemuxerError("Expected cancellation") }
    catch is CancellationError { }
    try run(ToolRunner(), interrupt: false)
    try expect(writes == 2 && FileManager.default.fileExists(atPath: output.path), "repeating a job after its output was deleted can be interrupted and resumed too")
    try Data("user changed this".utf8).write(to: output)
    do { try run(ToolRunner(), interrupt: false); throw DoviRemuxerError("Changed delegated output accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("changed"), "delegated checkpoints protect a changed final output") }
    let foreign = root.appendingPathComponent("delegated-foreign.txt")
    try Data("existing".utf8).write(to: foreign)
    let parent = try TaskWorkspace(input: input, kind: "foreign-parent", root: root, runner: ToolRunner(), log: { _ in })
    do {
        try parent.delegatedStage("result", inputs: [input], outputs: [foreign]) { _ in throw DoviRemuxerError("Unexpected work") }
        throw DoviRemuxerError("Foreign file accepted")
    } catch let error as DoviRemuxerError { try expect(error.message.contains("would overwrite"), "a fresh delegated job rejects an existing output before work") }
    try checkDelegatedCleanup(root, input: input)
    try checkPendingFinalRetention(root, input: input)
    try checkDelegatedPublication(root, input: input)
    print("✓ Delegated child publication, cancellation recovery and existing-output protection passed.")
}

private func checkPendingFinalRetention(_ root: URL, input: URL) throws {
    let output = root.appendingPathComponent("interrupted-final.hevc")
    do {
        let workspace = try TaskWorkspace(input: input, kind: "pending-final", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.delegatedStage("final", inputs: [input], outputs: [output]) { files in
            try workspace.stage("child", inputs: [input], outputs: files) { try Data("completed HEVC".utf8).write(to: $0[0]) }
            throw CancellationError()
        }
    } catch is CancellationError { }
    let stamp = try FileStamp(output)
    let resumed = try TaskWorkspace(input: input, kind: "pending-final", root: root, runner: ToolRunner(), log: { _ in })
    try expect(!resumed.owns(output), "A completed child remains retained after parent publication is interrupted")
    do {
        try resumed.removeTemporary(output)
        throw DoviRemuxerError("Deleted a pending final result")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("Refusing to delete"), "Cleanup refuses the pending final result")
    }
    try expect(try FileStamp(output) == stamp, "Interrupted publication does not turn a final HEVC into a disposable file")
}

private func checkDelegatedCleanup(_ root: URL, input: URL) throws {
    let output = root.appendingPathComponent("cleanup-output.txt"), saved = root.appendingPathComponent("cleanup-preserved-link.txt")
    var intermediate: URL!, unrelated: URL!
    do {
        let workspace = try TaskWorkspace(input: input, kind: "cleanup", root: root, runner: ToolRunner(), log: { _ in })
        intermediate = workspace.folder.appendingPathComponent("video.hevc"); unrelated = workspace.folder.appendingPathComponent("another-job.hevc")
        try workspace.stage("intermediate", inputs: [input], outputs: [intermediate]) { try Data("intermediate".utf8).write(to: $0[0]) }
        try Data("unrelated".utf8).write(to: unrelated)
        try FileManager.default.linkItem(at: intermediate, to: saved)
        try workspace.delegatedStage("result", inputs: [input], outputs: [output], removing: { [intermediate] }) { files in
            try FileManager.default.copyItem(at: input, to: files[0])
            return try files.map(FileStamp.init)
        }
        try expect(!FileManager.default.fileExists(atPath: intermediate.path) && FileManager.default.fileExists(atPath: unrelated.path),
                   "only this completed parent's temporary input is removed")
    }
    let stamp = try FileStamp(output)
    // Restore the same inode to reproduce interruption after publication but before cleanup.
    try FileManager.default.linkItem(at: saved, to: intermediate)
    do {
        let workspace = try TaskWorkspace(input: input, kind: "cleanup", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.delegatedStage("result", inputs: [input], outputs: [output]) { _ in throw DoviRemuxerError("Unexpected repeat") }
        try expect(try FileStamp(output) == stamp && !FileManager.default.fileExists(atPath: intermediate.path),
                   "a fresh workspace repeats interrupted cleanup without rebuilding the completed result")
        try FileManager.default.linkItem(at: saved, to: intermediate)
        try Data("user replacement".utf8).write(to: intermediate)
        try workspace.delegatedStage("result", inputs: [input], outputs: [output]) { _ in throw DoviRemuxerError("Unexpected repeat") }
        try expect(FileManager.default.fileExists(atPath: intermediate.path), "cleanup never deletes an intermediate changed since publication")
    }
}

func checkGenerateCancellation(_ root: URL, source: URL, tools: Tools) throws {
    let input = root.appendingPathComponent("cancelled-source.hevc")
    try FileManager.default.copyItem(at: source, to: input)
    var config = Configuration(); config.tempDirectory = root.path
    var options = GenerateOptions(input: input, configuration: config)
    options.encoder = .software; options.remux.workingFiles.prores.location = .output
    options.mastering = .p3_1000; options.fix.l5Mode = .manual
    let cuts = root.appendingPathComponent("cancelled-prores-cuts.txt")
    try "0\n".write(to: cuts, atomically: true, encoding: .utf8)
    options.cuts = .file(cuts)
    options.remux.outputDirectory = root.appendingPathComponent("cancelled-prores")
    let plan = try GeneratePlan(source: input, options: options)
    let service = RPUService(tools: tools, temp: root), runner = ToolRunner(timeout: 45)
    do {
        _ = try plan.task(tools: tools, service: service, configuration: config).run(runner) { event in
            if event.stage == "ProRes", event.level == .success { runner.cancel() }
        }
        throw DoviRemuxerError("Expected ProRes cancellation")
    } catch is CancellationError { }
    guard let movie = try plan.availableProRes(service: service, runner: ToolRunner()).first else {
        throw DoviRemuxerError("Cancellation discarded the completed ProRes checkpoint")
    }
    let stamp = movie.stamp, commands = Mutex<[LogEvent]>([])
    _ = try plan.task(tools: tools, service: RPUService(tools: tools, temp: root), configuration: config).run(ToolRunner()) { event in
        if event.level == .command { commands.withLock { $0.append(event) } }
    }
    try expect(try FileStamp(movie.url) == stamp && !commands.withLock { $0.contains { $0.stage == "ProRes" && $0.tool == "ffmpeg" } },
               "Generate cancellation after publication preserves MOV and resumes without another render")
    print("✓ Completed ProRes survives parent cancellation and restart without re-encoding.")
}

func checkFrameCountReuse(_ root: URL, source: URL, donor: URL, tools: Tools) throws {
    let base = root.appendingPathComponent("HDR10 without RPU.mkv"), runner = ToolRunner(timeout: 45)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "=" + source.path]), job: "frame count fixture", stage: "fixture")
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("frame-count-cache").path
    let temp = URL(fileURLWithPath: config.tempDirectory), service = RPUService(tools: tools, temp: temp, configuration: config)
    let asset = try Inspector(tools: tools, temp: temp).inspect(base, runner: runner)
    var options = HybridOptions(input: base, configuration: config)
    options.output = .rpu; options.wholeRPU = true; options.sync = .manual; options.shift = 0
    options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("frame-count-results")
    let commands = Mutex<[LogEvent]>([])
    let capture: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let output = try plan.task(tools: tools, service: service).run(runner, capture)[0]
    try expect(try service.summary(output, runner: runner).frames == 12, "HDR10 Hybrid receives the exact frame count from its no-RPU extraction pass")
    try expect(commands.withLock { $0.filter { $0.stage == LogStage.rpuExtraction && $0.message.contains("ffmpeg") }.count == 1 },
               "HDR10 Hybrid counts frames in its only extraction pass")
    commands.withLock { $0.removeAll() }
    let fresh = RPUService(tools: tools, temp: temp, configuration: config)
    try expect(try fresh.videoFrameCount(base, runner: runner, log: capture) == 12 && commands.withLock { $0.isEmpty },
               "negative RPU extraction persists its video frame count across service recreation")
    options.remux.sampleSeconds = 0.125
    let sample = try HybridPlan(base: base, donor: donor, asset: asset, options: options).task(tools: tools, service: fresh).run(runner, capture)[0]
    try expect(try fresh.summary(sample, runner: runner).frames == 3 && !commands.withLock { $0.contains { $0.message.contains("ffmpeg") } },
               "a short Hybrid sample reuses the known full frame count without rereading the film")
    var shortConfig = config; shortConfig.tempDirectory = root.appendingPathComponent("sample-count-only").path
    let short = RPUService(tools: tools, temp: URL(fileURLWithPath: shortConfig.tempDirectory), configuration: shortConfig)
    do { _ = try short.extract(base, sampleSeconds: 0.125, fps: 24, runner: runner); throw DoviRemuxerError("Unexpected RPU") }
    catch is NoRPUMetadata { }
    commands.withLock { $0.removeAll() }
    // Stream copy can include B-frame reorder packets past the requested timestamp.
    let boundedCount = try short.videoFrameCount(base, sampleSeconds: 0.125, fps: 24, runner: runner, log: capture)
    try expect((3..<12).contains(boundedCount) && commands.withLock { $0.isEmpty },
               "a sample-only negative extraction records only the bounded sample count")
    let invalidDonor = root.appendingPathComponent("unreadable-donor.bin")
    try Data("not RPU".utf8).write(to: invalidDonor)
    options.sync = .auto; options.remux.sampleSeconds = nil
    do {
        _ = try HybridPlan(base: base, donor: invalidDonor, asset: asset, options: options).prepare(service: fresh, runner: runner, log: capture)
        throw DoviRemuxerError("Auto sync without base RPU accepted")
    } catch let error as DoviRemuxerError { try expect(error.message.contains("Auto sync requires base cuts"), "Auto sync fails before inspecting a donor when the base has no RPU") }
    print("✓ Frame counts from existing full/sample passes, persistent no-RPU cache and early Auto-sync rejection passed.")
}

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
        let plan = try ExportPlan(input: source, asset: asset, options: options), commands = Mutex<[LogEvent]>([])
        let outputs = try plan.task(tools: tools, service: service).run(runner) { event in
            if event.level == .command { commands.withLock { $0.append(event) } }
        }
        try expect(commands.withLock { $0.filter { $0.stage == "Stream export" }.count == 1 }, "implicit full RPU and selected tracks share one source pass, including beside sampled HEVC")
        try expect(commands.withLock { $0.filter { $0.stage == LogStage.metadata && $0.message.contains(" export -i ") }.count == 1 }, "Cuts and L5 share one RPU metadata export")
        guard let original = try service.existingOriginal(source, outputDirectory: options.outputDirectory, runner: runner) else {
            throw DoviRemuxerError("Export case \(name) did not retain a reusable original RPU")
        }
        try expect(try FileChecksum.sha256(original) == FileChecksum.sha256(reference), "shared implicit extraction preserves the complete original RPU bytes")
        try expect(try service.videoFrameCount(source, runner: runner) == service.summary(reference, runner: runner).frames, "the shared pass counts full video, not its first short HEVC sample")
        if layer == .base {
            let reads = commands.withLock { $0.filter { $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(source.path) } }
            try expect(reads.count == 1 && reads[0].message.contains("dovi_split=mode=bl") && reads[0].message.contains("dovi_split=mode=el_rpu"),
                       "Sampled BL and full DV7 metadata share one source read with a filtered RPU pipe")
        }
        if sampledVideo && cacheFullRPU {
            let cuts = plan.items.first { $0.kind == .cuts }!.output
            let sampleExtraction = commands.withLock { $0.filter { $0.message.contains("extract-rpu") } }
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
        commands.withLock { $0.removeAll() }
        _ = try plan.task(tools: tools, service: service).run(runner) { event in if event.level == .command { commands.withLock { $0.append(event) } } }
        try expect(try outputs.map(FileStamp.init) == stamps && !commands.withLock { $0.contains { $0.message.contains("ffmpeg") } }, "completed metadata/track exports do not reread or rewrite the film")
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
    let commands = Mutex<[String]>([])
    let files = try sample.task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }
    let sourcePasses = commands.withLock { $0.filter { $0.contains(tools["ffmpeg"].path) && $0.contains(source.path) } }
    try expect(sourcePasses.count == 1 && sourcePasses[0].components(separatedBy: "-t 0.5").count == 3
               && commands.withLock { $0.contains { $0.contains("extract-rpu") && $0.contains(el.path) } },
               "Saved full EL supplies full RPU while both sample outputs share one bounded source pass")
    let cuts = files.first { $0.pathExtension == "txt" }!
    try expect(try String(contentsOf: cuts, encoding: .utf8) == service.cuts(reference, runner: runner).txt,
               "Full Cuts from the saved EL preserve the original frame numbers")

    options.kinds = [.rpu, .cuts]; options.sampleSeconds = nil
    let full = try ExportPlan(input: source, asset: asset, options: options)
    let rpu = full.items.first { $0.kind == .rpu }!.output, stamp = try FileStamp(rpu)
    try expect(full.reusableOutputs(in: Set(full.outputs)).contains(rpu),
               "Preflight accepts the verified full RPU previously published for Cuts")
    commands.withLock { $0.removeAll() }
    let reused = try full.task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }
    try expect(try reused.contains(rpu) && FileStamp(rpu) == stamp && FileChecksum.sha256(rpu) == FileChecksum.sha256(reference)
               && commands.withLock { $0.isEmpty }, "Adding RPU preserves the verified Original.bin without tool calls")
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
    let commands = Mutex<[String]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event.message) } } }
    let rpu = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, log)[0]
    let stamp = try FileStamp(rpu)
    let reopened = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    try expect(try reopened.cachedSummary(rpu)?.frames == service.summary(reference, runner: runner).frames
               && commands.withLock { $0.filter { $0.contains(" info -s ") }.count } == 1,
               "The published RPU keeps its validated summary across services without being parsed twice")

    options.kinds = [.cuts, .l5]
    let metadata = try ExportPlan(input: source, asset: asset, options: options)
    commands.withLock { $0.removeAll() }
    let results = try metadata.task(tools: tools, service: reopened).run(runner, log)
    let cuts = results.first { $0.pathExtension == "txt" }!, l5 = results.first { $0.pathExtension == "json" }!
    try expect(try FileStamp(rpu) == stamp && String(contentsOf: cuts, encoding: .utf8) == service.cuts(reference, runner: runner).txt
               && commands.withLock { $0.contains { $0.contains(" export -i ") && $0.contains(stamp.path) }
                   && !$0.contains { $0.contains(source.path) } },
               "Cuts and L5 reuse the verified exported full RPU without searching for sidecars or rereading the movie")

    let expectedL5 = try Data(contentsOf: l5)
    try FileManager.default.removeItem(at: l5)
    try Data(contentsOf: rpu).write(to: rpu, options: .atomic)
    let replaced = try FileStamp(rpu)
    commands.withLock { $0.removeAll() }
    _ = try metadata.task(tools: tools, service: reopened).run(runner, log)
    try expect(try FileStamp(rpu) == replaced && Data(contentsOf: l5) == expectedL5
               && commands.withLock { $0.contains { $0.contains("extract-rpu") && $0.contains(source.path) }
                   && !$0.contains { $0.contains(stamp.path) } },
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
    let commands = Mutex<[String]>([])
    let results = try plan.task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }
    try expect(Set(results) == Set(plan.outputs) && commands.withLock { $0.isEmpty },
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
    let output = try plan.outputURL(), events = Mutex<[LogEvent]>([])
    do {
        _ = try plan.task(tools: tools, service: service).run(runner) { event in
            events.withLock { $0.append(event) }
            if event.stage == "HEVC inject", event.level == .success { runner.cancel() }
        }
        throw DoviRemuxerError("Expected inject cancellation")
    } catch is CancellationError { }
    let retained = try FileStamp(output)
    try expect(events.withLock { !$0.contains { $0.level == .command && $0.stage == "Base HEVC" } && $0.contains { $0.level == .command && $0.stage == "HEVC inject" && $0.message.contains(exported.path) } },
               "Hybrid inject uses the validated full Export HEVC without extracting or copying it")
    events.withLock { $0.removeAll() }
    _ = try plan.task(tools: tools, service: service).run(ToolRunner(timeout: 45)) { event in events.withLock { $0.append(event) } }
    try expect(try FileStamp(output) == retained && FileStamp(exported) == exportedStamp && !events.withLock { $0.contains { $0.level == .command && $0.stage == "HEVC inject" } },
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

/// BL without EL is a plain copy of the exported full HEVC. The volume has room for only one of them.
func checkCopyToFullVolume(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let source = root.appendingPathComponent("Noise.mkv"), image = root.appendingPathComponent("small.dmg"), volume = root.appendingPathComponent("small-volume")
    func run(_ tool: URL, _ args: [String]) throws { _ = try runner.run(ToolCommand(tool, args), job: "Full volume", stage: "Fixture") }
    try run(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=gray:size=640x360:rate=24,noise=alls=100:allf=t", "-frames:v", "24", "-c:v", "libx265",
                              "-preset", "ultrafast", "-x265-params", "log-level=error:qp=1", source.path])
    let size = try FileStamp(source).size
    let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
    try run(hdiutil, ["create", "-quiet", "-size", "\(size * 3 / 2 / 1_048_576 + 2)m", "-fs", "ExFAT", "-volname", "CoreCheck", image.path])
    try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    try run(hdiutil, ["attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path])
    // The shared runner may have timed out.
    defer { _ = try? ToolRunner(timeout: 30).run(ToolCommand(hdiutil, ["detach", "-quiet", "-force", volume.path]), job: "Full volume", stage: "Cleanup") }
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("full-volume-temp").path; config.createSubfolder = false
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    func export(_ layer: HEVCLayer) throws -> [URL] {
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = [layer]; options.outputDirectory = volume
        return try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner) { _ in }
    }
    let full = try export(.combined)
    do { _ = try export(.base); throw DoviRemuxerError("BL fitted on a full volume") }
    catch let error as NSError where error.domain == NSPOSIXErrorDomain {
        try expect(error.code == Int(ENOSPC), "Copying to a full volume reports the missing space: \(error)")
    }
    try expect(FileManager.default.contentsOfDirectory(atPath: volume.path).filter { $0.hasSuffix(".hevc") } == [full[0].lastPathComponent],
               "A failed copy leaves no partial file on the full volume")
    print("✓ Copying to a full volume fails with an error instead of repeating the write.")
}
