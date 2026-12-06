import Foundation
import Synchronization
import DoviRemuxerCore

func checkKnownP7LayeredSamples(_ root: URL, full: URL, tools: Tools, runner: ToolRunner) throws {
    for name in ["streaming", "joint", "cached-rpu", "completed-full"] {
        // Distinct source paths keep each first pass independent of earlier layer decisions.
        let source = root.appendingPathComponent("P7-\(name).hevc")
        try FileManager.default.linkItem(at: full, to: source)
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent("P7-\(name)-temp").path
        config.findRPUAtSource = false; config.findRPUInOutput = false
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        var asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
        let video = asset.tracks.firstIndex { $0.kind == .video }!
        asset.tracks[video].dvProfile = 7; asset.tracks[video].dvUncertain = false
        var options = ExportOptions(configuration: config)
        options.kinds = name == "streaming" ? [.hevc] : [.hevc, .rpu]
        options.layers = Set(HEVCLayer.allCases); options.sampleSeconds = 0.25
        options.outputDirectory = root.appendingPathComponent("P7-\(name)-outputs")
        let reference = root.appendingPathComponent("P7-\(name)-reference.hevc")
        let bl = reference.appendingPathExtension("BL"), el = reference.appendingPathExtension("EL"), rpu = reference.appendingPathExtension("bin")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", "0.25", "-c:v", "copy", "-f", "hevc", reference.path]), job: "HEVC reference", stage: "Sample")
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["demux", "-b", bl.path, "-e", el.path, reference.path]), job: "HEVC reference", stage: "Demux")
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", rpu.path, reference.path]), job: "HEVC reference", stage: "RPU")
        let references: [HEVCLayer: URL] = [.combined: reference, .base: bl, .enhancement: el]
        if name == "cached-rpu" { _ = try service.extract(source, sampleSeconds: 0.25, runner: runner) }
        var retained: FileStamp?
        if name == "completed-full" {
            var single = options; single.kinds = [.hevc]; single.layers = [.combined]
            let output = try ExportPlan(input: source, asset: asset, options: single).task(tools: tools, service: service).run(runner, { _ in })[0]
            retained = try FileStamp(output)
        }
        let plan = try ExportPlan(input: source, asset: asset, options: options), events = Mutex<[LogEvent]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        try expect(files.count == plan.items.count, "known-P7 layered samples retain all selected outputs: \(name)")
        for item in plan.items {
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(item.kind == .rpu ? rpu : references[item.layer!]!), "first-pass P7 classification preserves exact output bytes: \(name)")
        }
        let reads = events.withLock { $0.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(source.path) } }
        try expect(reads.count == (retained == nil ? 1 : 0), "positive P7 classification adds no source read: \(name)")
        if let retained { try expect(try FileStamp(URL(fileURLWithPath: retained.path)) == retained, "classified Full reuse preserves the completed file") }
    }
}

func checkKnownP7LayerFreeSamples(_ root: URL, input: URL, config: Configuration, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default, source = root.appendingPathComponent("Known P7 sample.hevc")
    try manager.moveItem(at: input, to: source)
    defer { try? manager.moveItem(at: source, to: input) }
    let original = source.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(source))
    try manager.copyItem(at: referenceRPU, to: original)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    let video = asset.tracks.firstIndex { $0.kind == .video }!
    asset.tracks[video].dvProfile = 7; asset.tracks[video].dvUncertain = false
    let all = Set(HEVCLayer.allCases)
    let cases: [(String, Set<HEVCLayer>, Set<ExportKind>, Double, Bool)] = [
        ("joint", all, [.hevc, .rpu], 0.5, false),
        ("streaming", all, [.hevc], 0.45, false),
        ("layers", [.base, .enhancement], [.hevc], 0.4, false),
        ("el-only", [.enhancement], [.hevc], 0.3, false),
        ("completed-full", all, [.hevc, .rpu], 0.2, true)
    ]
    for (name, layers, kinds, seconds, completedFull) in cases {
        var options = ExportOptions(configuration: config)
        options.kinds = kinds; options.layers = layers; options.sampleSeconds = seconds
        options.outputDirectory = root.appendingPathComponent("known-p7-" + name)
        let retained: FileStamp?
        if completedFull {
            var full = options; full.kinds = [.hevc]; full.layers = [.combined]
            let output = try ExportPlan(input: source, asset: asset, options: full).task(tools: tools, service: service).run(runner, { _ in })[0]
            retained = try FileStamp(output)
        } else { retained = nil }
        let plan = try ExportPlan(input: source, asset: asset, options: options)
        let events = Mutex<[LogEvent]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        let expectedLayers = layers.contains(.combined) ? Set([HEVCLayer.combined]) : layers.subtracting([.enhancement])
        let expected = plan.items.filter { $0.layer.map(expectedLayers.contains) == true }.map(\.output)
        try expect(files == expected && plan.outputs.filter { !expected.contains($0) }.allSatisfy { !manager.fileExists(atPath: $0.path) },
                   "known-P7 samples without EL publish one HEVC and skip absent RPU: \(name)")
        if layers.contains(.base) {
            let reference = root.appendingPathComponent("known-p7-\(name)-reference.hevc")
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", String(seconds), "-c:v", "copy", "-f", "hevc", reference.path]), job: "HEVC reference", stage: "Sample")
            for file in files { try expect(try FileChecksum.sha256(file) == FileChecksum.sha256(reference), "known-P7 Full/BL keeps exact sample bytes: \(name)") }
        }
        let reads = events.withLock { $0.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(source.path) } }
        try expect(reads.allSatisfy { $0.message.contains("-t ") }, "known-P7 source reads are sample bounded")
        try expect(reads.count == (completedFull ? 0 : name == "layers" ? 2 : 1),
                   "known-P7 export shares its producing pass; only BL without Full may need a negative-only reread: \(name)")
        if let retained { try expect(try FileStamp(URL(fileURLWithPath: retained.path)) == retained, "completed Full remains unchanged") }
        let stamps = try files.map(FileStamp.init)
        _ = try AppDataStorage.clean(includeRecovery: false)
        options.kinds = [.hevc]
        events.withLock { $0.removeAll() }
        let resumed = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        try expect(try resumed.map(FileStamp.init) == stamps && events.withLock { !$0.contains { $0.level == .command } },
                   "known-P7 absence and completed HEVC survive metadata cleanup without media reads: \(name)")
    }
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc]; options.layers = all; options.sampleSeconds = 0.15
    options.outputDirectory = root.appendingPathComponent("known-p7-cancelled")
    let plan = try ExportPlan(input: source, asset: asset, options: options), cancelled = ToolRunner()
    do {
        _ = try plan.task(tools: tools, service: service).run(cancelled) { event in
            if event.level == .command && event.stage == "Stream export" { cancelled.cancel() }
        }
        throw DoviRemuxerError("Known-P7 classification cancellation must propagate")
    } catch is CancellationError { }
    try expect(plan.outputs.allSatisfy { !manager.fileExists(atPath: $0.path) }, "cancelled known-P7 classification publishes no partial HEVC")
}

func checkP7LayerFreeHybrid(_ root: URL, bl: URL, full: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("hybrid-layer-free-temp").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let source = root.appendingPathComponent("P7 with late EL.hevc"), layerFree = root.appendingPathComponent("P7 without EL.hevc")
    try service.inject(rpu, into: bl, output: layerFree, source: bl, runner: runner)
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", layerFree.path, "-map", "0:v:0", "-frames:v", "3", "-c:v", "copy", "-f", "hevc", source.path]), job: "Hybrid reference", stage: "Sample")
    var mixed = try Data(contentsOf: source); mixed.append(try Data(contentsOf: full)); try mixed.write(to: source)
    let container = root.appendingPathComponent("P7 with late EL.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", container.path, "--default-duration", "0:24fps", source.path]), job: "Hybrid reference", stage: "Container")
    let p8 = try service.edit(rpu, json: Data(#"{"mode":2}"#.utf8), runner: runner)
    for input in [source, container] {
        let label = input.pathExtension
        var options = HybridOptions(input: input, configuration: config)
        options.output = .hevc; options.wholeRPU = true; options.sync = .manual; options.fps = "24"
        options.fix.l5Mode = .keep; options.fix.fixL6 = false
        options.remux.sampleSeconds = 0.125; options.remux.outputDirectory = root.appendingPathComponent("hybrid-layer-free-" + label)
        let plan = try HybridPlan(base: input, donor: p8, options: options)
        let prepared = try plan.prepare(service: service, runner: runner)
        try expect(prepared.baseProfile == 7 && prepared.summary.profile == 8 && prepared.summary.frames == 3,
                   "An RPU-bearing P7 prefix can require P8 output without containing EL")
        var failing = config; failing.tools["ffmpeg"] = "/usr/bin/false"
        do {
            _ = try plan.task(tools: Tools(configuration: failing), service: service).run(runner, { _ in })
            throw DoviRemuxerError("Hybrid producer failure must propagate")
        } catch let failure as ToolFailure { try expect(failure.command.executable.path == "/usr/bin/false", "Failed producer is not treated as absent EL") }
        let cancelled = ToolRunner()
        do {
            _ = try plan.task(tools: tools, service: service).run(cancelled) { event in
                if event.level == .command && event.stage == "HEVC BL" { cancelled.cancel() }
            }
            throw DoviRemuxerError("Hybrid BL extraction cancellation must propagate")
        } catch is CancellationError { }
        try expect(try !FileManager.default.fileExists(atPath: plan.outputURL().path), "Failed or cancelled sample publishes no output")
        let events = Mutex<[LogEvent]>([])
        let output = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }[0]
        let raw = root.appendingPathComponent("hybrid-layer-free-reference-" + label + ".hevc"), expected = root.appendingPathComponent("hybrid-layer-free-expected-" + label + ".hevc")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-frames:v", "3", "-c:v", "copy", "-f", "hevc", raw.path]), job: "Hybrid reference", stage: "Sample")
        let metadata = try service.sync(p8, baseFrames: 3, shift: 0, runner: runner)
        try service.inject(metadata, into: raw, output: expected, source: input, runner: runner)
        try expect(try FileChecksum.sha256(output) == FileChecksum.sha256(expected), "Layer-free Hybrid sample preserves exact stream-copy and RPU bytes: \(label)")
        let reads = events.withLock { $0.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(input.path) } }
        try expect(reads.count == 1 && reads.allSatisfy { $0.message.contains("-frames:v 3") }, "Hybrid BL extraction reads only the requested sample once, excluding late EL")
        options.remux.sampleSeconds = 0.25
        options.remux.outputDirectory = root.appendingPathComponent("hybrid-mixed-" + label)
        let mixedPlan = try HybridPlan(base: input, donor: p8, options: options)
        let mixedOutput = try mixedPlan.task(tools: tools, service: service).run(runner, { _ in })[0]
        // The GOP can shorten the requested six pictures. This check compares the
        // BL/RPU bytes for the resulting range and requires it to contain late EL.
        let outputRPU = try service.extract(mixedOutput, runner: runner)
        let frames = try service.summary(outputRPU, runner: runner).frames
        try expect((4...6).contains(frames), "Hybrid sample includes pictures from the second segment: \(label)")
        let mixedRaw = root.appendingPathComponent("hybrid-mixed-reference-" + label + ".hevc")
        let mixedBL = mixedRaw.appendingPathExtension("BL"), mixedEL = mixedRaw.appendingPathExtension("EL")
        let mixedExpected = mixedRaw.appendingPathExtension("expected")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-frames:v", String(frames), "-c:v", "copy", "-f", "hevc", mixedRaw.path]), job: "Hybrid reference", stage: "Sample")
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["demux", "-i", mixedRaw.path, "-b", mixedBL.path, "-e", mixedEL.path]), job: "Hybrid reference", stage: "Demux")
        try expect(try FileStamp(mixedEL).size > 0, "The independently demuxed prefix contains EL: \(label)")
        let mixedMetadata = try service.sync(p8, baseFrames: frames, shift: 0, runner: runner)
        try service.inject(mixedMetadata, into: mixedBL, output: mixedExpected, source: input, runner: runner)
        try expect(try FileChecksum.sha256(mixedOutput) == FileChecksum.sha256(mixedExpected), "Hybrid removes late EL and preserves exact independent demux/inject bytes: \(label)")
    }
}
