import Foundation
import DoviRemuxerCore
import Synchronization

/// A movie cut at an open GOP begins with frames shown before its first keyframe, which cannot be decoded.
func checkOpenGOPCut(_ root: URL) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("work").path
    let tools = try Tools(configuration: configuration), runner = ToolRunner(timeout: 120)
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    let inspector = Inspector(tools: tools, temp: configuration.tempURL), job = RemuxJob(tools: tools, runner: runner, service: service)
    let raw = root.appendingPathComponent("Raw.hevc"), dv = root.appendingPathComponent("DV.hevc"), audio = root.appendingPathComponent("Audio.ac3")
    let whole = root.appendingPathComponent("Whole.mkv"), cut = root.appendingPathComponent("Cut.mkv"), extracted = root.appendingPathComponent("Cut.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=128x72:r=24:d=4", "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
        "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-x265-params",
        "pools=1:frame-threads=1:log-level=error:keyint=24:min-keyint=24:scenecut=0:open-gop=1:bframes=4:b-adapt=0", raw.path])
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "sine=d=4", "-c:a", "ac3", audio.path])
    try service.inject(service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 96, shift: 0, runner: runner), into: raw, output: dv, source: raw, runner: runner)
    try runner.media(tools["mkvmerge"], ["-q", "-o", whole.path, "--default-duration", "0:24fps", dv.path, audio.path])
    try runner.media(tools["mkvmerge"], ["-q", "-o", cut.path, "--split", "parts:1s-3s", whole.path])
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", cut.path, "-map", "0:v:0", "-c", "copy", extracted.path])

    func packets(_ stream: String, _ file: URL) throws -> [Substring] {
        let data = try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time,flags", "-of", "csv=p=0", file.path])
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
    }
    // MP4 may move the frames that cannot be decoded, so compare the keyframe.
    func delay(_ file: URL) throws -> Double {
        let starts = try ["v:0", "a:0"].map { stream in
            try packets(stream, file).first { $0.contains(",K") }.flatMap { Double($0.prefix { $0 != "," }) } ?? .nan
        }
        return starts[0] - starts[1]
    }
    var failures: [String] = []
    func checkSync(_ output: URL, from source: URL? = nil, frames: Int = 48, _ name: String) throws {
        let shift = try delay(output) - delay(source ?? cut), count = try packets("v:0", output).count
        if count != frames || !(abs(shift) < 0.005) { failures.append("\(name): \(count) frames, \(shift) s") }
    }
    func selected(_ asset: MediaAsset) -> [Track] { asset.tracks.map { track in var track = track; track.selected = true; return track } }
    let asset = try inspector.inspect(cut, runner: runner)
    let transport = root.appendingPathComponent("Whole.ts"), transportCut = root.appendingPathComponent("Cut.ts")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", whole.path, "-map", "0", "-c", "copy", transport.path])
    try runner.media(tools["ffmpeg"], ["-v", "error", "-ss", "2.6", "-i", transport.path, "-map", "0", "-c", "copy", transportCut.path])
    let transportAsset = try inspector.inspect(transportCut, runner: runner)
    var added = selected(try inspector.inspect(extracted, runner: runner))
    for (base, asset) in [(cut, asset), (transportCut, transportAsset)] {
        let type = base.pathExtension, tracks = selected(asset), frames = try packets("v:0", base).count
        var options = RemuxOptions(input: base, configuration: configuration)
        options.rpu.l5 = .constant; options.rpu.area = ActiveArea(top: 2, bottom: 2); options.rpu.saveRPU = false
        if base == transportCut {
            let video = root.appendingPathComponent("Transport cut.hevc")
            try runner.media(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-map", "0:v:0", "-c", "copy", video.path])
            added = selected(try inspector.inspect(video, runner: runner))
        }
        for format in [OutputFormat.mkv, .mp4] {
            options.format = format
            for fix in [false, true] {
                options.rpu.enabled = fix
                // The cut's own HEVC, added back, returns to the first shown frame.
                for (name, tracks) in [("own video", tracks), ("added HEVC", tracks.filter { $0.kind == .audio } + added)] {
                    options.outputDirectory = root.appendingPathComponent("Remux \(type) \(format.rawValue) \(fix) \(name)")
                    let label = "Remux \(type) to \(format.rawValue), Fix RPU \(fix), \(name)"
                    do { try checkSync(job.run(RemuxRequest(asset: asset, tracks: tracks, options: options)).output, from: base, frames: frames, label) }
                    catch let error as DoviRemuxerError where base == cut && format == .mp4 && fix && error.message.contains("negative presentation timestamps") {}
                    catch { failures.append("\(label): \(error.localizedDescription)") }
                }
            }
        }
        var hybrid = HybridOptions(input: base, configuration: configuration)
        hybrid.useDonorRPU = false; hybrid.fix.l5Mode = .manual; hybrid.fix.area = ActiveArea(top: 2); hybrid.fix.fixL6 = false
        for (output, fps, sample) in [(HybridOutput.mkv, "", nil), (.mp4, "", nil), (.mkv, "24", nil), (.mp4, "24", nil), (.mkv, "", 1.0), (.mp4, "", 1.0)] {
            // A transport sample drops the audio before its first frame, so the first audio packets differ.
            if sample != nil, base == transportCut { continue }
            hybrid.output = output; hybrid.fps = fps; hybrid.remux.sampleSeconds = sample
            let label = "Hybrid \(type) to \(output.rawValue), FPS \(fps), sample \(sample ?? 0)"
            hybrid.remux.outputDirectory = root.appendingPathComponent(label)
            do {
                let plan = try HybridPlan(base: base, asset: asset, tracks: tracks, options: hybrid)
                let result = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
                try checkSync(result, from: base, frames: sample == nil ? frames : 24, label)
            } catch { failures.append("\(label): \(error.localizedDescription)") }
        }
    }
    try expect(failures.isEmpty, "Open-GOP cuts keep frames and sync:\n" + failures.joined(separator: "\n"))

    let cuts = try generateCuts(root)
    func renders(_ base: URL) throws -> Bool {
        let asset = try inspector.inspect(base, runner: runner)
        var generate = GenerateOptions(input: base, configuration: configuration)
        generate.encoder = .software; generate.profile = 0; generate.output = .rpu; generate.cuts = .file(cuts); generate.mastering = .p3_1000
        generate.fix.l5Mode = .manual; generate.fix.fixL6 = false; generate.validateRPUFrames = false
        generate.remux.outputDirectory = root.appendingPathComponent("Generate")
        let rendered = Mutex(false), stopping = ToolRunner(timeout: 120)
        do {
            _ = try GenerateJob(plan: GeneratePlan(source: base, asset: asset, tracks: asset.tracks, options: generate), tools: tools, service: service,
                                configuration: configuration, runner: stopping) { event in
                if event.level == .command, event.message.contains("-c:v prores_ks") { rendered.withLock { $0 = true }; stopping.cancel() }
            }.run()
        } catch is CancellationError {
        } catch let error as DoviRemuxerError where error.message.contains("cannot be decoded") {}
        return rendered.withLock { $0 }
    }
    try expect(try renders(whole) && !renders(cut), "Generate refuses only a Base with undecodable first frames, before rendering ProRes")
    print("✓ Open-GOP cuts keep frames and sync in Remux and Hybrid, and Generate refuses them early.")
}

/// Whole-second file dates hide the edit that follows a mux, and mkvmerge takes a leading @ for an options file.
func checkRemuxOnHFSPlus(_ root: URL) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("hfs-work").path
    let tools = try Tools(configuration: configuration), runner = ToolRunner(timeout: 60)
    let source = root.appendingPathComponent("@Group Movie.mkv"), image = root.appendingPathComponent("hfs.dmg"), volume = root.appendingPathComponent("hfs-volume")
    let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
    func disk(_ arguments: [String]) throws { try runner.media(hdiutil, arguments) }
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=1", "-c:v", "libx264", source.path])
    try disk(["create", "-quiet", "-size", "20m", "-fs", "HFS+", "-volname", "CoreCheckHFS", image.path])
    try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    try disk(["attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path])
    defer { try? disk(["detach", "-quiet", "-force", volume.path]) }
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
    var options = RemuxOptions(input: source, configuration: configuration)
    options.format = .mkv; options.outputDirectory = volume
    // The edit usually, but not always, falls in the same second as the mux.
    for (index, title) in ["@Movie", "Movie", "Movie", "Movie"].enumerated() {
        options.title = title; options.filename = "Output \(index)"
        let request = RemuxRequest(asset: asset, tracks: asset.tracks.map { track in var track = track; track.selected = true; return track }, options: options)
        let output = try RemuxJob(tools: tools, runner: runner).run(request).output
        let written = try runner.media(tools["ffprobe"], ["-v", "error", "-show_entries", "format_tags=title", "-of", "csv=p=0", output.path])
        try expect(String(decoding: written, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == title, "The MKV title is \(title)")
        _ = try RemuxJob(tools: tools, runner: runner).run(request)
    }
    print("✓ MKV metadata on HFS+ and a title starting with @ passed.")
}
