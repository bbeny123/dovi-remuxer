import Foundation
import Synchronization
import DoviRemuxerCore

func checkFrameCapture(_ root: URL, source: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: 30)
    let mkv = root.appendingPathComponent("bars.mkv"), ts = root.appendingPathComponent("bars.ts")
    func run(_ args: [String]) throws {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + args), job: "L5 fixture", stage: "fixture")
    }
    try run(["-f", "lavfi", "-i", "color=white:size=96x64:rate=5", "-vf", "pad=128:96:12:8:black", "-t", "4",
             "-c:v", "libx264", "-crf", "0", "-preset", "ultrafast", "-g", "5", "-keyint_min", "5", "-sc_threshold", "0", mkv.path])
    try run(["-i", mkv.path, "-c", "copy", "-output_ts_offset", "10", "-f", "mpegts", ts.path])
    let cropped = root.appendingPathComponent("bars-display-crop.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", cropped.path, "--cropping", "0:8,4,0,0", mkv.path]),
                       job: "L5 fixture", stage: "fixture")
    for input in [mkv, ts, cropped] {
        for seek in [1.3, 3.8] {
            let frame = try CapturedFrame.keyframe(input, seconds: seek, tools: tools, temp: root, runner: runner)
            try expect(frame.seconds >= 0 && frame.seconds <= 3 && abs(frame.seconds.rounded() - frame.seconds) < 0.001,
                       "captured keyframe timestamp is relative to the movie start, including TS offset and EOF fallback")
            try expect(try frame.detectBars() == ActiveArea(top: 8, bottom: 24, left: 12, right: 20), "L5 detection preserves exact pixel coordinates in every corner")
            let stamp = try FileStamp(frame.image)
            try expect(try CapturedFrame.keyframe(input, seconds: seek, tools: tools, temp: root, runner: runner).image == frame.image && FileStamp(frame.image) == stamp,
                       "cached L5 preview does not decode video again")
        }
    }
    let delayedVideo = root.appendingPathComponent("bars-delayed-video.mkv")
    try run(["-itsoffset", "0.4", "-i", mkv.path, "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=4.4",
             "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s16le", delayedVideo.path])
    let first = try CapturedFrame.keyframe(delayedVideo, seconds: 0, tools: tools, temp: root, runner: runner)
    let later = try CapturedFrame.keyframe(delayedVideo, seconds: 1.2, tools: tools, temp: root, runner: runner)
    try expect(first.seconds == 0 && abs(later.seconds - 1) < 0.001,
               "L5 labels frame zero and seeks to the expected keyframe when audio starts before video")
    let hevc = root.appendingPathComponent("bars.hevc")
    try run(["-i", mkv.path, "-c:v", "libx265", "-x265-params", "lossless=1:pools=1:frame-threads=1:log-level=error", "-f", "hevc", hevc.path])
    let raw = try CapturedFrame.keyframe(hevc, seconds: 0, tools: tools, temp: root, runner: runner)
    try expect(try raw.detectBars() == ActiveArea(top: 8, bottom: 24, left: 12, right: 20), "raw HEVC first frame needs no unsupported demuxer seek")
    try checkLongPrivateNames(root, video: hevc, tools: tools, runner: runner)
    let owned = root.appendingPathComponent("frame-cleanup")
    let preview = try CapturedFrame.keyframe(mkv, seconds: 0, tools: tools, temp: owned, runner: runner)
    try expect(preview.image.path.hasPrefix(TemporaryStorage.namespace(owned).path + "/"), "L5 previews share the active source-owned storage")
    _ = try TemporaryStorage.clean(owned, protecting: [mkv])
    try expect(FileManager.default.fileExists(atPath: preview.image.path), "Cleanup protects previews of active inputs")
    let unrelated = owned.appendingPathComponent("keep.txt")
    try Data("unrelated".utf8).write(to: unrelated)
    _ = try TemporaryStorage.clean(owned)
    try expect(!FileManager.default.fileExists(atPath: preview.image.path) && FileManager.default.fileExists(atPath: unrelated.path),
               "Cleanup removes owned L5 checkpoints while preserving unrelated files")
    do {
        _ = try CapturedFrame.keyframe(hevc, seconds: 1, tools: tools, temp: root, runner: runner)
        throw DoviRemuxerError("Raw HEVC should not silently scan a whole movie for L5")
    } catch let error as DoviRemuxerError { try expect(error.localizedDescription.contains("no index"), "raw HEVC explains the missing seek index") }
    do {
        _ = try RPUService(tools: tools, temp: root).extract(mkv, sampleSeconds: 1, runner: runner)
        throw DoviRemuxerError("AVC input should report no HEVC RPU")
    } catch is NoRPUMetadata { }
    let metadataCommands = Mutex<[String]>([])
    let report = try MediaReport.read(source, tools: Tools(configuration: Configuration()), runner: runner) { event in
        if event.level == .command { metadataCommands.withLock { $0.append(event.tool ?? "") } }
    }
    try expect(metadataCommands.withLock { $0 == ["mediainfo"] }, "Structured video and audio metadata use one MediaInfo pass")
    let template = "%HDR_Format%|%Width%|%Height%|%FrameRate%|%MasteringDisplay_ColorPrimaries%|%MasteringDisplay_Luminance%|%MaxCLL%|%MaxFALL%"
    let fields = try runner.run(ToolCommand(tools["mediainfo"], [source.path, "--Inform=Video;" + template]), job: "reference", stage: "MediaInfo fields", capture: true)
    let expected = String(decoding: fields, as: UTF8.self).components(separatedBy: .newlines)[0].replacingOccurrences(of: "cd/m2", with: "nits").components(separatedBy: "|")
    let actual = [report.hdr, report.width.map(String.init) ?? "", report.height.map(String.init) ?? "", report.fps,
                  report.primaries, report.luminance, report.maxCLL, report.maxFALL]
    try expect(actual == expected && !report.losslessAudio.isEmpty, "One-pass JSON reports MediaInfo video fields and lossless audio")
    let full = try MediaReport.fullText(source, tools: tools, runner: runner)
    let direct = try runner.run(ToolCommand(tools["mediainfo"], [source.path]), job: "reference", stage: "MediaInfo", capture: true)
    try expect(full == String(decoding: direct, as: UTF8.self) && full.contains("General") && full.contains("Video"), "full MediaInfo report is exactly mediainfo <file> without extra flags")
    try expect((report.width ?? 0) > 0 && (report.height ?? 0) > 0 && report.hdr.contains("Dolby Vision") && !report.primaries.isEmpty,
               "Required MediaInfo fields are available for the Dolby Vision fixture")
    let hdrFrame = try CapturedFrame.keyframe(source, seconds: 1, tools: tools, temp: root, runner: runner)
    let hdrPNG = try Data(contentsOf: hdrFrame.image)
    try expect(hdrFrame.video.transfer == "smpte2084" && hdrFrame.video.width == report.width && hdrFrame.video.height == report.height && hdrPNG.prefix(8) == Data([137,80,78,71,13,10,26,10]),
               "real HDR preview keeps original pixel dimensions, including ffmpeg builds without zscale")
    try expect(hdrFrame.previewWarning == nil, "real HDR preview uses tone mapping without requiring zscale")
    let hdr = root.appendingPathComponent("hdr-bars.mkv"), rawHDR = root.appendingPathComponent("hdr-bars-raw.mkv")
    // Neutral gray isolates bar geometry from chroma interpolation at colored edges.
    try run(["-f", "lavfi", "-i", "color=0x9a9a9a:size=96x64:rate=5", "-vf", "pad=128:96:12:8:black", "-t", "0.4",
             "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
             "-x265-params", "lossless=1:pools=1:frame-threads=1:log-level=error:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(40000000,1):max-cll=2000,600", rawHDR.path])
    // Explicit container color tags: this x265 build omits PQ/primaries from its lossless bitstream.
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", hdr.path, "--color-transfer-characteristics", "0:16", "--color-primaries", "0:9", rawHDR.path]), job: "HDR fixture", stage: "fixture")
    func pixels(_ image: URL) throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", image.path, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"]), job: "pixels", stage: "reference", capture: true)
    }
    let hdrAsset = try Inspector(tools: tools, temp: root).inspect(hdr, runner: runner)
    let metadataService = RPUService(tools: tools, temp: root)
    _ = try metadataService.mediaReport(hdr, runner: runner)
    let validationRPU = try metadataService.extract(source, sampleSeconds: 2, runner: runner)
    let emptyL6 = try metadataService.edit(validationRPU, json: Data(#"{"level6":{"min_display_mastering_luminance":0,"max_display_mastering_luminance":0,"max_content_light_level":0,"max_frame_average_light_level":0}}"#.utf8), runner: runner)
    var fixes = RPUFixOptions(); fixes.l5Mode = .keep; fixes.firstCut = false; fixes.edgeCuts = false
    let fallbackCommands = Mutex<[LogEvent]>([])
    let fixed = try metadataService.fixed(emptyL6, base: nil, donor: nil, baseVideo: hdr, options: fixes, runner: runner) { event in if event.level == .command { fallbackCommands.withLock { $0.append(event) } } }
    try expect(try metadataService.level6(fixed.rpu, runner: runner).value == L6Metadata(minimum: 1, maximum: 4000, cll: 2000, fall: 600)
               && !fallbackCommands.withLock { $0.contains { $0.tool == "mediainfo" } }, "L6 fallback reuses structured MediaInfo and preserves all four known mastering/content-light values")
    var pngs = Set<Data>()
    for map in HDRToneMap.allCases {
        let frame = try CapturedFrame.keyframe(hdr, seconds: 0, toneMap: map, tools: tools, temp: root, runner: runner)
        try expect(frame.video.isHDR && (map == .none || frame.video.peakNits == 2000), "HDR preview uses MaxCLL when it is at least 1000 nits")
        let filter = map == .none ? "format=rgb24" : "format=gbrpf32le,scale=in_chroma_loc=topleft:out_transfer=linear,tonemap=\(map.rawValue):peak=2:desat=0,scale=out_primaries=bt709:out_transfer=bt709:out_color_matrix=bt709,format=rgb24"
        let expected = root.appendingPathComponent("plugin-\(map.rawValue).png")
        try run(["-i", hdr.path, "-map_metadata", "-1", "-map_chapters", "-1", "-vf", filter, "-frames:v", "1", "-update", "1", expected.path])
        let png = try pixels(frame.image)
        try expect(png == pixels(expected), "\(map.title) pixels match the plugin filter; None preserves the original RGB preview (peak \(String(describing: frame.video.peakNits)))")
        try expect(try frame.detectBars() == ActiveArea(top: 8, bottom: 24, left: 12, right: 20), "\(map.title) preserves pixel-exact L5 boundaries")
        try expect((frame.previewWarning != nil) == (map == .none), "Only a deliberately unprocessed HDR preview warns about colors")
        pngs.insert(png)
        if map == .reinhard || map == .none {
            var options = ExportOptions(configuration: Configuration())
            options.kinds = [.png]; options.pictureTimes = [.seconds(0)]; options.toneMap = map
            options.outputDirectory = root.appendingPathComponent("hdr-export-\(map.rawValue)"); options.tempDirectory = root; options.createSubfolder = false
            let task = try ExportPlan(input: hdr, asset: hdrAsset, options: options).task(tools: tools, service: RPUService(tools: tools, temp: root))
            let output = try task.run(runner, { _ in })[0]
            let expectedExport = root.appendingPathComponent("plugin-export-\(map.rawValue).png")
            let filters = map == .none ? [] : ["-vf", filter]
            try run(["-i", hdr.path, "-map", "0:v:0", "-map_metadata", "-1", "-map_chapters", "-1"] + filters + ["-frames:v", "1", "-update", "1", expectedExport.path])
            try expect(try pixels(output) == pixels(expectedExport), "PNG export honors \(map.title), including the original unprocessed output")
            let stamp = try FileStamp(output)
            _ = try task.run(runner, { _ in })
            try expect(try FileStamp(output) == stamp, "Completed HDR PNG export resumes without rewriting the image")
        }
    }
    try expect(pngs.count > 2, "Changing HDR filters produces different images instead of reusing a stale cached capture")
    print("✓ Keyframe capture/PTS, TS EOF fallback, pixel-exact L5 corners, HDR preview, MediaInfo and non-DV AVC passed.")
}
