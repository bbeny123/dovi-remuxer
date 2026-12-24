import Foundation
import DoviRemuxerCore
import Synchronization

func checkGeneratedVariableTiming(_ root: URL, source: URL, cuts: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: 45)
    let base = root.appendingPathComponent("VFR Generate Base.mkv")
    let timestamps = root.appendingPathComponent("VFR Generate timestamps.txt")
    let times = [0, 42, 87, 124, 167, 224, 250, 292, 334, 372, 420, 459]
    try ("# timestamp format v2\n" + times.map(String.init).joined(separator: "\n") + "\n")
        .write(to: timestamps, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "--timestamps",
        "0:" + timestamps.path, "=" + source.path], allowedExitCodes: [0, 1]), job: "Generate timing", stage: "Fixture")
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("Generate VFR work").path
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(base, runner: runner)
    var options = GenerateOptions(input: base, configuration: configuration)
    options.encoder = .software; options.profile = 0
    options.cuts = .file(cuts); options.mastering = .p3_1000
    options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.remux.outputDirectory = root.appendingPathComponent("Generate timeline output")
    func packetTimes(_ url: URL) throws -> [Int] {
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_entries",
            "packet=pts_time", "-of", "csv=p=0", url.path]), job: "Generate timing", stage: "Verify", capture: true)
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            Double($0).map { Int(($0 * 1000).rounded()) }
        }.sorted()
    }
    let original = try packetTimes(base)
    try expect(original == times, "Generate fixture contains the intended variable frame intervals")
    for (format, fps) in [(HybridOutput.mkv, ""), (.mp4, ""), (.mkv, "24")] {
        options.output = format; options.fps = fps
        options.remux.filename = format.rawValue + (fps.isEmpty ? "-auto" : "-explicit")
        let plan = try GeneratePlan(source: base, asset: asset, tracks: asset.tracks, options: options)
        let commands = Mutex<[String]>([])
        let record: LogSink = { event in
            if event.level == .command, event.source == base, event.tool?.hasPrefix("ffmpeg") == true {
                commands.withLock { $0.append(event.message) }
            }
        }
        var savedBase: URL?
        if format == .mkv, fps.isEmpty {
            let stopping = ToolRunner(timeout: 45)
            do {
                _ = try GenerateJob(plan: plan, tools: tools, service: service, configuration: configuration, runner: stopping) { event in
                    record(event)
                    if event.stage.hasPrefix("cm_analyze"), event.level == .stage { stopping.cancel() }
                }.run()
                throw DoviRemuxerError("Generate should stop before analyzing the freshly rendered ProRes.")
            } catch is CancellationError {}
            let store = try WorkingFileStore(source: base, output: options.remux.outputDirectory,
                temp: options.remux.tempDirectory, options: options.remux.workingFiles)
            let checkpoint = try store.candidates(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: false)).first
            try expect(checkpoint?.verified == true && checkpoint?.owned == true,
                       "The Base HEVC captured with ProRes is ready to resume")
            savedBase = checkpoint?.url
            let passes = commands.withLock { $0.filter { $0.contains("-c:v prores_ks") } }
            try expect(passes.count == 1 && passes[0].contains("-f hevc") && passes[0].contains("-f framecrc"),
                       "One FFmpeg input provides ProRes, Base HEVC and PTS")
            if let savedBase {
                let expected = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-map", "0:V:0",
                    "-c:v", "copy", "-f", "hevc", "-"]), job: "Generate timing", stage: "Verify", capture: true)
                try expect(try Data(contentsOf: savedBase) == expected, "The combined pass preserves the Base HEVC bytes")
            }
        }
        if format == .mp4 {
            let stopping = ToolRunner(timeout: 45)
            do {
                _ = try GenerateJob(plan: plan, tools: tools, service: service, configuration: configuration, runner: stopping) { event in
                    if event.stage == "DV configuration", event.level == .success { stopping.cancel() }
                }.run()
                throw DoviRemuxerError("Generate should stop after publishing the MP4 mux input.")
            } catch is CancellationError {}
            try expect(try plan.resumeArtifacts().first?.kind == .muxMKV, "Generate saves a reusable MP4 mux input before cancellation")
        }
        let beforeResume = commands.withLock { $0.count }
        var resumed = plan
        if savedBase != nil {
            var changed = options; changed.tuning = options.tuning == 0 ? 1 : 0
            resumed = try GeneratePlan(source: base, asset: asset, tracks: asset.tracks, options: changed)
        }
        let output = try GenerateJob(plan: resumed, tools: tools, service: service, configuration: configuration, runner: runner, log: record).run()[0]
        if format == .mkv, fps.isEmpty {
            let extractions = commands.withLock { $0.filter { $0.contains("extract-rpu") } }
            try expect(extractions.count == 1 && extractions[0].contains("-t 2"),
                       "Generate finishes muxing HDR10 with only a short Base RPU probe")
            try expect(commands.withLock { $0.dropFirst(beforeResume).allSatisfy { !$0.contains("-map 0:V:0") } },
                       "Resuming with another tuning uses the saved ProRes, copied Base and timestamps")
            try expect(savedBase.map { !FileManager.default.fileExists(atPath: $0.path) } == true,
                       "Successfully publishing Generate removes its temporary Base HEVC")
        }
        let actual = try packetTimes(output)
        let expected = fps.isEmpty ? original : times.indices.map { Int((Double($0) * 1000 / 24).rounded()) }
        try expect(actual == expected, "Generate \(format.rawValue) at \(fps.isEmpty ? "Auto FPS" : fps) keeps the intended timeline: \(actual)")
    }

    configuration.tempDirectory = root.appendingPathComponent("Generate VFR with Export work").path
    let withExport = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    var exportOptions = ExportOptions(configuration: configuration)
    exportOptions.kinds = [.hevc]; exportOptions.layers = [.combined]
    exportOptions.outputDirectory = options.remux.outputDirectory
    let exported = try ExportPlan(input: base, asset: asset, options: exportOptions).task(tools: tools, service: withExport).run(runner, { _ in })[0]
    let exportedStamp = try FileStamp(exported)
    options.remux.tempDirectory = configuration.tempURL
    options.remux.filename = "Generate with Export"
    options.newProResID = UUID(); options.fps = ""
    let withExportPlan = try GeneratePlan(source: base, asset: asset, options: options)
    let events = Mutex<[LogEvent]>([])
    let output = try withExportPlan.task(tools: tools, service: withExport, configuration: configuration).run(runner) { event in
        events.withLock { $0.append(event) }
    }[0]
    let captured = events.withLock { $0 }
    let timing = captured.filter { $0.level == .command && $0.source == base && $0.message.contains("-f framecrc") }
    try expect(timing.count == 1 && timing[0].stage == "ProRes" && !timing[0].message.contains("-f hevc")
               && captured.contains { $0.level == .reused && $0.message.contains(exported.path) },
               "Generate captures timestamps while rendering ProRes and uses the existing HEVC from Export")
    try expect(try packetTimes(output) == original && FileStamp(exported) == exportedStamp,
               "Export reuse preserves the full Base timeline without modifying the exported HEVC")
    print("✓ Generate preserves variable Base timing at Auto FPS, including MP4 recovery, and uses CFR for explicit FPS.")
    try checkGeneratedTransportTiming(root, video: base, cuts: .file(cuts), reconstructFEL: false, tools: tools, runner: runner)
}

func checkGeneratedTransportTiming(_ root: URL, video: URL, cuts: GenerateCutsSource, reconstructFEL: Bool,
                                   tools: Tools, runner: ToolRunner, configuration defaults: Configuration = .init()) throws {
    func packetTimes(_ url: URL, stream: String) throws -> [Double] {
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", stream,
            "-show_entries", "packet=pts_time", "-of", "json", url.path]), job: "Generate transport", stage: "Verify", capture: true)
        let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let packets = report?["packets"] as? [[String: Any]] ?? []
        return packets.compactMap { ($0["pts_time"] as? String).flatMap(Double.init) }.sorted()
    }

    for (suffix, format) in [("ts", HybridOutput.mkv), ("m2ts", .mp4)] {
        let input = root.appendingPathComponent(video.deletingPathExtension().lastPathComponent + "." + suffix)
        let transport = suffix == "m2ts" ? ["-mpegts_m2ts_mode", "1"] : []
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-itsoffset", "0.125", "-i", video.path,
            "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=0.75", "-map", "0:V:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", "ac3"]
            + transport + [input.path]), job: "Generate transport", stage: "Fixture")
        var configuration = defaults
        configuration.tempDirectory = root.appendingPathComponent("Generate " + suffix + " work").path
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(input, runner: runner)
        let tracks = asset.tracks.filter { $0.kind == .audio }.map { audio in
            var track = audio
            track.selected = true
            return track
        }
        var options = GenerateOptions(input: input, configuration: configuration)
        options.encoder = .software; options.profile = 0; options.output = format
        options.cuts = cuts; options.mastering = .p3_1000; options.reconstructFEL = reconstructFEL
        options.fix.l5Mode = .manual; options.fix.fixL6 = false
        options.remux.outputDirectory = root.appendingPathComponent("Generate transport output")
        let plan = try GeneratePlan(source: input, asset: asset, tracks: tracks, options: options)
        let timingCommands = Mutex<[String]>([])
        let output = try plan.task(tools: tools, service: service, configuration: configuration).run(runner) { event in
            if event.level == .command, event.source == input, event.message.contains("-f framecrc") {
                timingCommands.withLock { $0.append(event.message) }
            }
        }[0]
        let commands = timingCommands.withLock { $0 }
        let sharedOutput = reconstructFEL ? "-f hevc pipe:1" : "-c:v prores_ks"
        try expect(commands.count == 1 && commands[0].contains(sharedOutput) && commands[0].contains("-f hevc"),
                   "Generate \(suffix) captures PTS in the same FFmpeg read as \(reconstructFEL ? "the FEL split" : "the ProRes and Base outputs")")

        let sourceAudio = try packetTimes(input, stream: "a:0"), outputAudio = try packetTimes(output, stream: "a:0")
        let sourceVideo = try packetTimes(input, stream: "v:0"), outputVideo = try packetTimes(output, stream: "v:0")
        guard let sourceStart = sourceAudio.first, let videoStart = sourceVideo.first, videoStart - sourceStart > 0.1 else {
            throw DoviRemuxerError("The Generate transport check needs leading audio.")
        }
        guard let outputStart = outputAudio.first else {
            throw DoviRemuxerError("Generate \(suffix) → \(format.rawValue) did not retain audio.")
        }
        for (original, result) in [(sourceVideo, outputVideo), (sourceAudio, outputAudio)] {
            try expect(original.count == result.count && zip(original, result).allSatisfy {
                abs(($0.0 - sourceStart) - ($0.1 - outputStart)) <= 0.00101
            }, "Generate \(suffix) → \(format.rawValue) preserves packet timing relative to audio start")
        }
    }
    let mode = reconstructFEL ? "FEL" : "HDR10"
    print("✓ Generate shares \(mode) TS/M2TS reads and preserves video timing and leading audio.")
}

func checkExplicitFPSArguments(_ root: URL, source: URL, cuts: URL, tools: Tools) throws {
    let fps = " \t23.976\n"
    for equivalent in ["24000/1001", " \t", fps] {
        try expect(try MediaTime.fpsArgument(equivalent) == "24000/1001", "Default FPS spellings produce the same tool argument")
    }
    try expect(try MediaTime.fpsArgument(" 30000/1001\n") == "30000/1001" && MediaTime.fpsArgument("\t50 ") == "50",
               "Pasted rational and integer rates keep their normalized tool arguments")

    let sourceStamp = try FileStamp(source)
    let runner = ToolRunner(timeout: 45)
    let directory = root.appendingPathComponent("explicit-fps")
    var configuration = Configuration()
    configuration.tempDirectory = directory.appendingPathComponent("temp").path
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    let inspector = Inspector(tools: tools, temp: configuration.tempURL)
    let asset = try inspector.inspect(source, runner: runner)
    var options = GenerateOptions(input: source, configuration: configuration)
    options.encoder = .software; options.profile = 0
    options.output = .mkv; options.fps = fps; options.cuts = .file(cuts); options.mastering = .p3_1000
    options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.remux.outputDirectory = directory.appendingPathComponent("generate")
    let generated = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
        .task(tools: tools, service: service, configuration: configuration).run(runner, { _ in })[0]
    let generatedAsset = try inspector.inspect(generated, runner: runner)
    let rate = generatedAsset.tracks.first { $0.kind == .video }!.frameRate!
    try expect(abs(try MediaTime.fps(rate) - MediaTime.defaultFPS) < 0.000001,
               "Generate renders, analyzes and muxes the validated explicit FPS")
    let rpu = try service.extract(generated, runner: runner)

    var hybrid = HybridOptions(input: source, configuration: configuration)
    hybrid.output = .mkv; hybrid.fps = fps; hybrid.wholeRPU = true; hybrid.sync = .manual
    hybrid.fix.l5Mode = .keep; hybrid.fix.fixL6 = false
    hybrid.fix.firstCut = false; hybrid.fix.edgeCuts = false; hybrid.fix.lastCut = false
    hybrid.remux.outputDirectory = directory.appendingPathComponent("hybrid")
    let injected = try HybridPlan(base: source, donor: rpu, asset: asset, tracks: asset.tracks, options: hybrid)
        .task(tools: tools, service: service).run(runner, { _ in })[0]
    let injectedAsset = try inspector.inspect(injected, runner: runner)
    let injectedRate = injectedAsset.tracks.first { $0.kind == .video }!.frameRate!
    try expect(abs(try MediaTime.fps(injectedRate) - MediaTime.defaultFPS) < 0.000001,
               "Hybrid muxes the validated explicit FPS")
    try expect(try Data(contentsOf: service.extract(injected, runner: runner)) == Data(contentsOf: rpu),
               "Hybrid preserves every donor RPU byte with the normalized FPS")
    try expect(try FileStamp(source) == sourceStamp, "Explicit FPS transformation leaves the source untouched")
    print("✓ Generate and Hybrid accept validated whitespace FPS without changing RPU bytes.")
}

func checkGeneratedFrameRateResumption(_ root: URL, source: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default
    let failingMux = root.appendingPathComponent("fail-generated-mux")
    try "#!/bin/sh\nexit 2\n".write(to: failingMux, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingMux.path)
    for kind in [WorkingFileKind.finalRPU, .hybridHEVC, .muxMKV] {
        let directory = root.appendingPathComponent("generated-fps-" + kind.rawValue)
        var configuration = Configuration()
        configuration.tempDirectory = directory.appendingPathComponent("temp").path
        try TemporaryStorage.prepare(configuration.tempURL)
        configuration.tools["cm_analyze"] = "/missing/cm_analyze"
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
        try expect(try MediaTime.fps(asset.tracks.first { $0.kind == .video }!.frameRate!) == 24,
                   "Recovery fixture has a 24 FPS stream rate, distinct from the resolved preparation rate")
        var options = GenerateOptions(input: source, configuration: configuration)
        options.output = kind == .muxMKV ? .mp4 : .mkv
        options.fps = ""
        options.fix.l5Mode = .manual; options.fix.fixL6 = false
        options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
        options.remux.outputDirectory = directory.appendingPathComponent("output")
        let plan = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
        let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(),
            temp: configuration.tempURL, options: options.remux.workingFiles)
        let recipe = try plan.workingRecipe()
        let generated = try store.path(.generatedRPU, recipe: recipe)
        try fm.createDirectory(at: generated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: rpu, to: generated)
        // Auto preparation can resolve avg_frame_rate independently of the stream's r_frame_rate.
        try store.remember(.generatedRPU, recipe: recipe, files: [generated], owned: false,
            metadata: WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8, l5: L5Configuration(area: ActiveArea()), fps: "25"))

        var failing = configuration
        failing.tools[kind == .muxMKV ? "ffmpeg" : "mkvmerge"] = failingMux.path
        var failure: ToolFailure?
        do {
            _ = try GenerateJob(plan: plan, tools: Tools(configuration: failing), service: service,
                configuration: failing, runner: runner).run()
        } catch let error as ToolFailure { failure = error }
        try expect(failure?.command.executable == failingMux, "Fixture stops at the intended downstream mux")
        let candidate = try store.candidates(kind, recipe: recipe).first { $0.verified }
        try expect(candidate?.metadata.fps == "25", "\(kind.title) retains the resolved preparation FPS")
        let final = try store.candidates(.finalRPU, recipe: recipe).first { $0.verified }!
        let expectedRPU = try Data(contentsOf: final.url)
        for earlier in [WorkingFileKind.generatedRPU, .finalRPU, .hybridHEVC] where earlier != kind {
            let file = try store.path(earlier, recipe: recipe)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        }

        let output = try GenerateJob(plan: plan, tools: Tools(configuration: configuration), service: service,
            configuration: configuration, runner: runner).run()[0]
        let recovered = try Inspector(tools: tools, temp: configuration.tempURL).inspect(output, runner: runner)
        let rate = recovered.tracks.first { $0.kind == .video }!.frameRate!
        try expect(try MediaTime.fps(rate) == 25, "Recovery from \(kind.title) preserves the original 25 FPS mux timing")
        try expect(try Data(contentsOf: service.extract(output, runner: runner)) == expectedRPU,
                   "Recovery from \(kind.title) preserves every RPU byte")
    }
    print("✓ Generate recovery preserves resolved Auto FPS through Final RPU, Hybrid HEVC and Mux MKV.")
}
