import Foundation
import Synchronization
import DoviRemuxerCore

func checkL5HDR(_ root: URL) throws {
    var configuration = Configuration()
    try expect(configuration.l5HDRLuminance && configuration.l5HDRThreshold == 3.6 && configuration.l5ToneMap == .reinhard
               && configuration.l5StableRefinement && configuration.l5SubBlackRefinement && configuration.l5ProtectBrightDetails
               && configuration.l5Settings == L5DetectionSettings(samples: 5),
               "Application and processing defaults use source luminance at threshold 3.6 and Reinhard previews")
    let partial = root.appendingPathComponent("l5-partial.json")
    try """
    {
      "l5_sample_count": 9,
      "tools": {"ffmpeg": "/custom/ffmpeg"},
      "hybrid": {"fix": {"detection": {
        "samples": 5,
        "threshold": 1,
        "pixelTolerance": 0.3,
        "hdrLuminance": false,
        "hdrThreshold": 3.0,
        "toneMap": "hable"
      }}}
    }
    """.write(to: partial, atomically: true, encoding: .utf8)
    let restored = try Configuration.load(from: partial)
    try expect(restored.tools["ffmpeg"] == "/custom/ffmpeg" && restored.l5SampleCount == 9
               && restored.hybrid.fix.detection == L5DetectionSettings(samples: 5, threshold: 1, pixelTolerance: 0.3,
                   hdrLuminance: false, hdrThreshold: 3.0, edgeRefinement: 2, edgeThreshold: 10, toneMap: .hable),
               "Missing new L5 options use defaults without losing saved tool paths or other detector choices")
    try #"{"hybrid":{"fix":{"detection":{"edgeRefinement":3}}}}"#.write(to: partial, atomically: true, encoding: .utf8)
    do { _ = try Configuration.load(from: partial); throw NSError(domain: "Invalid stored L5 refinement accepted", code: 1) }
    catch is DoviRemuxerError { }
    configuration.l5HDRLuminance = false; configuration.l5HDRThreshold = 4.2; configuration.l5ToneMap = .hable
    configuration.l5SampleCount = 7; configuration.l5BlackThreshold = 9; configuration.l5PixelTolerance = 0.3
    configuration.l5EdgeRefinement = 1; configuration.l5EdgeThreshold = 17
    configuration.l5SubBlackRefinement = false; configuration.l5StableRefinement = false
    configuration.l5ProtectBrightDetails = false; configuration.l5BrightRun = 24; configuration.l5BrightThreshold = 7
    let file = root.appendingPathComponent("l5-hdr.json")
    try configuration.save(to: file)
    let loaded = try Configuration.load(from: file)
    let hybrid = HybridOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded)
    let generate = GenerateOptions(input: root.appendingPathComponent("source.mkv"), configuration: loaded)
    try expect(loaded.l5Settings == configuration.l5Settings && hybrid.fix.detection == loaded.l5Settings
               && generate.fix.detection == loaded.l5Settings && generate.analysisL5.detection == loaded.l5Settings,
               "Every global L5 detection setting survives restart and reaches both processing paths")
    let queued = try JSONDecoder().decode(RPUFixOptions.self, from: JSONEncoder().encode(generate.fix))
    try expect(queued.detection == loaded.l5Settings, "Queued processing retains the complete detector settings snapshot")
    for threshold in [-0.1, 9.1, 0.15, .nan, .infinity] {
        var invalid = L5DetectionSettings(); invalid.hdrThreshold = threshold
        do { try invalid.validate(); throw NSError(domain: "Invalid HDR threshold accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    for (limit, percent) in [(-1, 10), (3, 10), (2, 0), (2, 101)] {
        let invalid = L5DetectionSettings(edgeRefinement: limit, edgeThreshold: percent)
        do { try invalid.validate(); throw NSError(domain: "Invalid L5 edge refinement accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    for (run, percent) in [(1, 5), (129, 5), (16, 0), (16, 101)] {
        let invalid = L5DetectionSettings(brightRun: run, brightThreshold: percent)
        do { try invalid.validate(); throw NSError(domain: "Invalid L5 bright-detail protection accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let commands = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    let expected = ActiveArea(top: 8, bottom: 24, left: 12, right: 20)
    // Limited-range content is just above the 3.6 default, below the stricter threshold of 4.
    for (chroma, depth, range, black, content) in [(420, 10, "tv", 64, 77), (444, 12, "tv", 256, 308), (422, 10, "pc", 0, 16)] {
        let source = root.appendingPathComponent("l5-hdr-\(depth)-\(range).mkv")
        let raw = root.appendingPathComponent("l5-hdr-\(depth)-\(range)-raw.mkv")
        let neutral = 1 << (depth - 1)
        let filter = "nullsrc=s=128x96:r=1,format=yuv\(chroma)p\(depth)le,geq=lum='if(between(X,12,107)*between(Y,8,71),\(content),\(black))':cb=\(neutral):cr=\(neutral),setrange=\(range == "pc" ? "full" : "limited")"
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-f", "lavfi", "-i", filter,
            "-frames:v", "1", "-c:v", "ffv1", "-color_range", range, "-color_trc", "smpte2084", "-color_primaries", "bt2020",
            "-colorspace", "bt2020nc", raw.path]), job: "HDR L5", stage: "fixture")
        // FFV1 does not retain transfer/primaries flags; write explicit Matroska color tags.
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", source.path, "--color-transfer-characteristics", "0:16",
            "--color-primaries", "0:9", raw.path]), job: "HDR L5", stage: "fixture")
        let before = commands.withLock { $0.count }
        let frame = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: root, runner: runner, log: log)
        try expect(try frame.video.isHDR && frame.video.colorRange == range && frame.luminance != nil && frame.detectBars() == expected,
                   "Source luminance retains faint HDR detail with \(depth)-bit \(range) levels")
        try expect(commands.withLock { $0.dropFirst(before).filter { $0.tool == "ffmpeg" }.count } == 1,
                   "One FFmpeg invocation captures the preview and source luminance together")
        let second = try CapturedFrame.keyframe(source, seconds: 0, toneMap: .clip, tools: tools, temp: root, runner: runner, log: log)
        try expect(try second.detectBars() == expected, "Changing preview tone mapping does not change HDR source-edge detection")
        let captures = commands.withLock { $0.filter { $0.tool == "ffmpeg" }.count }
        let cached = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: root, runner: runner, log: log)
        try expect(try cached.detectBars() == expected && commands.withLock { $0.filter { $0.tool == "ffmpeg" }.count } == captures,
                   "Reopening a valid paired capture does not launch FFmpeg")
        if depth == 10 && range == "tv" {
            var rgb = L5DetectionSettings(); rgb.hdrLuminance = false
            try expect((try? frame.detectBars(settings: rgb)) == nil,
                       "Disabling HDR source luminance restores RGB detection, including its faint-detail limitation")
            var stricter = L5DetectionSettings(); stricter.hdrThreshold = 4
            do { _ = try frame.detectBars(settings: stricter); throw NSError(domain: "HDR threshold ignored", code: 1) }
            catch is DoviRemuxerError { }
            try FileManager.default.removeItem(at: frame.luminance!)
            try expect(!frame.isCurrent, "A missing luminance file invalidates its paired capture")
            _ = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: root, runner: runner, log: log)
            try expect(commands.withLock { $0.filter { $0.tool == "ffmpeg" }.count } == captures + 1,
                       "An incomplete pair is recreated once, with both outputs")
        }
    }
    let source = root.appendingPathComponent("l5-edge-cache.mkv"), raw = root.appendingPathComponent("l5-edge-cache-raw.mkv")
    let filter = "nullsrc=s=128x96:r=1,format=yuv444p10le,geq=lum='if(between(X,12,107)*between(Y,8,71),if(eq(Y,8),if(lt(X,18),84,64),if(eq(Y,9),92,464)),64)':cb=512:cr=512,setrange=limited"
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-f", "lavfi", "-i", filter,
        "-frames:v", "1", "-c:v", "ffv1", "-color_range", "tv", raw.path]), job: "L5 edge cache", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", source.path, "--color-transfer-characteristics", "0:16",
        "--color-primaries", "0:9", raw.path]), job: "L5 edge cache", stage: "fixture")
    let captured = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: root, runner: runner, log: log)
    let stamp = try FileStamp(captured.image), calls = commands.withLock { $0.count }
    for (limit, percent, subBlack, top) in [(0, 10, true, 8), (1, 10, false, 8), (1, 10, true, 9),
                                          (1, 10, false, 8), (2, 10, true, 10), (2, 3, true, 8), (2, 10, true, 10)] {
        let area = try captured.detectBars(settings: L5DetectionSettings(edgeRefinement: limit, edgeThreshold: percent, subBlackRefinement: subBlack))
        try expect(area == ActiveArea(top: top, bottom: 24, left: 12, right: 20),
                   "Changing refinement limits and thresholds recalculates the same captured source luminance")
    }
    for (protect, run, percent, top) in [(true, 4, 1, 8), (false, 4, 1, 9), (true, 8, 1, 9), (true, 4, 3, 9), (true, 4, 1, 8)] {
        let area = try captured.detectBars(settings: L5DetectionSettings(edgeRefinement: 1,
            protectBrightDetails: protect, brightRun: run, brightThreshold: percent))
        try expect(area.top == top, "Bright-detail switches and thresholds invalidate cached margins without recapturing")
    }
    try expect(try captured.detectBars(settings: L5DetectionSettings(stableRefinement: false)).top == 9,
               "Disabling stable-image refinement recalculates the two-pixel border using only the sub-black rule")
    try expect(try FileStamp(captured.image) == stamp && commands.withLock { $0.count } == calls,
               "Refinement changes reuse captured PNGs without external commands or image rewrites")
    print("PASS: HDR source-luminance detection, range/bit-depth normalization, paired capture cache and settings snapshots")
}
