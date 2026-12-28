import Foundation
import Synchronization
import DoviRemuxerCore

func checkHybridProfile7Copy(_ root: URL, base: URL, donor: URL, tools: Tools, encoder: ProResEncoder = .software) throws {
    let runner = ToolRunner(timeout: 30)
    var config = Configuration()
    config.tempDirectory = root.appendingPathComponent("DV7 transfer work").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(base, runner: runner)
    let commands = Recorder<String>()
    let record: LogSink = { event in
        if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == base,
           event.message.contains("-map 0:V:0"), !event.message.contains("-frames:v 1") {
            commands.append(event.message)
        }
    }
    let originalPTS = try presentationTimes(base, tools, runner)

    var options = HybridOptions(input: base, configuration: config)
    options.output = .mkv; options.sync = .manual; options.useDonorRPU = true
    options.wholeRPU = false; options.levels = [5]
    options.fix.l5Mode = .keep; options.fix.fixL6 = false
    options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
    options.remux.outputDirectory = root.appendingPathComponent("DV7 transfer")
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let transferred = try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: record).run()[0]
    let passes = commands.values
    try expect(passes.count == 1 && passes[0].contains("-f framecrc") && passes[0].contains("dovi_split=mode=el_rpu")
               && passes[0].contains("dovi_tool extract-rpu"), "DV7 Transfer captures the full HEVC, timestamps and Original RPU in one Base read")
    let transferRPU = try service.extract(transferred, runner: runner)
    let transferredSummary = try service.summary(transferRPU, runner: runner)
    try expect(try transferredSummary.profileName == "DV 7 FEL" && transferredSummary.frames == originalPTS.count && presentationTimes(transferred, tools, runner) == originalPTS,
               "The shared DV7 transfer retains every FEL frame and original presentation timestamp")

    commands.removeAll()
    config.tempDirectory = root.appendingPathComponent("DV7 replacement work").path
    let replacementService = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    options.wholeRPU = true
    options.remux.tempDirectory = config.tempURL
    options.remux.outputDirectory = root.appendingPathComponent("DV7 replacement")
    let replacement = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let replaced = try HybridJob(plan: replacement, tools: tools, service: replacementService, runner: runner, log: record).run()[0]
    let replacementPasses = commands.values
    try expect(replacementPasses.count == 1 && replacementPasses[0].contains("filter_units=remove_types=62|63")
               && replacementPasses[0].contains("dovi_split=mode=el_rpu") && replacementPasses[0].contains("-f framecrc")
               && replacementPasses[0].contains("dovi_tool extract-rpu"), "DV7 replacement copies BL and extracts the Original RPU and PTS in one read")
    let replacedRPU = try replacementService.extract(replaced, runner: runner)
    try expect(try replacementService.summary(replacedRPU, runner: runner).profile == 8
               && Data(contentsOf: replacedRPU) == Data(contentsOf: donor) && presentationTimes(replaced, tools, runner) == originalPTS,
               "Replacing FEL with DV8 keeps Base timing and injects the exact Donor RPU")

    let audio = root.appendingPathComponent("DV7 audio.mkv")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-f", "lavfi", "-i", "sine=sample_rate=48000", "-map", "0:V:0", "-map", "1:a",
        "-c:v", "copy", "-c:a", "ac3", "-shortest", audio.path])
    var audioTracks = try Inspector(tools: tools, temp: config.tempURL).inspect(audio, runner: runner).tracks.filter { $0.kind == .audio }
    for i in audioTracks.indices { audioTracks[i].selected = true }
    for (name, output, donor) in [("MKV", HybridOutput.mkv, nil), ("HEVC", .hevc, nil), ("Donor audio", .mkv, Optional(audio))] {
        commands.removeAll()
        config.tempDirectory = root.appendingPathComponent("DV7 conversion work " + name).path
        let converter = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        var conversion = options
        conversion.output = output; conversion.useDonorRPU = false; conversion.wholeRPU = false; conversion.fix.convertP7 = .all
        conversion.donorSources = [donor].compactMap { $0 }
        conversion.remux.tempDirectory = config.tempURL
        conversion.remux.outputDirectory = root.appendingPathComponent("DV7 conversion " + name)
        let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: donor == nil ? [] : audioTracks, options: conversion)
        let converted = try HybridJob(plan: plan, tools: tools, service: converter, runner: runner, log: record).run()[0]
        let reads = commands.values
        try expect(reads.count == 1 && reads[0].contains("dovi_tool extract-rpu"), "Converting DV7 without Donor RPU (\(name)) reads the Base once: \(reads)")
        let summary = try converter.summary(converter.extract(converted, runner: runner), runner: runner)
        try expect(try summary.profile == 8 && summary.frames == originalPTS.count
                   && (output == .hevc || presentationTimes(converted, tools, runner) == originalPTS),
                   "DV7 conversion (\(name)) keeps every frame and timestamp")
        if donor != nil {
            try expect(try Inspector(tools: tools, temp: config.tempURL).inspect(converted, runner: runner).tracks.contains { $0.kind == .audio },
                       "DV7 conversion keeps the selected Donor audio")
        }
        // The next case must not reuse this RPU.
        try FileManager.default.removeItem(at: conversion.remux.outputDirectory)
    }

    for convertP7 in [false, true] {
        var results: [(video: Data, rpu: Data, times: [Double])] = []
        // Raw HEVC output still injects the RPU, so it is the reference for the direct route.
        for output in [HybridOutput.mkv, .hevc] {
            commands.removeAll()
            let name = "DV7 rules \(convertP7) \(output.rawValue)"
            config.tempDirectory = root.appendingPathComponent(name + " work").path
            let editor = RPUService(tools: tools, temp: config.tempURL, configuration: config)
            _ = try editor.extract(base, runner: runner)
            var rules = options
            rules.output = output; rules.useDonorRPU = false; rules.wholeRPU = false
            rules.fix.convertP7 = convertP7 ? .all : .off
            rules.fix.l5Mode = .manual; rules.fix.area = ActiveArea(top: 20, bottom: 20)
            rules.remux.tempDirectory = config.tempURL
            rules.remux.outputDirectory = root.appendingPathComponent(name)
            let plan = try HybridPlan(base: base, asset: asset, options: rules)
            var result = try HybridJob(plan: plan, tools: tools, service: editor, runner: runner, log: record).run()[0]
            if output == .mkv {
                try expect(commands.values.count == 1 && commands.values[0].contains(" convert "),
                           "Base RPU rules are applied while the video is copied: \(commands.values)")
                try expect(try !FileManager.default.subpathsOfDirectory(atPath: config.tempURL.path).contains { $0.hasSuffix(".hevc") },
                           "The direct route leaves no raw video behind")
            } else {
                let muxed = result.deletingPathExtension().appendingPathExtension("mkv")
                try runner.media(tools["mkvmerge"], ["-o", muxed.path, "--default-duration", "0:24000/1001fps", "=" + result.path])
                result = muxed
            }
            results.append((try runner.media(tools["ffmpeg"], ["-v", "error", "-i", result.path, "-map", "0:V:0", "-c:v", "copy", "-f", "hevc", "-"]),
                            try Data(contentsOf: editor.extract(result, runner: runner)), try presentationTimes(result, tools, runner)))
        }
        try expect(!results[0].video.isEmpty && results[0].video == results[1].video && results[0].rpu == results[1].rpu
                   && results[0].times == originalPTS, "The direct route produces the same video, RPU and timestamps (8.1: \(convertP7))")
    }

    let melHEVC = root.appendingPathComponent("DV7 MEL.hevc"), mel = root.appendingPathComponent("DV7 MEL.mkv")
    _ = try runner.pipeline([
        ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-map", "0:V:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
        ToolCommand(tools["dovi_tool"], ["-m", "1", "convert", "-i", "-", "-o", melHEVC.path])
    ], job: "DV7 shared pass", stage: "Fixture")
    try runner.media(tools["mkvmerge"], ["-o", mel.path, "--default-duration", "0:24000/1001fps", "=" + melHEVC.path])
    for (name, input, transferLevels) in [("FEL Replace", base, false), ("FEL Transfer", base, true), ("MEL Replace", mel, false)] {
        config.tempDirectory = root.appendingPathComponent(name + " work").path
        let generator = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        let inputAsset = try input == base ? asset : Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
        var generation = GenerateOptions(input: input, configuration: config)
        generation.output = .mkv; generation.encoder = encoder
        generation.newProResID = UUID()
        generation.reconstructFEL = input == mel
        generation.transferLevels = transferLevels
        generation.remux.outputDirectory = root.appendingPathComponent(name)
        let job = try GeneratePlan(source: input, asset: inputAsset, options: generation)
        let passes = Recorder<String>()
        let generated = try job.task(tools: tools, service: generator, configuration: config).run(runner) { event in
            if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == input,
               event.message.contains("-map 0:V:0"), !event.message.contains("-frames:v 1") {
                passes.append(event.message)
            }
        }[0]
        let generationPasses = passes.values
        try expect(generationPasses.count == 2 && generationPasses.contains {
            $0.contains(encoder.codec) && $0.contains("-f hevc") && $0.contains("-f framecrc")
                && $0.contains("filter_units=remove_types=62|63") == !transferLevels
        }, "After RPU extraction, \(name) captures the appropriate HEVC layers and timestamps in the ProRes pass: \(generationPasses)")
        let sourceTimes = try presentationTimes(input, tools, runner)
        let summary = try generator.summary(generator.extract(generated, runner: runner), runner: runner)
        try expect(try (transferLevels ? summary.profileName == "DV 7 FEL" : summary.profile == 8)
                   && summary.frames == sourceTimes.count && presentationTimes(generated, tools, runner) == sourceTimes,
                   "\(name) preserves the original timeline and produces the expected Dolby Vision profile")
    }
    print("✓ DV7 Hybrid and Generate share Base reads and preserve the original timestamps.")
}

/// Renders ProRes and stops before the analysis.
private func renderedProRes(_ source: URL, name: String, encoder: ProResEncoder, root: URL, tools: Tools, runner: ToolRunner) throws
    -> (movies: [ProResMovie], renders: [String], warnings: [String]) {
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent(name + " work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    var options = GenerateOptions(input: source, configuration: configuration)
    options.encoder = encoder; options.output = .mkv; options.reconstructFEL = false; options.mastering = .p3_1000
    options.newProResID = UUID()
    options.remux.outputDirectory = root.appendingPathComponent(name + " output")
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
    let plan = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
    let stopping = ToolRunner(timeout: felTimeout), renders = Recorder<String>(), warnings = Recorder<String>()
    do {
        _ = try plan.task(tools: tools, service: service, configuration: configuration).run(stopping) { event in
            if event.level == .command, event.message.contains("-c:v " + encoder.codec) { renders.append(event.message) }
            if event.level == .warning { warnings.append(event.message) }
            if event.stage.hasPrefix("cm_analyze"), event.level == .stage { stopping.cancel() }
        }
        throw DoviRemuxerError("Generate should stop before the analysis")
    } catch is CancellationError {}
    return (try plan.availableProRes(service: service, runner: runner), renders.values, warnings.values)
}

/// VideoToolbox drops the frames that follow damaged video, while software decoding keeps them.
func checkGenerateDamagedVideo(_ root: URL, source: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: felTimeout), damaged = root.appendingPathComponent("Damaged video.mkv")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:V:0", "-c:v", "copy", damaged.path])
    let frames = try presentationTimes(damaged, tools, runner).count
    let file = try FileHandle(forUpdating: damaged)
    try file.seek(toOffset: try file.seekToEnd() / 5)
    try file.write(contentsOf: Data(repeating: 7, count: 40)); try file.close()
    // The transport_error_indicator of one packet. FFmpeg reports it before decoding.
    let transport = root.appendingPathComponent("Damaged transport.ts")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:V:0", "-c:v", "copy", transport.path])
    var packets = try Data(contentsOf: transport)
    packets[packets.count / 188 * 2 / 5 * 188 + 1] |= 0x80
    try packets.write(to: transport)
    for (input, encoder) in [(damaged, ProResEncoder.software), (damaged, .videotoolbox), (transport, .videotoolbox)] {
        let name = input.deletingPathExtension().lastPathComponent + " " + encoder.rawValue
        let (movies, renders, warnings) = try renderedProRes(input, name: name, encoder: encoder, root: root, tools: tools, runner: runner)
        try expect(renders.count == 2 && renders[0].contains("-hwaccel") && !renders[1].contains("-hwaccel")
                   && warnings.contains(localized("Hardware decoding failed. Rendering again with software decoding; check the source for damage.")),
                   "Damaged video is rendered again with software decoding (\(name)): \(renders)")
        try expect(movies.contains { $0.encoder == encoder } && movies.allSatisfy { $0.frames == frames },
                   "Only the complete ProRes remains (\(name))")
    }
    print("✓ Damaged video falls back to software decoding without losing frames.")
}

/// VideoToolbox ignores the left and top offsets of a crop written in the video.
func checkGenerateCroppedVideo(_ root: URL, source: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: felTimeout), cropped = root.appendingPathComponent("Cropped video.mkv")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:V:0", "-c:v", "copy",
                                       "-bsf:v", "hevc_metadata=crop_top=276:crop_bottom=276", cropped.path])
    let movies = try renderedProRes(cropped, name: "Cropped", encoder: .videotoolbox, root: root, tools: tools, runner: runner).movies
    func firstFrame(_ file: URL) throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", file.path, "-map", "0:V:0", "-frames:v", "1", "-vf", "scale=96:40,format=gray", "-f", "rawvideo", "-"]),
                       job: file.lastPathComponent, stage: "Test", capture: true)
    }
    let expected = try firstFrame(cropped), rendered = try firstFrame(movies[0].url)
    let difference = zip(expected, rendered).map { abs(Int($0) - Int($1)) }.max() ?? 255
    try expect(expected.count == rendered.count && difference < 8, "ProRes shows the cropped picture: \(difference)")
    print("✓ Generate renders the visible part of cropped video.")
}

func checkHybridProfile8Copy(_ root: URL, raw: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: 30)
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("P8 work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: runner)
    let injected = root.appendingPathComponent("P8 Base.hevc")
    let base = root.appendingPathComponent("P8 Base.mkv")
    let timing = root.appendingPathComponent("P8 timestamps.txt")
    try "# timestamp format v2\n0\n42\n90\n120\n166\n210\n".write(to: timing, atomically: true, encoding: .utf8)
    try runner.media(tools["dovi_tool"], ["inject-rpu", "--no-add-aud", "-r", rpu.path, "-o", injected.path, raw.path])
    try runner.media(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "--timestamps", "0:" + timing.path, "=" + injected.path])
    let inspector = Inspector(tools: tools, temp: configuration.tempURL)
    let asset = try inspector.inspect(base, runner: runner)
    let donor = try service.edit(rpu, json: Data(#"{"active_area":{"presets":[{"id":0,"top":8,"bottom":8,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
    var options = HybridOptions(input: base, configuration: configuration)
    options.output = .mkv; options.useDonorRPU = true; options.wholeRPU = false; options.levels = [5]; options.sync = .manual
    options.fix.l5Mode = .keep; options.fix.fixL6 = false
    options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
    options.remux.outputDirectory = root.appendingPathComponent("P8 Hybrid")
    try checkHybridP8SidecarConflict(root, base: base, donor: donor, asset: asset, options: options, tools: tools, runner: runner)
    let transfer = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let commands = Recorder<String>()
    let output = try HybridJob(plan: transfer, tools: tools, service: service, runner: runner) { event in
        if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == base,
           event.message.contains("-map 0:V:0") { commands.append(event.message) }
    }.run()[0]
    let passes = commands.values
    try expect(passes.count == 1 && passes[0].contains("-f framecrc") && passes[0].contains("dovi_tool extract-rpu"),
               "P8 transfer reads the Base once to obtain HEVC, timestamps and Original RPU")
    let transferredRPU = try service.extract(output, runner: runner)
    try expect(try presentationTimes(output, tools, runner) == presentationTimes(base, tools, runner) && Data(contentsOf: transferredRPU) == Data(contentsOf: donor),
               "P8 transfer preserves Base PTS and applies the Donor L5")

    var rpuOnly = options
    rpuOnly.output = .rpu; rpuOnly.useDonorRPU = false
    rpuOnly.remux.tempDirectory = root.appendingPathComponent("P8 RPU work")
    rpuOnly.remux.outputDirectory = root.appendingPathComponent("P8 RPU output")
    let originalService = RPUService(tools: tools, temp: rpuOnly.remux.tempDirectory)
    let standalone = try HybridPlan(base: base, asset: asset, options: rpuOnly)
    commands.removeAll()
    let original = try HybridJob(plan: standalone, tools: tools, service: originalService, runner: runner) { event in
        if event.level == .command, event.stage == LogStage.rpuExtraction, event.source == base {
            commands.append(event.message)
        }
    }.run()[0]
    let extraction = commands.values
    try expect(extraction.count == 1 && extraction[0].contains("extract-rpu") && extraction[0].contains(base.path)
               && extraction[0].contains(tools["ffmpeg"].path),
               "Standalone DV8 Matroska RPU extraction reads the Base once through ffmpeg")
    try expect(try Data(contentsOf: original) == Data(contentsOf: rpu), "Standalone extraction preserves the Base RPU byte for byte")

    let mp4Base = root.appendingPathComponent("P8 Base.mp4")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-map", "0:V:0", "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1", mp4Base.path])
    for (input, format) in [(base, HybridOutput.mkv), (mp4Base, .mp4)] {
        var replace = options
        replace.wholeRPU = true; replace.output = format
        replace.remux.tempDirectory = root.appendingPathComponent("P8 replacement work " + format.rawValue)
        replace.remux.outputDirectory = root.appendingPathComponent("P8 replacement " + format.rawValue)
        let cold = RPUService(tools: tools, temp: replace.remux.tempDirectory)
        let plan = try HybridPlan(base: input, donor: donor, asset: inspector.inspect(input, runner: runner), options: replace)
        commands.removeAll()
        let replaced = try HybridJob(plan: plan, tools: tools, service: cold, runner: runner) { event in
            if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == input,
               event.message.contains("-map 0:V:0"), !event.message.contains("-frames:v 1") {
                commands.append(event.message)
            }
        }.run()[0]
        let passes = commands.values
        try expect(passes.count == 1 && passes[0].contains("-f framecrc") && passes[0].contains("dovi_tool extract-rpu"),
                   "DV8 replacement in \(format.rawValue) reads the Base once")
        try expect(try presentationTimes(replaced, tools, runner) == presentationTimes(input, tools, runner) && Data(contentsOf: cold.extract(replaced, runner: runner)) == Data(contentsOf: donor),
                   "DV8 replacement in \(format.rawValue) retains Base PTS and the full Donor RPU")
    }
    try checkHybridMP4Preroll(root, base: mp4Base, donor: donor, options: options, tools: tools, runner: runner)

    options.output = .hevc; options.useDonorRPU = false
    for (input, metadata) in [(base, asset), (injected, try inspector.inspect(injected, runner: runner))] {
        let plan = try HybridPlan(base: input, asset: metadata, options: options)
        let reinjected = Mutex(false)
        let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner) { event in
            if event.level == .command, event.message.contains("dovi_tool inject-rpu") { reinjected.withLock { $0 = true } }
        }.run()[0]
        let result = try service.extract(output, runner: runner)
        try expect(try !reinjected.withLock { $0 } && Data(contentsOf: result) == Data(contentsOf: rpu),
                   "Unchanged embedded RPU is carried through to HEVC without injection")
        if input == injected {
            try expect(try Data(contentsOf: output) == Data(contentsOf: injected), "Unchanged raw Base is copied byte for byte")
        }
    }

    for (input, format) in [(injected, HybridOutput.hevc), (base, .mkv), (mp4Base, .mp4)] {
        let source = root.appendingPathComponent("P8 sidecar \(format.rawValue).\(input.pathExtension)")
        let sidecar = root.appendingPathComponent(try TemporaryStorage.originalName(source))
        try FileManager.default.copyItem(at: input, to: source)
        try FileManager.default.copyItem(at: donor, to: sidecar)
        let asset = try inspector.inspect(source, runner: runner)
        options.output = format
        options.remux.outputDirectory = root.appendingPathComponent("Sidecar \(format.rawValue)")
        let plan = try HybridPlan(base: source, asset: asset, options: options)
        let result = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
        try expect(try Data(contentsOf: service.extract(result, runner: runner)) == Data(contentsOf: donor),
                   "Hybrid injects the selected external Original when no RPU edits are needed (\(format.rawValue))")
        if format == .hevc {
            try Data(contentsOf: rpu).write(to: sidecar, options: .atomic)
            var replacement = options
            replacement.remux.outputDirectory = root.appendingPathComponent("Changed Original")
            let fresh = try HybridPlan(base: source, asset: asset, options: replacement)
            let updated = try HybridJob(plan: fresh, tools: tools, service: service, runner: runner).run()[0]
            try expect(try Data(contentsOf: service.extract(updated, runner: runner)) == Data(contentsOf: rpu),
                       "Hybrid rebuilds from the changed Original even when a previous HEVC is still available")
        }
    }
}

private func checkHybridMP4Preroll(_ root: URL, base: URL, donor: URL, options: HybridOptions,
                                   tools: Tools, runner: ToolRunner) throws {
    let trimmed = root.appendingPathComponent("P8 trimmed Base.mp4")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-ss", "0.080", "-i", base.path, "-map", "0:V:0",
                        "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1", trimmed.path])
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("MP4 preroll work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(trimmed, runner: runner)
    let startedProcessing = Mutex(false)
    let record: LogSink = { event in
        if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true { startedProcessing.withLock { $0 = true } }
    }
    func expectEarlyRejection(_ context: String, _ run: () throws -> [URL]) throws {
        guard case .failure(let error) = Result(catching: run) else {
            throw DoviRemuxerError("\(context) accepted MP4 preroll")
        }
        try expect(error.localizedDescription.contains("hidden frames") && !startedProcessing.withLock { $0 },
                   "\(context) rejects MP4 preroll before video processing: \(error.localizedDescription)")
    }
    var hybrid = options
    hybrid.wholeRPU = true
    hybrid.remux.tempDirectory = configuration.tempURL
    hybrid.remux.outputDirectory = root.appendingPathComponent("MP4 preroll output")
    for format in [HybridOutput.mkv, .mp4] {
        hybrid.output = format
        let plan = try HybridPlan(base: trimmed, donor: donor, asset: asset, options: hybrid)
        try expectEarlyRejection("Hybrid \(format.rawValue)") {
            try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: record).run()
        }
    }
    var generate = GenerateOptions(input: trimmed, configuration: configuration)
    generate.output = .mp4
    generate.remux.outputDirectory = hybrid.remux.outputDirectory
    let plan = try GeneratePlan(source: trimmed, asset: asset, options: generate)
    try expectEarlyRejection("Generate") {
        try GenerateJob(plan: plan, tools: tools, service: service, configuration: configuration, runner: runner, log: record).run()
    }

    hybrid.useDonorRPU = false
    let unchanged = try HybridPlan(base: trimmed, asset: asset, options: hybrid)
    _ = try HybridJob(plan: unchanged, tools: tools, service: service, runner: runner).run()
}

private func checkHybridP8SidecarConflict(_ root: URL, base: URL, donor: URL, asset: MediaAsset,
                                          options: HybridOptions, tools: Tools, runner: ToolRunner) throws {
    let sidecar = root.appendingPathComponent("P8 sidecar conflict.en.srt")
    let text = Data("1\n00:00:00,500 --> 00:00:01,500\nDonor text\n".utf8)
    try text.write(to: sidecar)
    for sync in [RPUSync.manual, .auto] {
        var replace = options
        replace.wholeRPU = true
        replace.sync = sync
        if sync == .manual { replace.shift = 2 } else { replace.automaticShift = 2 }
        replace.donorSources = [sidecar]
        replace.remux.copyExternalSRT = true
        replace.remux.createSubfolder = false
        replace.remux.filename = "P8 sidecar conflict"
        replace.remux.outputDirectory = root
        replace.remux.tempDirectory = root.appendingPathComponent("P8 sidecar conflict " + sync.rawValue)
        let cold = RPUService(tools: tools, temp: replace.remux.tempDirectory)
        let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: [Subtitles.track(at: sidecar)], options: replace)
        do {
            _ = try HybridJob(plan: plan, tools: tools, service: cold, runner: runner).run()
            throw NSError(domain: "Shifted Donor subtitle overwrite accepted", code: 1)
        } catch is RemuxConflict {}
        let baseFiles = try plan.workingStore().candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(plan.workingRecipe(), losesEL: false))
        try expect(try baseFiles.isEmpty && Data(contentsOf: sidecar) == text,
                   "With a known shift, a sidecar conflict stops P8 replacement before preparing Base HEVC")
    }
}

func checkHybridHDRCopy(_ root: URL, hlg: Bool, raw: URL, donor: URL, tools: Tools, runner: ToolRunner) throws {
    let root = root.appendingPathComponent(hlg ? "HLG copy" : "HDR10 copy")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let nonTagged = root.appendingPathComponent("No container color.hevc")
    let base = root.appendingPathComponent("Container-only HDR.mkv")
    let timing = root.appendingPathComponent("HDR Base timestamps.txt")
    try "# timestamp format v2\n0\n42\n90\n120\n166\n210\n".write(to: timing, atomically: true, encoding: .utf8)
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", raw.path, "-map", "0:V:0", "-c:v", "copy", "-bsf:v",
        "hevc_metadata=colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2", "-f", "hevc", nonTagged.path])
    try runner.media(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "--timestamps", "0:" + timing.path,
        "--color-primaries", "0:9", "--color-transfer-characteristics", hlg ? "0:18" : "0:16", "--color-matrix-coefficients", "0:9", "=" + nonTagged.path])
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("HDR work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(base, runner: runner)
    var options = HybridOptions(input: base, configuration: configuration)
    options.output = .mkv; options.wholeRPU = true; options.sync = .manual
    options.fix.l5Mode = .keep; options.fix.fixL6 = false
    options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
    options.remux.outputDirectory = root.appendingPathComponent("HDR Hybrid")
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let commands = Recorder<String>()
    let stopping = ToolRunner()
    let cancelled = HybridJob(plan: plan, tools: tools, service: service, runner: stopping) { event in
        if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == base,
           event.message.contains("-map 0:V:0"), !event.message.contains("-frames:v 1"), !event.message.contains("extract-rpu") {
            commands.append(event.message)
        }
        if event.stage == "Final RPU", event.level == .stage { stopping.cancel() }
    }
    do {
        _ = try cancelled.run()
        throw DoviRemuxerError("Hybrid published output after cancellation")
    } catch is CancellationError {}
    let passes = commands.values
    try expect(passes.count == 1 && passes[0].contains("-f framecrc") && passes[0].contains("-f hevc"),
               "One full HDR10 or HLG Base read captures HEVC and PTS")
    let checkpoint = try plan.workingStore().candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(plan.workingRecipe(), losesEL: false)).first
    try expect(checkpoint?.verified == true && !FileManager.default.fileExists(atPath: plan.outputURL().path),
               "Cancellation preserves the complete Base checkpoint for resumption")

    commands.removeAll()
    let fresh = RPUService(tools: tools, temp: configuration.tempURL)
    let recipe = try plan.workingRecipe()
    options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
    let changed = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    try expect(try changed.workingRecipe() != recipe, "Changed L5 needs a new RPU")
    let result = try HybridJob(plan: changed, tools: tools, service: fresh, runner: runner) { event in
        if event.level == .command, event.tool?.hasPrefix("ffmpeg") == true, event.source == base,
           event.message.contains("-map 0:V:0") { commands.append(event.message) }
    }.run()[0]
    try expect(commands.values.isEmpty, "Resuming with a changed L5 uses the saved Base scan and PTS")
    try expect(try presentationTimes(result, tools, runner) == presentationTimes(base, tools, runner) && fresh.summary(fresh.extract(result, runner: runner), runner: runner).frames == 6,
               "Resumed HDR10 or HLG Hybrid preserves every presentation timestamp and injects one RPU per picture")

    try expect(!FileManager.default.fileExists(atPath: checkpoint!.url.path), "The reused Base HEVC is removed after injection")

    options.output = .hevc; options.fix.l5Mode = .keep
    let rawPlan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let output = try HybridJob(plan: rawPlan, tools: tools, service: fresh, runner: runner).run()[0]
    let color = try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_entries",
        "stream=color_space,color_transfer,color_primaries", "-of", "csv=p=0", output.path])
    try expect(String(decoding: color, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "bt2020nc,\(hlg ? "arib-std-b67" : "smpte2084"),bt2020",
               "Hybrid HEVC preserves PQ or HLG and BT.2020 carried only by the Base container")
    let exportedRPU = try fresh.extract(output, runner: runner)
    try expect(try Data(contentsOf: exportedRPU) == Data(contentsOf: donor), "Copying color tags preserves RPU bytes")
}

func checkHybridTrackOnlyAutoShift(_ root: URL, raw: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("Track-only work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL)
    let base = root.appendingPathComponent("Track-only Base.hevc")
    let donorVideo = root.appendingPathComponent("Track-only Donor.hevc")
    let donor = root.appendingPathComponent("Track-only Donor.mkv")
    let subtitle = root.appendingPathComponent("Embedded track.srt")
    let baseRPU = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-0":true,"1-1":true,"2-2":false,"3-3":true,"4-5":false}}"#.utf8), runner: runner)
    let donorRPU = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-2":true,"3-3":false,"4-4":true,"5-5":false}}"#.utf8), runner: runner)
    try service.inject(baseRPU, into: raw, output: base, source: raw, runner: runner)
    try service.inject(donorRPU, into: raw, output: donorVideo, source: raw, runner: runner)
    try "1\n00:00:00,125 --> 00:00:00,200\nDonor text\n".write(to: subtitle, atomically: true, encoding: .utf8)
    try runner.media(tools["mkvmerge"], ["-o", donor.path, "--default-duration", "0:24fps", "=" + donorVideo.path, subtitle.path])
    let inspector = Inspector(tools: tools, temp: configuration.tempURL)
    let asset = try inspector.inspect(base, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    let tracks = donorAsset.tracks.filter { $0.kind == .subtitles }.map { track in
        var selected = track
        selected.selected = true
        return selected
    }
    var options = HybridOptions(input: base, configuration: configuration)
    options.output = .mkv; options.useDonorRPU = false; options.fps = "24"
    options.fix.l5Mode = .keep; options.fix.fixL6 = false
    options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
    options.donorSources = [donor]
    options.remux.outputDirectory = root.appendingPathComponent("Track-only Hybrid")
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset)
    let editedDonor = Mutex(false)
    let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner) { event in
        if event.level == .command, event.message.contains("dovi_tool editor"),
           event.message.contains(donor.lastPathComponent) { editedDonor.withLock { $0 = true } }
    }.run()[0]
    let copied = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", output.path, "-map", "0:s:0", "-f", "srt", "-"])
    let doc = try SRTDocument(String(decoding: copied, as: UTF8.self))
    try expect(doc.cues.first.map { abs($0.start - 83) <= 1 } == true && !editedDonor.withLock({ $0 }),
               "Auto Shift moves the Donor subtitle by one frame without editing its RPU")

    let short = try service.sync(donorRPU, baseFrames: 4, shift: 0, runner: runner)
    let crop = ActiveArea(top: 8, bottom: 8, left: 0, right: 0)
    let l5 = try JSONSerialization.jsonObject(with: L5Configuration(area: crop).data())
    let constant = try service.edit(short, json: JSONSerialization.data(withJSONObject: ["active_area": l5]), runner: runner)
    options.output = .rpu; options.sync = .manual; options.shift = 1; options.fix.l5Mode = .donor
    let constantL5 = try HybridPlan(base: base, donor: constant, asset: asset, options: options)
    let donorEdited = Mutex(false)
    let prepared = try constantL5.prepare(service: service, runner: runner) { event in
        if event.level == .command, event.message.contains("dovi_tool editor"), event.source == constant {
            donorEdited.withLock { $0 = true }
        }
    }
    try expect(prepared.summary.frames == 6 && prepared.fixed.l5?.presets.first?.area == crop && !donorEdited.withLock({ $0 }),
               "Hybrid applies constant L5 from a shorter Donor without realigning its RPU")
}
