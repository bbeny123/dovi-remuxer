import Foundation
import Synchronization
import DoviRemuxerCore

/// Open-GOP 23.976 fps video larger than a pipe buffer, with and without Dolby Vision.
private struct ResultFixture {
    static let frames = 96
    let root: URL, config: Configuration, tools: Tools, service: RPUService, runner = ToolRunner(timeout: 60)
    let raw: URL, base: URL, dv: URL, audio: URL, donor: URL

    init(_ root: URL) throws {
        self.root = root
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent("work").path; config.createSubfolder = false
        self.config = config
        tools = try Tools(configuration: config)
        service = RPUService(tools: tools, temp: config.tempURL)
        raw = root.appendingPathComponent("raw.hevc"); base = root.appendingPathComponent("HDR10.mkv")
        dv = root.appendingPathComponent("dv.hevc"); audio = root.appendingPathComponent("audio.ac3"); donor = root.appendingPathComponent("Donor.mkv")
        try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=24000/1001", "-frames:v", "\(Self.frames)", "-vf", "noise=alls=40:allf=t",
                           "-c:v", "libx265", "-preset", "ultrafast", "-crf", "16", "-pix_fmt", "yuv420p10le",
                           "-x265-params", "log-level=error:colorprim=9:transfer=16:colormatrix=9:keyint=24:min-keyint=24:scenecut=0:open-gop=1:bframes=3:b-adapt=0", "-f", "hevc", raw.path])
        try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "4", audio.path])
        try service.inject(service.sync(RPUFixtures.file("profile8.bin"), baseFrames: Self.frames, shift: 0, runner: runner),
                           into: raw, output: dv, source: raw, runner: runner)
        try mkvmerge(base, raw); try mkvmerge(donor, dv, audio)
    }

    @discardableResult func run(_ tool: String, _ arguments: [String]) throws -> Data {
        try runner.run(ToolCommand(tools[tool], arguments, allowedExitCodes: tool == "mkvmerge" ? [0, 1] : [0]), job: "Media results", stage: "Fixture", capture: true)
    }
    func mkvmerge(_ output: URL, _ video: URL, _ others: URL...) throws {
        try run("mkvmerge", ["-o", output.path, "--default-duration", "0:24000/1001fps", "=" + video.path] + others.map(\.path))
    }
    func inspect(_ file: URL) throws -> MediaAsset { try Inspector(tools: tools, temp: config.tempURL).inspect(file, runner: runner) }
    func times(_ file: URL, _ stream: String) throws -> [Double] {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path])
        return String(decoding: data, as: UTF8.self).split { $0 == "\n" || $0 == "," }.compactMap { Double($0) }.sorted()
    }
    func start(_ file: URL, _ stream: String) throws -> Double { try times(file, stream).first ?? .nan }
    func hybrid(_ base: URL, donor: URL, output: HybridOutput, tracks: [Track] = [], log: @escaping LogSink = { _ in }) throws -> URL {
        let asset = base.pathExtension == "hevc" ? nil : try inspect(base)
        var options = HybridOptions(input: base, configuration: config)
        options.output = output; options.wholeRPU = true; options.sync = .manual; options.fix.l5Mode = .keep; options.donorSources = [donor]
        options.remux.outputDirectory = root.appendingPathComponent("out-\(base.lastPathComponent)-\(donor.lastPathComponent)-\(output)")
        let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: tracks, options: options,
                                  donorAsset: donor.isRPU ? nil : inspect(donor))
        return try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: log).run()[0]
    }
}

func checkHybridResults(_ root: URL) throws {
    let fixture = try ResultFixture(root), service = fixture.service, runner = fixture.runner
    let copy = root.appendingPathComponent("HDR10 for RPU.mkv")
    try FileManager.default.copyItem(at: fixture.base, to: copy)
    for (base, output) in [(fixture.base, HybridOutput.mkv), (copy, .rpu), (fixture.raw, .hevc)] {
        let reads = Mutex<[String]>([])
        let result = try fixture.hybrid(base, donor: fixture.dv, output: output) { event in
            if event.level == .command, event.source == base, event.message.contains("-map 0:V:0"), !event.message.contains("extract-rpu"), !event.message.contains("-frames:v 1 ") { reads.withLock { $0.append(event.message) } }
        }
        let rpu = try service.extract(result, runner: runner)
        try expect(try service.summary(rpu, runner: runner).frames == ResultFixture.frames, "An HDR10 \(base.pathExtension) Base takes the whole Donor RPU as \(output)")
        try expect(reads.withLock { $0.count } == 1, "Checking an HDR10 Base for RPU leaves one full read: \(reads.withLock { $0 })")
    }

    let hlg = root.appendingPathComponent("hlg.hevc"), dv84 = root.appendingPathComponent("dv84.hevc"), donor84 = root.appendingPathComponent("P8.4.mkv")
    try fixture.run("ffmpeg", ["-v", "error", "-i", fixture.raw.path, "-c:v", "copy", "-bsf:v", "hevc_metadata=transfer_characteristics=18", "-f", "hevc", hlg.path])
    try service.inject(service.sync(RPUFixtures.file("profile84.bin"), baseFrames: ResultFixture.frames, shift: 0, runner: runner),
                       into: hlg, output: dv84, source: hlg, runner: runner)
    try fixture.mkvmerge(donor84, dv84)
    do {
        _ = try fixture.hybrid(fixture.base, donor: donor84, output: .mkv)
        throw NSError(domain: "HLG metadata replaced HDR10 metadata", code: 1)
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("HDR10 and HLG"), "Replace RPU names the format mismatch: \(error.message)")
    }

    // Splitting at an open-GOP keyframe leaves earlier pictures after it.
    func cut(_ source: URL) throws -> URL {
        let output = root.appendingPathComponent("Cut " + source.lastPathComponent)
        try fixture.run("mkvmerge", ["-o", output.path, "--split", "parts:00:00:01-00:00:04", source.path])
        return output
    }
    for (base, donor) in [(try cut(fixture.base), fixture.donor), (fixture.base, try cut(fixture.donor))] {
        var tracks = try fixture.inspect(donor).tracks.filter { $0.kind == .audio }
        for i in tracks.indices { tracks[i].selected = true }
        let result = try fixture.hybrid(base, donor: donor, output: .mkv, tracks: tracks)
        let baseTimes = try fixture.times(base, "v:0")
        // FFmpeg's copy can merge the first timestamps of a cut video, so compare with its last frame.
        let expected = try fixture.start(donor, "a:0") - fixture.start(donor, "v:0") - (baseTimes.last! - baseTimes[0])
        let actual = try fixture.start(result, "a:0") - fixture.times(result, "v:0").last!
        try expect(abs(actual - expected) < 0.01, "\(base.lastPathComponent) with \(donor.lastPathComponent) keeps Donor audio in sync: \(actual), expected \(expected)")
    }
    print("✓ Hybrid takes a Donor RPU into HDR10, rejects mixed HDR formats and keeps Donor audio in sync with cut videos.")
}

func checkRemuxResults(_ root: URL) throws {
    let fixture = try ResultFixture(root), runner = fixture.runner
    let job = RemuxJob(tools: fixture.tools, runner: runner, service: fixture.service)
    func remux(_ source: URL, _ format: OutputFormat, fixesRPU: Bool, sample: Double? = nil) throws -> URL {
        var rules = BatchRules(configuration: fixture.config)
        rules.format = format; rules.sampleSeconds = sample; rules.srtAllLanguages = true; rules.audioAllLanguages = true
        rules.outputDirectory = root.appendingPathComponent("out-\(source.lastPathComponent)-\(format)-\(fixesRPU)")
        var request = rules.request(for: try fixture.inspect(source), subtitles: [])
        request.options.rpu.enabled = fixesRPU
        request.options.rpu.l5 = .constant; request.options.rpu.area = ActiveArea(top: 4)
        return try job.run(request).output
    }
    let text = root.appendingPathComponent("text.srt"), plain = root.appendingPathComponent("plain.mp4")
    try "1\n00:00:02,000 --> 00:00:02,500\nCue\n".write(to: text, atomically: true, encoding: .utf8)
    try fixture.run("ffmpeg", ["-v", "error", "-i", fixture.donor.path, "-map", "0:v", "-c", "copy", "-strict", "-2", "-tag:v", "hvc1", plain.path])
    for (video, audio) in [(0.0, 0.5), (1.5, 0.3)] {
        let source = root.appendingPathComponent("Offsets \(video).mp4")
        try fixture.run("ffmpeg", ["-v", "error", "-itsoffset", "\(video)", "-i", plain.path, "-itsoffset", "\(audio)", "-i", fixture.audio.path, "-i", text.path,
                                   "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c", "copy", "-c:s", "mov_text", "-strict", "-2", "-tag:v", "hvc1", source.path])
        for fixesRPU in [false, true] {
            let result = try remux(source, .mkv, fixesRPU: fixesRPU, sample: 3)
            let origin = try fixture.start(result, "v:0")
            let audioDelay = try fixture.start(result, "a:0") - origin, cueDelay = try fixture.start(result, "s:0") - origin
            try expect(abs(audioDelay - (audio - video)) < 0.05 && abs(cueDelay - (2 - video)) < 0.05,
                       "MP4 sample with video at \(video), Fix RPU \(fixesRPU), keeps audio and subtitles in sync: \(audioDelay), \(cueDelay)")
        }
    }

    // FFmpeg averages the rounded Matroska timestamps into a slightly different rate.
    let mkv = try remux(plain, .mkv, fixesRPU: true)
    let identified = try JSONSerialization.jsonObject(with: fixture.run("mkvmerge", ["-J", mkv.path])) as? [String: Any]
    let properties = (identified?["tracks"] as? [[String: Any]])?.first?["properties"] as? [String: Any]
    try expect(properties?["default_duration"] as? Int == 41_708_333, "Fix RPU writes the nominal frame duration: \(String(describing: properties?["default_duration"]))")

    let transport = root.appendingPathComponent("Whole.ts"), captured = root.appendingPathComponent("Captured.ts")
    try fixture.run("ffmpeg", ["-v", "error", "-i", fixture.donor.path, "-map", "0", "-c", "copy", "-strict", "-2", transport.path])
    let bytes = try Data(contentsOf: transport)
    try bytes.suffix(from: bytes.count / 188 * 2 / 5 * 188).write(to: captured)
    let mp4 = try fixture.inspect(remux(captured, .mp4, fixesRPU: false))
    try expect(mp4.tracks.first?.dvProfile == 8, "A TS captured in the middle of a GOP keeps Dolby Vision in MP4")
    print("✓ Remux keeps MP4 samples in sync, the nominal frame duration and Dolby Vision from a captured TS.")
}
