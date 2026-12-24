import Foundation
import Synchronization
import DoviRemuxerCore

func checkL5Detection(_ root: URL) throws {
    try checkL5BarDetection()
    try checkL5HDR(root)
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let commands = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    try expect(try L5Detection.times(duration: 120, count: 2) == [40, 80], "Two samples use thirds")
    try expect(try L5Detection.times(duration: 120, count: 3) == [30, 60, 90], "Three samples use quarters")
    try expect(try L5Detection.times(duration: 100, count: 4) == [20, 40, 60, 80], "Four samples use fifths")
    try expect(try L5Detection.times(duration: 100, count: 9) == [10,20,30,40,50,60,70,80,90], "Nine samples exclude movie edges")
    let maximumTimes = try L5Detection.times(duration: 130, count: 12)
    try expect(maximumTimes.count == 12 && maximumTimes.first == 10 && maximumTimes.last == 120,
               "Twelve samples span the movie without including its edges")
    for (duration, count) in [(0.0, 3), (Double.nan, 3), (Double.infinity, 3), (120, 1), (120, 13)] {
        do { _ = try L5Detection.times(duration: duration, count: count); throw NSError(domain: "Invalid L5 sampling accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    let configURL = root.appendingPathComponent("l5.json")
    try expect(Configuration().l5SampleCount == 5, "L5 starts with five samples")
    try expect(Configuration().l5BlackThreshold == 2, "L5 starts with a black threshold of two")
    try "{}".write(to: configURL, atomically: true, encoding: .utf8)
    try expect(try Configuration.load(from: configURL).l5BlackThreshold == 2
               && JSONDecoder().decode(RPUFixOptions.self, from: Data("{}".utf8)).detection.threshold == 2,
               "Omitted thresholds use two for application settings and RPU fixes")
    for threshold in [0, 2, 6, 9] {
        var config = Configuration(); config.l5BlackThreshold = threshold
        try config.save(to: configURL)
        let loaded = try Configuration.load(from: configURL)
        try expect(loaded.l5BlackThreshold == threshold, "L5 black threshold persists, including both endpoints")
        let options = GenerateOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded)
        try expect(options.fix.detection.threshold == threshold && options.analysisL5.detection.threshold == threshold
                   && HybridOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded).fix.detection.threshold == threshold,
                   "Hybrid and Generate use the global threshold for output and analysis L5")
    }
    for threshold in [-1, 10] {
        try #"{"l5_black_threshold":\#(threshold)}"#.write(to: configURL, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: configURL); throw NSError(domain: "Invalid L5 threshold accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    try expect(Configuration().l5PixelTolerance == 0.5
               && JSONDecoder().decode(RPUFixOptions.self, from: Data("{}".utf8)).detection.pixelTolerance == 0.5,
               "Application settings and RPU fixes default to 0.5% pixel tolerance")
    for step in [0, 3, 10] {
        let tolerance = Double(step) / 10
        var config = Configuration(); config.l5PixelTolerance = tolerance
        try config.save(to: configURL)
        let loaded = try Configuration.load(from: configURL)
        let options = GenerateOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded)
        let hybrid = HybridOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded)
        let restored = try JSONDecoder().decode(RPUFixOptions.self, from: JSONEncoder().encode(hybrid.fix))
        try expect(loaded.l5PixelTolerance == tolerance && options.fix.detection.pixelTolerance == tolerance
                   && options.analysisL5.detection.pixelTolerance == tolerance && restored.detection.pixelTolerance == tolerance,
                   "A 0.1% tolerance step persists and reaches Hybrid and both Generate L5 stages")
    }
    for tolerance in [-0.1, 1.1, 0.15] {
        try #"{"l5_pixel_tolerance":\#(tolerance)}"#.write(to: configURL, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: configURL); throw NSError(domain: "Invalid L5 tolerance accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    for count in [2, 7, 12] {
        var config = Configuration(); config.l5SampleCount = count
        try config.save(to: configURL)
        try expect(try Configuration.load(from: configURL).l5SampleCount == count, "L5 sample count persists in JSON")
    }
    var zoomConfig = Configuration(); zoomConfig.l5Preview.fullZoom = 256
    try zoomConfig.save(to: configURL)
    try expect(try Configuration.load(from: configURL).l5Preview.fullZoom == 256,
               "The larger Full zoom range persists in app settings")
    for zoom in [0.0, 257.0, .nan, .infinity] {
        zoomConfig.l5Preview.fullZoom = zoom
        do { try zoomConfig.save(to: configURL); throw NSError(domain: "Invalid Full zoom accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    zoomConfig = Configuration()
    for zoom in [4.0, 32.0] {
        zoomConfig.l5Preview.cornerZoom = zoom
        try zoomConfig.save(to: configURL)
        try expect(try Configuration.load(from: configURL).l5Preview.cornerZoom == zoom,
                   "Both endpoints of the useful corner zoom range survive restart")
    }
    for zoom in [1.0, 3.9, 32.1] {
        zoomConfig.l5Preview.cornerZoom = zoom
        do { try zoomConfig.save(to: configURL); throw NSError(domain: "Invalid corner zoom accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    for count in [1, 13] {
        try #"{"l5_sample_count":\#(count)}"#.write(to: configURL, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: configURL); throw NSError(domain: "Invalid L5 config accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    func fixture(_ name: String, extra: String = "", seconds: String = "4") throws -> URL {
        let url = root.appendingPathComponent(name + ".mkv")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-f", "lavfi", "-i", "color=white:size=96x64:rate=5",
            "-vf", "pad=128:96:12:8:black" + extra, "-t", seconds, "-c:v", "libx264", "-crf", "0", "-preset", "ultrafast", "-g", "5",
            "-keyint_min", "5", "-sc_threshold", "0", url.path]), job: "L5", stage: "fixture")
        return url
    }
    let source = try fixture("l5-static")
    let expected = ActiveArea(top: 8, bottom: 24, left: 12, right: 20)
    let result = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
    try expect(result.status == .consistent && result.consensus == expected && result.validCount == 3,
               "Independent keyframes agree on exact full-resolution margins")
    try expect(result.samples.map(\.requestedSeconds) == [1,2,3] && result.samples.compactMap { $0.frame?.seconds } == [1,2,3],
               "Sampling follows video duration and records the actual decoded keyframe time")
    let captures = commands.withLock { $0.filter { $0.tool == "ffmpeg" } }
    try expect(captures.count == 3 && !commands.withLock { $0.contains { $0.message.contains("count_frames") || $0.message.contains("count_packets") } },
               "Sampling seeks directly without an extra frame-count pass")
    let frameLog = Mutex<[LogEvent]>([])
    let frame = try CapturedFrame.keyframe(source, seconds: 0, toneMap: .none, tools: tools, temp: root, runner: runner) { event in frameLog.withLock { $0.append(event) } }
    let detailed = frameLog.withLock { $0 }, compact = detailed.filter(FFmpegLogOutput.compact.includes)
    try expect(frame.seconds == 0 && detailed.contains { $0.message.contains("showinfo") && $0.message.contains("pts_time:") },
               "L5 still reads the actual keyframe time from detailed FFmpeg output")
    try expect(!compact.contains { $0.message.contains("showinfo") || $0.message.contains("Input #0") || $0.message.contains("Stream #") },
               "Compact hides real L5 timing diagnostics and stream listings")
    try expect(compact.filter { $0.level == .tool && $0.tool == "ffmpeg" }.isEmpty,
               "A successful single-frame capture has no meaningless FFmpeg progress or metadata continuations")
    try expect(compact.contains { $0.level == .stage && $0.message == "Capturing frame ~0…" }
               && compact.contains { $0.level == .success && $0.message == "Captured frame ~0" }
               && !compact.contains { $0.stage == "L5 frame" && ["Starting stage.", "Stage completed and saved."].contains($0.message) },
               "L5 capture logs identify the requested and actual frame instead of generic stage messages")
    _ = try frame.detectBars(log: { event in frameLog.withLock { $0.append(event) } })
    let reused = try CapturedFrame.keyframe(source, seconds: 0, toneMap: .none, tools: tools, temp: root, runner: runner) { event in frameLog.withLock { $0.append(event) } }
    _ = try reused.detectBars(log: { event in frameLog.withLock { $0.append(event) } })
    try expect(frameLog.withLock { events in
        events.contains { $0.level == .reused && $0.message == "Using cached frame ~0" }
        && events.contains { $0.level == .reused && $0.message == "L5 for frame ~0 · T 8 · B 24 · L 12 · R 20" }
    }, "Capture and detection reuse are explicit and preserve the actual frame margins in the log")
    commands.withLock { $0.removeAll() }
    _ = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
    try expect(commands.withLock { $0.isEmpty }, "Repeated L5 detection reuses frames and cached metadata")
    let otherDirectory = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools,
        temp: root.appendingPathComponent("independent-working"), runner: runner, log: log)
    try expect(otherDirectory.samples[0].frame?.image == result.samples[0].frame?.image && commands.withLock { $0.isEmpty },
               "A completed per-source detection is shared across workspaces with independent working directories")
    let cachedImage = result.samples[0].frame!.image
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cachedImage.path)
    do {
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cachedImage.path) }
        let cached = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
        try expect(cached.consensus == expected && result.samples[0].frame!.detectBars() == expected,
                   "Repeated Detect and Capture reuse derived L5 without reading image pixels again")
    }
    try FileManager.default.removeItem(at: cachedImage)
    let restored = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
    let recaptures = commands.withLock { $0.filter { $0.tool == "ffmpeg" }.count }
    try expect(recaptures == 1 && restored.consensus == expected, "Removing a cached image recaptures only that L5 sample")
    let seekSource = try fixture("l5-seek-cache")
    let seekFrame = try CapturedFrame.keyframe(seekSource, seconds: 1.3, toneMap: .none, tools: tools, temp: root, runner: runner)
    let displayedTime = Double(Int((seekFrame.seconds * seekFrame.video.fps).rounded())) / seekFrame.video.fps
    commands.withLock { $0.removeAll() }
    let recaptured = try CapturedFrame.keyframe(seekSource, seconds: displayedTime, toneMap: .none, tools: tools, temp: root, runner: runner, log: log)
    try expect(seekFrame.seconds != 1.3 && recaptured.image == seekFrame.image && commands.withLock { $0.isEmpty },
               "Capture at the displayed keyframe reuses the image requested at a different seek time")
    let resized = try L5Detection.detect(source, settings: .init(samples: 2, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(resized.samples.count == 2, "A different sample count gets its own detection result")
    let maximum = try L5Detection.detect(source, settings: .init(samples: 12, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(maximum.samples.count == 12 && maximum.status == .inconclusive,
               "Automatic detection accepts twelve samples and still flags repeated keyframes in a short movie")
    let variable = try fixture("l5-variable", extra: ",drawbox=x=0:y=0:w=iw:h=16:color=black:t=fill:enable='gte(t,2)'")
    let different = try L5Detection.detect(variable, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(different.status == .different && different.consensus == nil && different.samples.compactMap { $0.area?.top } == [8,16,16],
               "Different valid margins require review instead of choosing a majority")
    try expect(different.majorityArea?.top == 16, "Two matching margins outvote the third while consensus still requires review")
    let beforeReplacement = try L5Detection.detect(seekSource, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(beforeReplacement.consensus == expected, "The original source has a cached constant L5 result")
    try FileManager.default.removeItem(at: seekSource)
    try FileManager.default.copyItem(at: variable, to: seekSource)
    let replaced = try L5Detection.detect(seekSource, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(replaced.samples.compactMap { $0.area?.top } == [8, 16, 16], "Replacing a source invalidates its cached frames and L5 result")
    var voting = L5Detection(video: result.video, samples: [result.samples[0], result.samples[1], different.samples[2],
        L5Sample(requestedSeconds: 0, frame: nil, area: nil), L5Sample(requestedSeconds: 0, frame: nil, area: nil)])
    try expect(voting.majorityArea == nil, "Two of five samples do not form a majority, even when two samples failed")
    voting.samples.removeLast(2)
    try expect(voting.majorityArea == expected, "Two of three distinct samples form a usable majority")
    voting.samples = Array(voting.samples.suffix(2))
    try expect(voting.majorityArea == nil, "A tie has no usable majority")
    let dark = try fixture("l5-dark", extra: ",drawbox=x=0:y=0:w=iw:h=ih:color=black:t=fill:enable='between(t,1.9,2.1)'")
    var unresolved = try L5Detection.detect(dark, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(unresolved.status == .inconclusive && unresolved.validCount == 2 && unresolved.samples[1].frame != nil
               && unresolved.issue(at: 1)?.contains("dark") == true, "Dark frames remain available for visual review and do not confirm consensus")
    try expect(unresolved.majorityArea == expected, "Two agreeing samples out of three remain usable when the third is dark")
    let replacement = try CapturedFrame.keyframe(dark, seconds: 0, toneMap: .none, tools: tools, temp: root, runner: runner)
    unresolved.samples[1] = L5Sample(requestedSeconds: 0, frame: replacement, area: try replacement.detectBars())
    try expect(unresolved.status == .consistent && unresolved.consensus == expected, "Replacing just the inconclusive sample resolves consensus")
    unresolved.samples[1] = result.samples[0]
    try expect(unresolved.status == .inconclusive && unresolved.issue(at: 1)?.contains("Duplicate keyframe") == true,
               "Repeated keyframes cannot provide independent confirmation")
    let short = try fixture("l5-short", seconds: "0.4")
    let repeated = try L5Detection.detect(short, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    try expect(repeated.status == .inconclusive && repeated.validCount == 1, "A short movie with one keyframe cannot pass three-frame validation")
    try expect(repeated.majorityArea == nil, "Repeated images cannot create a majority")
    try checkL5Threshold(root, tools: tools, runner: runner)
    try checkL5PixelTolerance(root, tools: tools, runner: runner)
    let cancelled = ToolRunner(); cancelled.cancel()
    do { _ = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: cancelled); throw NSError(domain: "L5 cancellation ignored", code: 1) }
    catch is CancellationError { }
    let finalDark = try fixture("l5-final-dark", extra: ",drawbox=x=0:y=0:w=iw:h=ih:color=black:t=fill:enable='gte(t,2.9)'")
    let finalCancellation = ToolRunner(timeout: 30)
    do {
        _ = try L5Detection.detect(finalDark, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: finalCancellation) { event in
            if event.stage == "L5", event.level == .warning { finalCancellation.cancel() }
        }
        throw NSError(domain: "Final L5 sample cancellation ignored", code: 1)
    } catch is CancellationError { }
    do { _ = try L5Detection.detect(root.appendingPathComponent("video.hevc"), settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner); throw NSError(domain: "Raw HEVC sampling accepted", code: 1) }
    catch let error as DoviRemuxerError { try expect(error.localizedDescription.contains("no index"), "Raw HEVC cannot trigger a full movie scan") }
    try checkFramePublication(root, source: source, tools: tools, runner: runner)
    print("✓ L5 time sampling, exact margins, dark/variable/repeated frames, replacement, cache, cancellation and settings passed.")
}

private func checkL5Threshold(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    let source = root.appendingPathComponent("l5-dark-edges.mkv")
    let filter = "color=black:size=128x96:rate=5,format=rgb24,drawbox=x=12:y=8:w=96:h=64:color=white:t=fill,"
        + "drawbox=x=12:y=8:w=96:h=4:color=0x010101:t=fill,drawbox=x=12:y=12:w=96:h=4:color=0x060606:t=fill,"
        + "drawbox=x=12:y=16:w=96:h=4:color=0x090909:t=fill"
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-f", "lavfi", "-i", filter,
        "-t", "4", "-c:v", "libx264rgb", "-crf", "0", "-preset", "ultrafast", "-g", "5", "-keyint_min", "5", "-sc_threshold", "0",
        "-color_primaries", "bt709", "-color_trc", "bt709", source.path]),
        job: "L5", stage: "fixture")
    let initial = try L5Detection.detect(source, settings: .init(samples: 3, toneMap: .none), tools: tools, temp: root, runner: runner)
    let stamps = try initial.samples.compactMap { try $0.frame.map { try FileStamp($0.image) } }
    let expected = ActiveArea(top: 12, bottom: 24, left: 12, right: 20)
    try expect(initial.consensus == expected && initial.samples[0].frame!.detectBars() == expected,
               "Default two ignores RGB 1,1,1 noise while preserving BT.709 RGB 6,6,6 content in automatic and single-frame detection")
    let commands = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    for (threshold, top) in [(0, 8), (2, 12), (9, 20), (6, 16)] {
        let result = try L5Detection.detect(source, settings: .init(samples: 3, threshold: threshold, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
        try expect(result.consensus == ActiveArea(top: top, bottom: 24, left: 12, right: 20),
                   "Changing the threshold recomputes dark edges; zero preserves every nonzero pixel")
        try expect(try result.samples.compactMap { try $0.frame.map { try FileStamp($0.image) } } == stamps,
                   "Changing the threshold preserves the captured PNG files")
    }
    try expect(commands.withLock { $0.isEmpty }, "Threshold changes reuse PNG and video metadata without any external tool")
    for threshold in [-1, 10] {
        do {
            _ = try L5Detection.detect(source, settings: .init(samples: 3, threshold: threshold, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
            throw NSError(domain: "Invalid runtime L5 threshold accepted", code: 1)
        } catch is DoviRemuxerError { }
    }
    for (prefix, expected) in [(true, "L5: Top + Bottom must be < 96"), (false, "Top + Bottom must be < 96")] {
        do { try ActiveArea(top: 48, bottom: 48).validate(width: 128, height: 96, includeL5Prefix: prefix); throw NSError(domain: "Invalid L5 area accepted", code: 1) }
        catch let error as DoviRemuxerError { try expect(error.message == expected, "L5-only previews omit the redundant prefix while other contexts retain it") }
    }
}

private func checkL5PixelTolerance(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    let source = root.appendingPathComponent("l5-speckled-bars.mkv")
    let filter = "color=black:size=1000x1000:rate=1,format=rgb24,drawbox=x=10:y=10:w=980:h=980:color=white:t=fill,"
        + "drawbox=x=300:y=9:w=5:h=1:color=white:t=fill,drawbox=x=300:y=990:w=9:h=1:color=white:t=fill,"
        + "drawbox=x=9:y=300:w=1:h=4:color=white:t=fill,drawbox=x=990:y=300:w=1:h=9:color=white:t=fill,"
        + "drawbox=x=300:y=8:w=1:h=1:color=white:t=fill,drawbox=x=300:y=991:w=1:h=1:color=white:t=fill,"
        + "drawbox=x=8:y=310:w=1:h=1:color=white:t=fill,drawbox=x=991:y=310:w=1:h=1:color=white:t=fill"
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-f", "lavfi", "-i", filter,
        "-t", "4", "-c:v", "libx264rgb", "-crf", "0", "-preset", "ultrafast", "-g", "1", source.path]), job: "L5", stage: "fixture")
    let initial = try L5Detection.detect(source, settings: .init(samples: 3, edgeRefinement: 0, toneMap: .none), tools: tools, temp: root, runner: runner)
    let expected = ActiveArea(top: 10, bottom: 9, left: 10, right: 9)
    try expect(initial.consensus == expected && initial.samples[0].frame!.detectBars(settings: .init(edgeRefinement: 0)) == expected,
               "Default 0.5% ignores isolated edge noise and retains features above the row and column limits")
    try expect(try initial.samples[0].frame!.detectBars() == ActiveArea(top: 10, bottom: 10, left: 10, right: 10),
               "Edge refinement can additionally remove weak sparse edge lines before a stable bright interior")
    let stamps = try initial.samples.map { try FileStamp($0.frame!.image) }
    let commands = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    for (tolerance, area) in [(0.0, ActiveArea(top: 8, bottom: 8, left: 8, right: 8)),
                              (0.4, ActiveArea(top: 9, bottom: 9, left: 9, right: 9)),
                              (0.9, ActiveArea(top: 10, bottom: 10, left: 10, right: 9)),
                              (1.0, ActiveArea(top: 10, bottom: 10, left: 10, right: 10)),
                              (0.5, expected)] {
        let result = try L5Detection.detect(source, settings: .init(samples: 3, pixelTolerance: tolerance, edgeRefinement: 0, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
        try expect(result.consensus == area && result.samples[0].frame!.detectBars(settings: .init(pixelTolerance: tolerance, edgeRefinement: 0)) == area,
                   "Tolerance changes recompute automatic and single-frame results, including strict zero and both axes")
        try expect(try result.samples.map { try FileStamp($0.frame!.image) } == stamps, "Tolerance changes leave captured PNGs unchanged")
    }
    for tolerance in [-0.1, 1.1, 0.15, .nan, .infinity] {
        do {
            _ = try L5Detection.detect(source, settings: .init(samples: 3, pixelTolerance: tolerance, edgeRefinement: 0, toneMap: .none), tools: tools, temp: root, runner: runner, log: log)
            throw NSError(domain: "Invalid runtime L5 tolerance accepted", code: 1)
        } catch is DoviRemuxerError { }
        do {
            _ = try initial.samples[0].frame!.detectBars(settings: .init(pixelTolerance: tolerance, edgeRefinement: 0))
            throw NSError(domain: "Invalid single-frame L5 tolerance accepted", code: 1)
        } catch is DoviRemuxerError { }
        var options = RPUFixOptions(); options.detection.pixelTolerance = tolerance
        do { try options.validate(); throw NSError(domain: "Invalid RPU fix tolerance accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    try expect(commands.withLock { $0.isEmpty }, "Tolerance changes and validation reuse PNGs and metadata without running external tools")
}
