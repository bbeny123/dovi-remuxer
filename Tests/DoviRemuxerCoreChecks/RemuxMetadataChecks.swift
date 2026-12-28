import Foundation
import Synchronization
import DoviRemuxerCore

func checkRemuxSampleAudio(_ root: URL) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.path
    let tools = try Tools(configuration: configuration), runner = ToolRunner()
    let inspector = Inspector(tools: tools, temp: root)
    let job = RemuxJob(tools: tools, runner: runner)
    for inputFormat in ["mkv", "ts"] {
        let input = root.appendingPathComponent("Late audio." + inputFormat)
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-itsoffset", "0.5",
            "-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=4", "-f", "lavfi", "-i", "sine=frequency=300:duration=4",
            "-itsoffset", "1.1", "-f", "lavfi", "-i", "sine=frequency=500:duration=2",
            "-itsoffset", "3", "-f", "lavfi", "-i", "sine=frequency=700:duration=1",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a", "-c:v", "libx264",
            "-x264-params", "bframes=0:keyint=24:scenecut=0", "-c:a", "aac",
            "-metadata:s:a:0", "language=pol", "-metadata:s:a:1", "language=eng", "-metadata:s:a:2", "language=jpn",
            input.path]), job: "Sample audio", stage: "Fixture")
        let asset = try inspector.inspect(input, runner: runner)
        var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
        for i in request.tracks.indices {
            let track = request.tracks[i]
            request.tracks[i].selected = track.kind == .video || (track.kind == .audio && track.language != "pol")
        }
        try expect(request.chosen.filter { $0.kind == .audio }.map(\.language) == ["eng", "jpn"],
                   "Both delayed audio tracks are selected for the sample")
        request.options.format = .mp4
        request.options.sampleSeconds = 1
        request.options.filename = "Sample audio " + inputFormat
        let output = try job.run(request).output
        let audio = try inspector.inspect(output, runner: runner).tracks.filter { $0.kind == .audio }
        try expect(audio.map(\.language) == (inputFormat == "mkv" ? [] : ["eng"]),
                   "MP4 keeps only audio which starts inside the sample on the \(inputFormat) timeline")
        let stamp = try FileStamp(output)
        _ = try job.run(request)
        try expect(try FileStamp(output) == stamp, "The MP4 sample with omitted audio can be resumed")
    }

    let first = root.appendingPathComponent("Before jump.ts"), second = root.appendingPathComponent("After jump.ts")
    let input = root.appendingPathComponent("Timestamp jump.ts")
    let video = ["-c:v", "libx264", "-x264-params", "bframes=0:keyint=12:scenecut=0", "-mpegts_flags", "+initial_discontinuity"]
    let segments = [
        ["-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=0.5"] + video + [first.path],
        ["-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=3", "-f", "lavfi", "-i", "sine=duration=3",
         "-c:a", "aac", "-metadata:s:a:0", "language=pol"] + video + ["-output_ts_offset", "30", "-tables_version", "1", second.path]
    ]
    for arguments in segments {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error"] + arguments), job: "Sample audio", stage: "Fixture")
    }
    let source = try Data(contentsOf: first) + Data(contentsOf: second)
    try source.write(to: input)
    let asset = try inspector.inspect(input, runner: runner)
    var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
    request.options.format = .mp4
    request.options.sampleSeconds = 1
    let output = try job.run(request).output
    let packet = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "a:0", "-show_entries",
        "stream=start_time", "-of", "csv=p=0", output.path]), job: "Sample audio", stage: "Probe", capture: true)
    let audioStart = Double(String(decoding: packet, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    try expect(audioStart.map { (0.4...0.6).contains($0) } == true,
               "The MP4 sample retains audio that moves into range after MPEG-TS timestamp correction")
}

func checkTransportVideoChanges(_ root: URL, tools: Tools, runner: ToolRunner, service: RPUService, fixture: URL) throws {
    let folder = root.appendingPathComponent("Changing transport streams")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let run = fixtureRunner(tools, runner)
    func raw(_ name: String, size: String, frames: Int) throws -> URL {
        let output = folder.appendingPathComponent(name + ".hevc")
        _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=\(size):r=60", "-frames:v", String(frames),
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
            "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=12:repeat-headers=1:bframes=0", "-f", "hevc", output.path])
        return output
    }
    let first = try raw("Preface", size: "64x48", frames: 52)
    let second = try raw("Main", size: "96x64", frames: 64)
    let dv = folder.appendingPathComponent("Main DV.hevc")
    let rpu = try service.sync(fixture, baseFrames: 64, shift: 0, runner: runner)
    try service.inject(rpu, into: second, output: dv, source: second, runner: runner)
    let combined = folder.appendingPathComponent("Both.hevc")
    var bytes = try Data(contentsOf: first)
    bytes.append(try Data(contentsOf: dv))
    try bytes.write(to: combined)

    var config = Configuration()
    config.tempDirectory = root.path
    let inspector = Inspector(tools: tools, temp: root)
    for suffix in ["ts", "m2ts"] {
        let source = folder.appendingPathComponent("Changed." + suffix)
        let options = suffix == "m2ts" ? ["-mpegts_m2ts_mode", "1"] : []
        _ = try run("ffmpeg", ["-v", "error", "-r", "60", "-i", combined.path, "-c:v", "copy", "-bsf:v",
            "setts=pts=N/(60*TB):dts=N/(60*TB):duration=1/(60*TB)"] + options + [source.path])
        let asset = try inspector.inspect(source, runner: runner)
        var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
        request.options.format = .mp4
        request.options.outputDirectory = folder
        request.options.filename = "Remux " + suffix
        let output = try RemuxJob(tools: tools, runner: runner, service: service).run(request).output
        let data = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_frames", "-show_streams", "-show_entries",
                                       "frame=width:stream=codec_tag_string:stream_side_data=dv_profile", "-of", "json", output.path])
        let probe = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let frames = (probe?["frames"] as? [[String: Any]] ?? []).compactMap { $0["width"] as? Int }
        let stream = (probe?["streams"] as? [[String: Any]])?.first
        let sides = stream?["side_data_list"] as? [[String: Any]] ?? []
        try expect(stream?["codec_tag_string"] as? String == "hev1" && sides.contains { $0["dv_profile"] as? Int == 8 },
                   "MP4 retains in-band HEVC parameters and restores DV starting beyond frame 48 for \(suffix)")
        try expect(frames == Array(repeating: 64, count: 52) + Array(repeating: 96, count: 64),
                   "MP4 retains the two resolutions in playback order for \(suffix)")
    }
}

func checkRemuxMP4ColorRecord(_ root: URL) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.path
    let tools = try Tools(configuration: configuration), runner = ToolRunner()
    let job = RemuxJob(tools: tools, runner: runner)
    let inspector = Inspector(tools: tools, temp: root)
    var rules = BatchRules(configuration: configuration)
    rules.format = .mp4

    let run = fixtureRunner(tools, runner, allowsWarnings: true)

    let untagged = root.appendingPathComponent("No color fields.hevc")
    let fullRange = root.appendingPathComponent("Full-range bitstream.hevc")
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=0.25",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-x265-params", "pools=1:frame-threads=1:log-level=error:bframes=0",
        untagged.path])
    _ = try run("ffmpeg", ["-v", "error", "-i", untagged.path, "-c:v", "copy", "-bsf:v", "hevc_metadata=video_full_range_flag=1", fullRange.path])

    let cases: [(name: String, input: URL, flags: [String], colors: [String: String])] = [
        ("No color fields", untagged, [], ["color_range": "tv"]),
        ("Partial HDR", untagged, ["--color-range", "0:2", "--color-primaries", "0:9", "--color-transfer-characteristics", "0:16"],
         ["color_range": "pc", "color_primaries": "bt2020", "color_transfer": "smpte2084"]),
        ("Limited range override", fullRange, ["--color-range", "0:1"], ["color_range": "tv"])
    ]
    for (name, input, flags, expected) in cases {
        let mkv = root.appendingPathComponent(name + ".mkv")
        _ = try run("mkvmerge", ["-o", mkv.path, "--default-duration", "0:24fps"] + flags + [input.path])
        let asset = try inspector.inspect(mkv, runner: runner)
        let result = try job.run(rules.request(for: asset, subtitles: [])).output
        let bytes = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                       "stream=color_range,color_space,color_transfer,color_primaries", "-of", "json", result.path])
        let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        try expect((json?["streams"] as? [[String: String]])?.first == expected, "MP4 retains the color signal for \(name)")
        let hasColorRecord = try Data(contentsOf: result).range(of: Data("colr".utf8)) != nil
        try expect(hasColorRecord == !flags.isEmpty, "MP4 writes a color record only when needed for \(name)")
    }
}

func checkRemuxDVCompatibility(_ root: URL, request original: RemuxRequest, tools: Tools, job: RemuxJob) throws {
    let runner = ToolRunner()
    let run = fixtureRunner(tools, runner, allowsWarnings: true)
    func compatibility(_ url: URL) throws -> String {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                       "stream_side_data=dv_profile,dv_bl_signal_compatibility_id", "-of", "csv=p=0", url.path])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let inspector = Inspector(tools: tools, temp: root)
    var request = original
    request.options.outputDirectory = root.appendingPathComponent("Fixed DV compatibility")
    for (name, transfer, color, id) in [("PQ", 16, "smpte2084", 1), ("HLG", 18, "arib-std-b67", 4)] {
        request.options.rpu = original.options.rpu
        request.options.rpu.saveRPU = false
        let hevc = root.appendingPathComponent("\(name) signal.hevc")
        let mkv = root.appendingPathComponent("\(name) signal.mkv")
        let mp4 = root.appendingPathComponent("\(name) signal.mp4")
        let source = root.appendingPathComponent("\(name) container signal.mp4")
        let expected = "8,\(id)"
        _ = try run("ffmpeg", ["-v", "error", "-i", original.asset.url.path, "-map", "0:v:0", "-c:v", "copy", "-bsf:v",
                               "hevc_metadata=colour_primaries=9:transfer_characteristics=\(transfer):matrix_coefficients=9", hevc.path])
        _ = try run("mkvmerge", ["-o", mkv.path, "--default-duration", "0:24fps", hevc.path])
        _ = try run("ffmpeg", ["-v", "error", "-i", mkv.path, "-map", "0:v:0", "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1", mp4.path])
        // Keep the color signal only in the container while retaining the DV record.
        _ = try run("ffmpeg", ["-v", "error", "-i", mp4.path, "-map", "0:v:0", "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1",
                               "-bsf:v", "hevc_metadata=colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2",
                               "-movflags", "+write_colr", source.path])
        try expect(try compatibility(source) == expected, "The fixture explicitly signals Dolby Vision 8.\(id)")
        request.asset = try inspector.inspect(source, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        request.options.format = .mp4
        request.options.filename = source.deletingPathExtension().lastPathComponent
        let result = try job.run(request)
        try expect(try compatibility(result.output) == expected, "Fix RPU preserves the \(name) compatibility identifier in MP4")
        request.options.format = .mkv
        for (input, requiresFilter) in [(source, true), (mp4, false)] {
            request.asset = try inspector.inspect(input, runner: runner)
            request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
            request.options.filename = input.deletingPathExtension().lastPathComponent
            let filtered = Mutex(false)
            let result = try job.run(request) { event in
                if event.level == .command, event.tool == "ffmpeg", event.message.contains("hevc_metadata=") {
                    filtered.withLock { $0 = true }
                }
            }
            try expect(try compatibility(result.output) == expected, "Fix RPU preserves DV 8.\(id) when rebuilding MKV")
            try expect(filtered.withLock { $0 } == requiresFilter, "Fix RPU filters only a bitstream missing the \(name) signal")

            guard name == "HLG" else { continue }
            var config = Configuration()
            config.tempDirectory = root.appendingPathComponent("Hybrid HDR work").path
            let service = RPUService(tools: tools, temp: config.tempURL)
            var hybrid = HybridOptions(input: input, configuration: config)
            hybrid.output = .mkv
            hybrid.useDonorRPU = false
            hybrid.fix.l5Mode = .manual; hybrid.fix.area = ActiveArea(top: 6, bottom: 4)
            hybrid.fix.fixL6 = false
            hybrid.remux.outputDirectory = root.appendingPathComponent("Hybrid HDR outputs")
            func runHybrid(_ options: HybridOptions, log: @escaping LogSink = { _ in }) throws -> URL {
                let plan = try HybridPlan(base: input, asset: request.asset, options: options)
                return try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: log).run()[0]
            }
            let baseFilter = Mutex(false)
            let hybridOutput = try runHybrid(hybrid) { event in
                if event.level == .command, event.stage == "Base HEVC", event.message.contains("hevc_metadata=") {
                    baseFilter.withLock { $0 = true }
                }
            }
            try expect(try compatibility(hybridOutput) == expected, "Hybrid MKV keeps DV 8.\(id) after injection")
            try expect(baseFilter.withLock { $0 } == requiresFilter, "Fresh Hybrid normalizes the HEVC headers in the Base read only when needed")
            if requiresFilter {
                var hevc = hybrid; hevc.output = .hevc
                let working = try runHybrid(hevc)
                let before = try FileStamp(working), injected = Mutex(false)
                hybrid.remux.filename += ".Reused"
                let retry = try runHybrid(hybrid) { event in
                    if event.level == .command, event.message.contains("inject-rpu") { injected.withLock { $0 = true } }
                }
                try expect(try compatibility(retry) == expected && FileStamp(working) == before && !injected.withLock { $0 },
                           "Hybrid preserves DV 8.\(id) when reusing HEVC without its HDR signal and retains the original artifact")
                hybrid.remux.outputDirectory = root.appendingPathComponent("Hybrid HDR borrowed")
                let folder = try HybridPlan(base: input, asset: request.asset, options: hybrid).outputURL().deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let borrowed = folder.appendingPathComponent(input.lastPathComponent + ".Mux.mkv")
                let untagged = root.appendingPathComponent("Untagged Hybrid.hevc")
                _ = try run("ffmpeg", ["-v", "error", "-i", working.path, "-c:v", "copy", "-bsf:v",
                                       "hevc_metadata=colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2", untagged.path])
                _ = try run("mkvmerge", ["-o", borrowed.path, "--default-duration", "0:24fps", untagged.path])
                try expect(try compatibility(borrowed) != expected, "The borrowed MKV has the wrong DV compatibility identifier")
                let muxReused = Mutex(false)
                let corrected = try runHybrid(hybrid) { event in
                    if event.level == .command, event.message.contains(borrowed.path) { muxReused.withLock { $0 = true } }
                }
                try expect(try compatibility(corrected) == expected && muxReused.withLock { $0 },
                           "Hybrid corrects DV 8.\(id) when reusing an MKV without its HDR signal")
            }
        }

        let transport = root.appendingPathComponent("\(name) without container record.ts")
        let unmarked = root.appendingPathComponent("\(name) without DV record.mp4")
        // Transport discards the DV record while keeping the presentation timestamps for B-frames.
        _ = try run("ffmpeg", ["-v", "error", "-i", source.path, "-c:v", "copy", "-f", "mpegts", transport.path])
        _ = try run("ffmpeg", ["-v", "error", "-i", transport.path, "-c:v", "copy", "-tag:v", "hvc1",
                               "-color_primaries", "bt2020", "-color_trc", color, "-colorspace", "bt2020nc",
                               "-movflags", "+write_colr", unmarked.path])
        try expect(try compatibility(unmarked).isEmpty, "The \(name) fixture carries RPU without a DV record")
        request.asset = try inspector.inspect(unmarked, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        for (format, fixes) in [(OutputFormat.mp4, false), (.mp4, true), (.mkv, true)] {
            request.options.format = format
            request.options.rpu.enabled = fixes
            request.options.filename = "\(name) unmarked \(fixes ? "fixed" : "copied")"
            let result = try job.run(request)
            try expect(try compatibility(result.output) == expected,
                       "\(format.rawValue) restores DV 8.\(id) from \(name) color tags with Fix RPU \(fixes)")
        }

        guard name == "HLG" else { continue }
        request.asset = try inspector.inspect(unmarked, sampleDV: true, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        request.options.rpu.enabled = false
        request.options.filename = "\(name) known profile"
        let sampled = Mutex(false)
        let copied = try job.run(request) { event in
            if event.level == .command, event.tool == "dovi_tool" { sampled.withLock { $0 = true } }
        }
        try expect(try compatibility(copied.output) == expected && !sampled.withLock { $0 },
                   "Ordinary MKV remux restores the record of a known DV profile without reading RPU")
    }
}

/// ffprobe rounds this start time up, past the first frame.
func checkRemuxFractionalStart(_ root: URL, request original: RemuxRequest, tools: Tools, job: RemuxJob) throws {
    let runner = ToolRunner(), exact = root.appendingPathComponent("Exact start.mp4"), source = root.appendingPathComponent("Fractional start.mp4")
    // The shift needs a second pass, because MKV timestamps are in milliseconds.
    for (input, output, shift) in [(original.asset.url, exact, []), (exact, source, ["-bsf:v", "setts=pts=PTS+1:dts=DTS"])] {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-c", "copy", "-strict", "-2",
            "-tag:v", "hvc1", "-use_editlist", "0", "-video_track_timescale", "24000"] + shift + [output.path]), job: "Fractional start", stage: "Fixture")
    }
    let probe = try JSONSerialization.jsonObject(with: runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_streams", "-of", "json", source.path]),
                                                                  job: "Fractional start", stage: "Fixture", capture: true)) as? [String: Any]
    let stream = (probe?["streams"] as? [[String: Any]])?.first
    let rounded = (stream?["start_time"] as? String).flatMap(Double.init) ?? 0, start = Double(stream?["start_pts"] as? Int ?? 0) / 24_000
    try expect(rounded > start, "The fixture's reported start is after its first frame: \(rounded) vs \(start)")
    func firstTime(_ url: URL) throws -> Double? {
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_packets",
            "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]), job: "Fractional start", stage: "Fixture", capture: true)
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Double($0) }.min()
    }
    var request = original
    request.asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
    for format in [OutputFormat.mkv, .mp4] {
        request.options.format = format
        request.options.outputDirectory = root.appendingPathComponent("Fractional start \(format.rawValue)")
        let start = try firstTime(job.run(request).output)
        try expect(start.map { abs($0) < 0.05 } == true, "Fix RPU accepts a fractional \(format.rawValue) start: \(String(describing: start))")
    }
}

func checkRemuxNegativeTimestamps(_ root: URL, request original: RemuxRequest, tools: Tools, job: RemuxJob) throws {
    let runner = ToolRunner(), inspector = Inspector(tools: tools, temp: root)
    let full = root.appendingPathComponent("Before preroll trim.mp4"), trimmed = root.appendingPathComponent("After preroll trim.mp4")
    for (input, output, arguments) in [(original.asset.url, full, []), (full, trimmed, ["-ss", "0.210"])] {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error"] + arguments + ["-i", input.path, "-map", "0:v:0",
            "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1", output.path]), job: "DV preroll", stage: "Fixture")
    }
    let pts = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_packets",
        "-show_entries", "packet=pts_time", "-of", "csv=p=0", trimmed.path]), job: "DV preroll", stage: "Fixture", capture: true)
    try expect(String(decoding: pts, as: UTF8.self).hasPrefix("-"), "The trimmed MP4 contains frames with negative PTS")
    var request = original
    request.asset = try inspector.inspect(trimmed, runner: runner)
    request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
    request.options.outputDirectory = root.appendingPathComponent("Negative timestamps")
    for format in [OutputFormat.mkv, .mp4] {
        request.options.format = format
        let planned = try request.plan()
        let injected = Mutex(false)
        let result = Result {
            try job.run(request) { event in
                if event.level == .command, event.tool == "dovi_tool", event.message.contains(" inject-rpu ") {
                    injected.withLock { $0 = true }
                }
            }
        }
        guard case .failure(let error) = result else { throw DoviRemuxerError("Fix RPU accepted negative presentation timestamps") }
        try expect(error.localizedDescription.contains("negative presentation timestamps") && !injected.withLock { $0 }
                   && planned.outputFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                   "\(format.rawValue) reports the negative PTS before injecting RPU or publishing output")
    }
}

func checkRemuxVideoProperties(_ root: URL, request original: RemuxRequest, tools: Tools, job: RemuxJob) throws {
    let runner = ToolRunner(), inspector = Inspector(tools: tools, temp: root)
    let matroska = root.appendingPathComponent("HDR container.mkv")
    let mp4 = root.appendingPathComponent("HDR container.mp4")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", matroska.path, "--display-dimensions", "0:80x48", "--cropping", "0:0,2,0,2",
        "--color-matrix-coefficients", "0:9", "--color-primaries", "0:9", "--color-transfer-characteristics", "0:16", "--color-range", "0:1",
        "--max-content-light", "0:1111", "--max-frame-light", "0:333", "--max-luminance", "0:1000", "--min-luminance", "0:0.005",
        "--chromaticity-coordinates", "0:0.68,0.32,0.265,0.69,0.15,0.06", "--white-color-coordinates", "0:0.3127,0.329",
        "=" + original.asset.url.path], allowedExitCodes: [0, 1]), job: "Remux HDR", stage: "Fixture")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", matroska.path, "-map", "0", "-c", "copy", "-tag:v", "hvc1", mp4.path]),
                       job: "Remux HDR", stage: "Fixture")
    func video(_ url: URL) throws -> [String: Any] {
        let bytes = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_streams", "-of", "json", url.path]),
                                   job: "Remux HDR", stage: "Probe", capture: true)
        let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        guard let stream = (result?["streams"] as? [[String: Any]])?.first else {
            throw NSError(domain: "No video for HDR regression check", code: 1)
        }
        return stream
    }
    for source in [matroska, mp4] {
        var request = original
        request.asset = try inspector.inspect(source, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        request.options.rpu.saveRPU = false
        request.options.outputDirectory = root.appendingPathComponent("HDR " + source.pathExtension)
        let before = try video(source)
        for format in [OutputFormat.mkv, .mp4] {
            request.options.format = format
            let plan = try job.run(request)
            let after = try video(plan.output)
            let fields = ["display_aspect_ratio", "sample_aspect_ratio", "color_range", "color_primaries", "color_transfer", "color_space"]
            try expect(fields.allSatisfy { before[$0] as? String != nil && before[$0] as? String == after[$0] as? String },
                       "\(source.pathExtension) to \(format.rawValue) keeps the original aspect ratios and color signal")
            let data = after["side_data_list"] as? [[String: Any]] ?? []
            try expect(data.contains { $0["max_content"] as? Int == 1111 && $0["max_average"] as? Int == 333 },
                       "Fix RPU keeps the container's MaxCLL and MaxFALL")
            try expect(data.contains { $0["max_luminance"] != nil && $0["red_x"] != nil && $0["white_point_x"] != nil },
                       "Fix RPU keeps mastering display luminance and chromaticity")
            try expect(data.contains { $0["crop_top"] as? Int == 2 && $0["crop_bottom"] as? Int == 2 },
                       "Fix RPU retains container crop")
        }
    }
}

func checkRemuxMetadata(_ root: URL) throws {
    func inspect(_ name: String, hdr: String, profile: String) throws -> MediaAsset {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Input.mkv")
        try Data("fixture".utf8).write(to: input)
        let probe = Data(#"{"streams":[{"index":0,"codec_type":"video","codec_name":"hevc","width":640,"height":360,"r_frame_rate":"24000/1001"}],"format":{"duration":"2"}}"#.utf8)
        let info = try JSONSerialization.data(withJSONObject: ["media": ["track": [["@type": "Video", "HDR_Format": hdr, "HDR_Format_Profile": profile]]]])
        var config = Configuration()
        for (name, data) in [("ffprobe", probe), ("mediainfo", info)] {
            let payload = folder.appendingPathComponent(name + ".json"), tool = folder.appendingPathComponent(name)
            try data.write(to: payload)
            try ("#!/bin/sh\nexec " + ToolCommand(URL(fileURLWithPath: "/bin/cat"), [payload.path]).shellDescription + "\n")
                .write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            config.tools[name] = tool.path
        }
        var asset = try Inspector(tools: Tools(configuration: config), temp: root).inspect(input, runner: ToolRunner())
        asset.tracks[0].selected = true
        return asset
    }
    let hdr = try inspect("hdr10", hdr: "SMPTE ST 2086", profile: "")
    var options = RemuxOptions(input: hdr.url, configuration: Configuration()); options.format = .mp4
    var request = RemuxRequest(asset: hdr, tracks: hdr.tracks, options: options)
    try expect(hdr.tracks[0].dvUncertain && !hdr.tracks[0].dvSignalled && !request.hasDVWarning,
               "Unverified HEVC remains eligible for bounded confirmation, without falsely warning that HDR10 is DV")
    let unknown = try inspect("unknown-dv", hdr: "Dolby Vision / SMPTE ST 2086", profile: "")
    request.asset = unknown; request.tracks = unknown.tracks
    try expect(request.hasDVWarning && unknown.tracks[0].dvProfile == nil, "Positively signalled DV without a profile warns for MP4")
    request.options.format = .mkv
    try expect(!request.hasDVWarning, "An unknown DV profile does not warn for MKV")
    let known = try inspect("known-dv", hdr: "Dolby Vision / SMPTE ST 2086", profile: "dvhe.08.06")
    try expect(known.tracks[0].dvProfile == 8 && known.tracks[0].dvSignalled && !known.tracks[0].dvUncertain,
               "MediaInfo supplies the DV profile when ffprobe lacks it")
    request.asset = known; request.tracks = known.tracks; request.options.format = .auto
    try expect(request.resolvedFormat == .mp4 && !request.hasDVWarning, "Known DV8 uses ordinary automatic container rules")
    request.options.rpu.enabled = true; request.options.rpu.l5 = .constant
    request.options.rpu.area = ActiveArea(top: 180, bottom: 180)
    do { _ = try request.plan(); throw NSError(domain: "Invalid L5 reached processing", code: 1) }
    catch let error as DoviRemuxerError { try expect(error.message == "L5: Top + Bottom must be < 360", "Remux rejects empty L5 against existing selected-video metadata") }
    request.options.rpu.enabled = false
    let seven = try inspect("profile7", hdr: "Dolby Vision", profile: "dvhe.07.06")
    request.asset = seven; request.tracks = seven.tracks; request.options.format = .mp4
    do { _ = try request.plan(); throw NSError(domain: "MP4 accepted Profile 7", code: 1) }
    catch let error as DoviRemuxerError { try expect(error.message == "MP4 unavailable: Dolby Vision Profile 7", "MP4 uses one compact validation prefix") }
    do { try ActiveArea(top: 200, bottom: 200).validate(width: 640, height: 360); throw NSError(domain: "Empty image accepted", code: 1) }
    catch let error as DoviRemuxerError { try expect(error.message == "L5: Top + Bottom must be < 360", "Invalid margins explain the video dimension and remaining image requirement") }
    try ActiveArea(top: 179, bottom: 180, left: 319, right: 320).validate(width: 640, height: 360)
    for area in [ActiveArea(top: 180, bottom: 180), ActiveArea(left: 320, right: 320), ActiveArea(top: Int.max, bottom: Int.max)] {
        do { try area.validate(width: 640, height: 360); throw NSError(domain: "Empty image accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    let ranges = try L5Configuration(data: Data(#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":49},{"id":1,"top":242,"bottom":242,"left":0,"right":324},{"id":2,"top":500,"bottom":500,"left":100,"right":500}],"edits":{"all":0,"10-20":1}}"#.utf8))
    try expect(ranges.rangeDescription == "Top 0–242 · Bottom 0–242 · Left 0 · Right 49–324", "L5 JSON ranges include only referenced presets")
    print("✓ Remux metadata: DV signalling/profile fallback, MP4 validation, L5 ranges and empty-image errors.")
}
