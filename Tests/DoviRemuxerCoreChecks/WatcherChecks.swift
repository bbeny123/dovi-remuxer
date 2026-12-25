import Foundation
import DoviRemuxerCore
import Synchronization

/// dovi_tool stops reading early here, which breaks FFmpeg's pipe. That still means there is no RPU.
func checkHDR10Sample(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), source = root.appendingPathComponent("HDR10 slices.mkv")
    _ = try ToolRunner(timeout: 60).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=24:duration=3",
        "-vf", "noise=alls=30:allf=t", "-c:v", "libx265", "-preset", "ultrafast", "-b:v", "20M", "-pix_fmt", "yuv420p10le",
        "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:keyint=24:slices=4:aud=1:log-level=error", source.path]),
        job: "fixture", stage: "fixture")
    let sample = root.appendingPathComponent("HDR10.bin")
    do {
        _ = try ToolRunner(timeout: 20).pipeline([
            ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-t", "2", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
            ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", sample.path, "-"], allowedExitCodes: [0, 1])
        ], job: "fixture", stage: "fixture")
        print("SKIP: dovi_tool read the whole HDR10 sample, so its early stop was not checked")
    } catch is ToolFailure {}
    let asset = try Inspector(tools: tools, temp: root).inspect(source, sampleDV: true, runner: ToolRunner(timeout: 20))
    try expect(asset.tracks[0].dvProfile == nil, "HDR10 without DV passes the profile sample")
    var options = WatcherOptions(); options.sample = 2
    let result = try Watcher.probe(source, options: options, tools: tools, runner: ToolRunner(timeout: 20))
    try expect(result.complete && result.summary == nil && result.videoFrames > 0, "Watcher reports No RPU for HDR10 without DV")
    print("✓ HDR10 without an RPU passes the DV sample and Watcher.")
}

func checkSDRWatcher(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), source = root.appendingPathComponent("SDR.mkv")
    _ = try ToolRunner(timeout: 20).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5:duration=1",
        "-c:v", "libx264", source.path]), job: "fixture", stage: "fixture")
    let result = try Watcher.probe(source, options: WatcherOptions(), tools: tools, runner: ToolRunner(timeout: 5))
    try expect(result.complete && result.summary == nil && result.videoFrames == 0, "SDR finishes as No DV without a video sample")
}

func checkWatcher(_ root: URL, source: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    func mixedSummary(_ modern: Int) throws -> RPUSummary {
        try RPUSummary(text: "Frames: 8\nProfile: 8\nDM version: 1 + 2 (CM 2.9 and 4.0)\nv2.9 count: 8\nv4.0 count: \(modern)")
    }
    let pureLegacy = try CMStatistics(summary: RPUSummary(text: "Frames: 8\nProfile: 8\nDM version: 1 (CM v2.9)"))
    let pureModern = try CMStatistics(summary: RPUSummary(text: "Frames: 8\nProfile: 8\nDM version: 2 (CM v4.0)"))
    let two = try CMStatistics(summary: mixedSummary(2)), three = try CMStatistics(summary: mixedSummary(3))
    try expect(pureLegacy.label(threshold: 0) == "CM 2.9" && pureModern.label(threshold: 100) == "CM 4.0",
               "Pure CM versions remain unchanged regardless of the mixed-sample threshold")
    try expect(two.cm29 == 6 && two.cm40 == 2 && two.frames == 8 && two.label(threshold: 2) == "CM 2.9"
               && two.label(threshold: 1) == "Mixed" && three.label(threshold: 2) == "Mixed" && three.label(threshold: 3) == "CM 2.9",
               "Mixed summaries exclude CM4 from the compatibility CM2.9 count and use an inclusive threshold")
    for metadata in ["DM version: 1 + 2 (CM 2.9 and 4.0)", "v4.0 count: invalid", "v4.0 count: -1", "v4.0 count: 9", "DM version: unknown"] {
        if case .success = Result(catching: { try CMStatistics(summary: RPUSummary(text: "Frames: 8\nProfile: 8\n" + metadata)) }) {
            throw DoviRemuxerError("Invalid CM summary accepted: \(metadata)")
        }
    }
    var configuration = Configuration(); configuration.tempDirectory = root.path; configuration.watcher.cm40Threshold = 3
    configuration.watcher.alwaysIncludeSubfolders = false
    let settings = root.appendingPathComponent("watcher-threshold.json")
    try configuration.save(to: settings)
    let restored = try Configuration.load(from: settings).watcher
    try expect(restored.cm40Threshold == 3 && WatcherOptions().cm40Threshold == 2 && !restored.alwaysIncludeSubfolders,
               "The CM4 threshold and Watcher subfolder override survive JSON settings round trips")
    let partial = root.appendingPathComponent("partial-watcher.json")
    try #"{"watcher":{"interval":5.0}}"#.write(to: partial, atomically: true, encoding: .utf8)
    try expect(try Configuration.load(from: partial).watcher.alwaysIncludeSubfolders,
               "Watcher recursion defaults to enabled when the setting is omitted")
    configuration.watcher.cm40Threshold = -1
    if case .success = Result(catching: { try configuration.save(to: settings) }) { throw DoviRemuxerError("Negative CM4 threshold accepted") }
    try expect(try Configuration.load(from: settings).watcher.cm40Threshold == 3, "Invalid thresholds preserve the saved Watcher settings")
    let summary = try service.summary(rpu, runner: runner), cm = try CMStatistics(summary: summary)
    try expect(cm.cm40 == summary.frames && cm.label(threshold: 2) == "CM 4.0", "actual dovi_tool summary gives CM4 counts")
    let frames = summary.frames
    let intro = try service.edit(rpu, json: JSONSerialization.data(withJSONObject: ["remove": ["2-\(frames - 1)"]]), runner: runner)
    let legacy = try service.edit(rpu, json: Data(#"{"remove_cmv4":true,"remove":["0-1"]}"#.utf8), runner: runner)
    let mixed = root.appendingPathComponent("mixed-cm.bin")
    try (Data(contentsOf: intro) + Data(contentsOf: legacy)).write(to: mixed)
    let mixedCM = try CMStatistics(summary: service.summary(mixed, runner: runner))
    let tail = root.appendingPathComponent("tail-cm.bin")
    try (Data(contentsOf: legacy) + Data(contentsOf: intro)).write(to: tail)
    try expect(mixedCM.cm40 == 2 && mixedCM.cm29 == frames - 2 && mixedCM.label(threshold: 2) == "CM 2.9"
               && CMStatistics(summary: service.summary(tail, runner: runner)) == mixedCM,
               "Real mixed RPU classification depends on CM counts rather than the position of the CM4 frames")
    var options = WatcherOptions(); options.sample = 0.2
    let commands = Mutex<[LogEvent]>([])
    let value = try Watcher.probe(source, options: options, tools: service.tools, runner: ToolRunner(timeout: 5)) { event in
        if event.level == .command { commands.withLock { $0.append(event) } }
    }
    try expect(value.complete && value.summary?.profile == summary.profile && value.cm?.label(threshold: options.cm40Threshold) == "CM 4.0", "bounded pipe reads a complete real DV sample with the original profile")
    try expect(commands.withLock { events in
        events.filter { $0.stage == "Watcher DV" && $0.message.contains(" info -s ") }.count == 1
            && !events.contains { $0.message.contains(" export ") || $0.message.contains(" info -f ") }
    }, "Watcher uses one summary without dumping or inspecting individual RPU frames")
    let plain = root.appendingPathComponent("watcher-no-dv.hevc")
    _ = try runner.run(ToolCommand(service.tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", "0.4", "-c:v", "copy", "-bsf:v", "filter_units=remove_types=62|63", plain.path]), job: "fixture", stage: "fixture")
    let negative = try Watcher.probe(plain, options: options, tools: service.tools, runner: ToolRunner(timeout: 5))
    try expect(negative.complete && negative.summary == nil && negative.cm == nil && negative.videoFrames > 0,
               "a complete non-DV HEVC prefix is a valid sample-scoped negative result")
    options.sample = 1
    let working = try FileManager.default.contentsOfDirectory(atPath: TemporaryStorage.namespace(root).path).sorted()
    if case .success = Result(catching: { try Watcher.probe(plain, options: options, tools: service.tools, runner: ToolRunner(timeout: 5)) }) {
        throw DoviRemuxerError("A shorter non-DV prefix should remain retryable")
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: TemporaryStorage.namespace(root).path).sorted() == working,
               "A failed sample leaves nothing in the working directory")
    let variableRate = root.appendingPathComponent("watcher-vfr.mkv")
    _ = try runner.run(ToolCommand(service.tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=30:duration=8",
        "-vf", "select='gte(t,2)+not(mod(n,3))'", "-fps_mode", "vfr", "-c:v", "libx265",
        "-x265-params", "pools=1:frame-threads=1:log-level=error", variableRate.path]), job: "fixture", stage: "fixture")
    options.sample = 2
    let variableSample = try Watcher.probe(variableRate, options: options, tools: service.tools, runner: ToolRunner(timeout: 5))
    try expect(variableSample.complete && variableSample.cm == nil, "a low frame rate at the start of a VFR video still covers the full two-second sample")
    let rawFilmRate = root.appendingPathComponent("watcher-film-rate.hevc")
    _ = try runner.run(ToolCommand(service.tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=24000/1001:duration=3",
        "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error", rawFilmRate.path]), job: "fixture", stage: "fixture")
    let filmRateSample = try Watcher.probe(rawFilmRate, options: options, tools: service.tools, runner: ToolRunner(timeout: 5))
    try expect(filmRateSample.complete && filmRateSample.cm == nil && filmRateSample.videoFrames >= 48,
               "a complete raw HEVC sample uses the film rate and reports no RPU instead of an incomplete sample")
    options.sample = 9
    if case .success = Result(catching: { try Watcher.probe(variableRate, options: options, tools: service.tools, runner: ToolRunner(timeout: 5)) }) {
        throw DoviRemuxerError("VFR video ending before the requested sample length should remain retryable")
    }
    let snapshot = try FileStamp(plain)
    let report = try Watcher.mediaInfo(for: snapshot, tools: service.tools, runner: runner) { event in
        if event.level == .command, let writer = try? FileHandle(forWritingTo: plain) {
            _ = try? writer.seekToEnd()
            try? writer.write(contentsOf: Data([0]))
            try? writer.close()
        }
    }
    try expect(report.contains("General") && (try FileStamp(plain)).size == snapshot.size + 1,
               "Sample Report reads MediaInfo while the same video grows")
    try Data(contentsOf: plain).write(to: plain, options: .atomic)
    try expect((try? Watcher.mediaInfo(for: snapshot, tools: service.tools, runner: runner)) == nil,
               "Sample Report rejects a replaced source")
    let file = root.appendingPathComponent("preallocated.mkv")
    try Data([1, 2, 3]).write(to: file)
    let old = try FileStamp(file)
    try FileManager.default.setAttributes([.modificationDate: old.modified.addingTimeInterval(2)], ofItemAtPath: file.path)
    let touched = try FileStamp(file)
    try expect(touched != old && Watcher.retains(old, after: touched), "preallocated mtime change retries failures but retains a valid prefix")
    let replacement = root.appendingPathComponent("replacement-watch.mkv")
    try Data([1, 2, 3]).write(to: replacement)
    try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: replacement, to: file)
    try expect(!Watcher.retains(old, after: FileStamp(file)), "atomic replacement invalidates successful watcher metadata")
    print("✓ Watcher summary-only CM counts, configurable threshold, bounded samples and growing/replaced file policy passed.")
}
