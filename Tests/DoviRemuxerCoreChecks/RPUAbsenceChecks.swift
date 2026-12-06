import Foundation
import DoviRemuxerCore
import Synchronization

func checkRPUAbsence(_ root: URL, source: URL, tools: Tools) throws {
    let directory = root.appendingPathComponent("rpu-absence")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let input = directory.appendingPathComponent("HDR10.hevc"), temp = directory.appendingPathComponent("temp")
    try FileManager.default.copyItem(at: source, to: input)
    let original = try FileStamp(input), commands = Mutex<[LogEvent]>([])
    let runner = ToolRunner(timeout: 20)
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    func absent(_ service: RPUService, seconds: Double? = nil, allowExtraction: Bool = true, runner: ToolRunner) throws {
        do {
            _ = try service.extract(input, sampleSeconds: seconds, allowExtraction: allowExtraction, runner: runner, log: log)
            throw DoviRemuxerError("HDR10 fixture unexpectedly contains RPU")
        } catch is NoRPUMetadata { }
    }
    let service = RPUService(tools: tools, temp: temp)
    try absent(service, seconds: 0.1, runner: runner)
    try expect(service.hasNoRPU(input, sampleSeconds: 0.1) && !service.hasNoRPU(input), "sample absence never establishes full-file absence")
    let restarted = RPUService(tools: tools, temp: temp)
    try expect(!restarted.hasNoRPU(input, sampleSeconds: 0.1), "sample absence is not persisted as authoritative metadata")
    commands.withLock { $0.removeAll() }
    try absent(restarted, runner: runner)
    try expect(commands.withLock { $0.contains { $0.message.contains("extract-rpu") } }, "a negative sample does not skip the full extraction")
    let restored = RPUService(tools: tools, temp: temp)
    try expect(restored.hasNoRPU(input) && restored.hasNoRPU(input, sampleSeconds: 0.2), "a fresh service restores full-file absence, also valid for samples")
    commands.withLock { $0.removeAll() }
    try absent(restored, allowExtraction: false, runner: runner)
    try absent(restored, seconds: 0.2, runner: runner)
    try expect(commands.withLock { $0.isEmpty }, "restored absence avoids every extraction command, including passive preparation")
    try expect(RPUService(tools: tools, temp: directory.appendingPathComponent("other-temp")).hasNoRPU(input), "App data shares confirmed absence across Working directories")
    try expect(try FileStamp(input) == original, "negative caching never modifies the source")

    try FileManager.default.setAttributes([.modificationDate: original.modified.addingTimeInterval(10)], ofItemAtPath: input.path)
    try expect(!restored.hasNoRPU(input), "changed file identity invalidates both persisted and memory absence")
    try absent(restored, runner: runner)
    try expect(commands.withLock { $0.contains { $0.message.contains("extract-rpu") } }, "changed source is scanned again")

    let beforeFailure = try FileStamp(input)
    try FileManager.default.setAttributes([.modificationDate: beforeFailure.modified.addingTimeInterval(10)], ofItemAtPath: input.path)
    let failedTemp = directory.appendingPathComponent("failed-temp")
    var config = Configuration(); config.tools["dovi_tool"] = "/usr/bin/false"
    let failing = RPUService(tools: try Tools(configuration: config), temp: failedTemp)
    var failed = false
    do { _ = try failing.extract(input, runner: runner) } catch is ToolFailure { failed = true }
    try expect(failed && !RPUService(tools: tools, temp: failedTemp).hasNoRPU(input), "tool failure is never persisted as absence")
    let cancelled = ToolRunner(); cancelled.cancel()
    var stopped = false
    do { try absent(failing, runner: cancelled) } catch is CancellationError { stopped = true }
    try expect(stopped && !RPUService(tools: tools, temp: failedTemp).hasNoRPU(input), "cancellation does not create a negative result")
    try absent(restored, runner: runner)
    _ = try TemporaryStorage.clean(temp)
    try expect(RPUService(tools: tools, temp: temp).hasNoRPU(input), "Working cleanup preserves independent App data metadata")
    try checkMissingRPUExport(directory, source: input, tools: tools)
    let hdr = directory.appendingPathComponent("Generate HDR10.hevc"), cuts = directory.appendingPathComponent("cuts.txt")
    try FileManager.default.copyItem(at: source, to: hdr)
    try "0\n".write(to: cuts, atomically: true, encoding: .utf8)
    var configuration = Configuration(); configuration.tempDirectory = temp.path
    var options = GenerateOptions(input: hdr, configuration: configuration)
    options.cuts = .file(cuts); options.mastering = .p3_1000; options.fix.l5Mode = .manual
    commands.withLock { $0.removeAll() }
    let prepared = try GeneratePlan(source: hdr, options: options).prepare(service: restored, runner: runner, log: log)
    try expect(prepared.rpu == nil && restored.hasNoRPU(hdr, sampleSeconds: 2) && !restored.hasNoRPU(hdr),
               "Generate can use the negative HDR10 prefix without changing the general extraction cache")
    try expect(commands.withLock { events in
        let extractions = events.filter { $0.message.contains("extract-rpu") }
        return extractions.count == 1 && extractions[0].message.contains("-t 2")
    }, "Prepare does not scan all of an HDR10 Base after the negative prefix")
    print("✓ Full RPU absence persists across services, respects file stamps and samples, and excludes errors/cancellation.")
}

private func checkMissingRPUExport(_ root: URL, source: URL, tools: Tools) throws {
    let movie = root.appendingPathComponent("No DV.mkv"), srt = root.appendingPathComponent("source.srt"), runner = ToolRunner(timeout: 30)
    let subtitles = Data("1\n00:00:00,000 --> 00:00:00,400\n<i>Subtitle</i>\n\n".utf8)
    try subtitles.write(to: srt)
    let timed = root.appendingPathComponent("Timestamped.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", timed.path, "--default-duration", "0:24fps", "=" + source.path, srt.path]), job: "No DV fixture", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", timed.path,
        "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-map", "0:v", "-map", "1:a", "-map", "0:s",
        "-c:v", "copy", "-c:a", "ac3", "-c:s", "srt", "-t", "0.5", movie.path]), job: "No DV fixture", stage: "fixture")
    try checkMetadataCache(root, source: movie, expectedPeakNits: 1000)
    for hevc in [false, true] {
        let directory = root.appendingPathComponent(hevc ? "with-hevc" : "only-srt")
        var config = Configuration(); config.tempDirectory = directory.appendingPathComponent("temp").path
        config.findRPUAtSource = false; config.findRPUInOutput = false
        let asset = try Inspector(tools: tools, temp: directory).inspect(movie, runner: runner)
        var reported = asset
        // A stale DV flag still must not discard successful ffmpeg exports when no RPU exists.
        if hevc, let index = reported.tracks.firstIndex(where: { $0.kind == .video }) { reported.tracks[index].dvProfile = 8 }
        var options = ExportOptions(configuration: config)
        options.kinds = hevc ? [.srt, .hevc, .rpu] : [.srt, .cuts]; options.srtLanguages.all = true
        options.outputDirectory = directory.appendingPathComponent("output")
        let plan = try ExportPlan(input: movie, asset: reported, options: options)
        let service = RPUService(tools: tools, temp: URL(fileURLWithPath: config.tempDirectory), configuration: config)
        let commands = Mutex<[LogEvent]>([])
        let result = try plan.task(tools: tools, service: service).run(runner) { event in if event.level == .command { commands.withLock { $0.append(event) } } }
        let extracted = plan.items.first { $0.kind == .srt }!.output
        try expect(try Data(contentsOf: extracted) == subtitles && result.contains(extracted), "missing RPU preserves the exact successful SRT export")
        try expect(commands.withLock { events in
            events.filter { $0.tool?.contains("ffmpeg") == true && !$0.message.contains("filter_units=pass_types=62") }.count == 1
        }, "missing RPU never repeats the full source read for successful tracks or HEVC")
        try expect(!result.contains { ["bin", "txt"].contains($0.pathExtension) }, "absent RPU and cuts never become published outputs")
        if hevc {
            let exported = plan.items.first { $0.kind == .hevc }!.output
            let reference = directory.appendingPathComponent("reference.hevc")
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", reference.path]), job: "HEVC reference", stage: "reference")
            try expect(try FileChecksum.sha256(exported) == FileChecksum.sha256(reference), "retained HEVC is identical to a normal independent demux")
        }
        let stamps = try result.map(FileStamp.init)
        commands.withLock { $0.removeAll() }
        let resumed = RPUService(tools: tools, temp: URL(fileURLWithPath: config.tempDirectory), configuration: config)
        _ = try plan.task(tools: tools, service: resumed).run(runner) { event in if event.level == .command { commands.withLock { $0.append(event) } } }
        try expect(try result.map(FileStamp.init) == stamps && !commands.withLock { $0.contains { $0.tool?.contains("ffmpeg") == true } },
                   "a fresh service resumes partial no-RPU exports without rereading the film or rewriting valid outputs")
    }
}
