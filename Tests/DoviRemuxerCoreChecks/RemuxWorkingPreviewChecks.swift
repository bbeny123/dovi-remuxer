import Foundation
import DoviRemuxerCore

func checkSharedRemuxHEVC(_ root: URL, request original: RemuxRequest, tools: Tools) throws {
    let folder = root.appendingPathComponent("Remux HEVC sharing")
    var first = original
    first.options.tempDirectory = folder.appendingPathComponent("Working")
    first.options.outputDirectory = folder.appendingPathComponent("first")
    first.options.rpu.saveRPU = false
    var second = first
    second.options.outputDirectory = folder.appendingPathComponent("second")

    func interruptAtMux(_ request: RemuxRequest) throws -> FileStamp {
        let runner = ToolRunner()
        do {
            _ = try RemuxJob(tools: tools, runner: runner).run(request) { event in
                if event.stage == LogStage.mux && event.level == .stage && event.message == "Starting mkvmerge." { runner.cancel() }
            }
            throw DoviRemuxerError("Expected interruption after HEVC preparation")
        } catch is CancellationError {}
        guard let hevc = try request.cachedWorkingFiles(tools: tools)[.hybridHEVC], hevc.identity != nil else {
            throw DoviRemuxerError("Missing verified HEVC")
        }
        return hevc
    }

    let originalFile = try interruptAtMux(first)
    let sharedFile = try interruptAtMux(second)
    try expect(originalFile.path != sharedFile.path && originalFile.identity == sharedFile.identity,
               "Independent Remux jobs own separate links to the same corrected HEVC")
    try second.plan().discardVideoWorkingFiles(tools: tools)
    try expect(!FileManager.default.fileExists(atPath: sharedFile.path)
               && (try FileStamp(URL(fileURLWithPath: originalFile.path))) == originalFile,
               "Discarding one job removes its link while leaving the other job resumable")
    let job = RemuxJob(tools: tools)
    _ = try job.run(second)
    _ = try job.run(first)
    try expect(!FileManager.default.fileExists(atPath: originalFile.path)
               && !FileManager.default.fileExists(atPath: sharedFile.path), "Both jobs release their links after publishing")
}

func checkDeletedFixedRemux(_ root: URL, request original: RemuxRequest, tools: Tools) throws {
    for format in [OutputFormat.mkv, .mp4] {
        let folder = root.appendingPathComponent("Recreate fixed " + format.rawValue)
        var request = original
        request.options.format = format
        request.options.tempDirectory = folder.appendingPathComponent("Working")
        request.options.outputDirectory = folder.appendingPathComponent("Output")
        request.options.rpu.saveRPU = false
        let job = RemuxJob(tools: tools)
        let result = try job.run(request)
        let files = FileManager.default.enumerator(at: request.options.tempDirectory, includingPropertiesForKeys: nil)!
        try expect(!files.compactMap { $0 as? URL }.contains { $0.lastPathComponent.contains("timestamps-") },
                   "Completed Fix RPU removes its working timestamps for \(format.rawValue)")
        try FileManager.default.removeItem(at: result.output)
        _ = try job.run(request)
        try expect(FileManager.default.fileExists(atPath: result.output.path), "Fix RPU can recreate a deleted \(format.rawValue)")
    }
}

func checkSampleRemuxEndingCuts(_ root: URL, rpu: URL, tools: Tools, runner: ToolRunner, service: RPUService) throws {
    let fixture = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-3":true,"4-20":false,"21-23":true,"24-47":false}}"#.utf8), runner: runner)
    let raw = root.appendingPathComponent("Sample cuts source.hevc")
    let video = root.appendingPathComponent("Sample cuts.hevc")
    let input = root.appendingPathComponent("Sample cuts.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=2",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
        "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=12:repeat-headers=1:bframes=0", "-f", "hevc", raw.path]),
                       job: input.lastPathComponent, stage: "Fixture")
    try service.inject(fixture, into: raw, output: video, source: raw, runner: runner)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", input.path, "--default-duration", "0:24fps", "=" + video.path], allowedExitCodes: [0, 1]),
                       job: input.lastPathComponent, stage: "Fixture")
    let asset = try Inspector(tools: tools, temp: root).inspect(input, runner: runner)
    for warm in [false, true] {
        let folder = root.appendingPathComponent(warm ? "Sample cuts warm" : "Sample cuts cold")
        var configuration = Configuration()
        configuration.tempDirectory = folder.appendingPathComponent("Working").path
        let sampleService = RPUService(tools: tools, temp: configuration.tempURL)
        if warm { _ = try sampleService.extract(input, runner: runner) }
        var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
        request.options.format = .mkv
        request.options.outputDirectory = folder.appendingPathComponent("Output")
        request.options.sampleSeconds = 1
        request.options.rpu.enabled = true
        request.options.rpu.firstCut = false
        request.options.rpu.fixL6 = false
        request.options.rpu.edgeCuts = true
        request.options.rpu.lastCut = true
        let result = try RemuxJob(tools: tools, runner: runner, service: sampleService).run(request)
        guard let sidecar = result.rpuOutput else { throw DoviRemuxerError("Missing Sample RPU") }
        let count = try sampleService.summary(sidecar, runner: runner).frames
        try expect(count == 24, "The fixture puts consecutive cuts at the end of the Sample, which has \(count) frames")
        try expect(try sampleService.cuts(sidecar, runner: runner).frames == [0, 3, 21, 22, 23],
                   "Sample fixes only the first run with \(warm ? "a warm" : "a cold") RPU cache")
    }
}

func checkRemuxLongGOPSample(_ root: URL, rpu: URL, tools: Tools, runner: ToolRunner, service: RPUService) throws {
    let raw = root.appendingPathComponent("Long GOP base.hevc"), injected = root.appendingPathComponent("Long GOP DV.hevc")
    let audio = root.appendingPathComponent("Long GOP audio.m4a"), source = root.appendingPathComponent("Long GOP.mkv")
    let l5 = root.appendingPathComponent("Long GOP L5.json")
    try Data(#"{"presets":[{"id":0,"top":2,"bottom":0,"left":0,"right":0},{"id":1,"top":4,"bottom":0,"left":0,"right":0},{"id":2,"top":6,"bottom":0,"left":0,"right":0}],"edits":{"all":0,"10-40":1,"42-47":2}}"#.utf8).write(to: l5)
    func run(_ tool: String, _ arguments: [String]) throws {
        _ = try runner.run(ToolCommand(tools[tool], arguments, allowedExitCodes: tool == "mkvmerge" ? [0, 1] : [0]),
                           job: source.lastPathComponent, stage: "Fixture")
    }
    try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=24:d=2", "-c:v", "libx265",
        "-pix_fmt", "yuv420p10le", "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=120:min-keyint=120:scenecut=0:bframes=2:repeat-headers=1",
        "-f", "hevc", raw.path])
    var variable = Data()
    for (removed, cll, cut) in [("36-47", 600, true), ("0-35", 1500, false)] {
        let json = Data("""
            {"remove":["\(removed)"],"scene_cuts":{"0-47":\(cut)},"level6":{
            "min_display_mastering_luminance":1,"max_display_mastering_luminance":1000,
            "max_content_light_level":\(cll),"max_frame_average_light_level":100}}
            """.utf8)
        let section = try service.edit(rpu, json: json, runner: runner)
        variable.append(try Data(contentsOf: section))
    }
    let variableRPU = root.appendingPathComponent("Long GOP metadata.bin")
    try variable.write(to: variableRPU)
    try service.inject(variableRPU, into: raw, output: injected, source: raw, runner: runner)
    try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=duration=2", "-c:a", "aac", audio.path])
    try run("mkvmerge", ["-o", source.path, "--default-duration", "0:24fps", "=" + injected.path, audio.path])
    let inspector = Inspector(tools: tools, temp: root)
    let asset = try inspector.inspect(source, runner: runner)
    var config = Configuration(); config.tempDirectory = root.path
    var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
    request.options.format = .mkv; request.options.sampleSeconds = 1
    request.options.rpu.enabled = true; request.options.rpu.l5 = .file; request.options.rpu.l5File = l5
    request.options.rpu.fixL6 = true; request.options.rpu.firstCut = true
    request.options.rpu.edgeCuts = true; request.options.rpu.lastCut = false
    for warm in [false, true] {
        let folder = root.appendingPathComponent(warm ? "long-gop-warm" : "long-gop-cold")
        request.options.outputDirectory = folder.appendingPathComponent("Output")
        request.options.tempDirectory = folder.appendingPathComponent("Working")
        let sampleService = RPUService(tools: tools, temp: request.options.tempDirectory)
        if warm { _ = try sampleService.extract(source, runner: runner) }
        let output = try RemuxJob(tools: tools, runner: runner, service: sampleService).run(request)
        let media = try inspector.inspect(output.output, runner: runner)
        try expect(media.tracks.contains { $0.kind == .audio } && (media.duration ?? 2) < 1.25,
                   "MKV Sample does not retain audio beyond the prepared long-GOP video")
        guard let sidecar = output.rpuOutput else { throw DoviRemuxerError("Missing Sample RPU") }
        let frames = try sampleService.summary(sidecar, runner: runner).frames
        let l5 = try sampleService.activeArea(sidecar, runner: runner).segments(frames: frames)
        try expect((24...27).contains(frames) && l5.map(\.frames) == [0...9, 10...(frames - 1)] && l5.map(\.area.top) == [2, 4],
                   "Sample applies the same bounded L5 ranges with a \(warm ? "warm" : "cold") RPU cache")
        let l6 = try sampleService.level6(sidecar, runner: runner)
        let cuts = try sampleService.cuts(sidecar, runner: runner)
        try expect(!l6.variable && l6.value.max_content_light_level == 600 && cuts.frames == [0, frames - 1],
                   "Sample uses the same L6 and initial cut range with a \(warm ? "warm" : "cold") RPU cache")
    }
}

func checkRemuxWorkingPreview(_ root: URL, request original: RemuxRequest, tools: Tools) throws {
    let cases: [(String, WorkingFileKind, OutputFormat)] = [
        ("Base HEVC and timestamps", .baseHEVC, .mkv), ("HEVC inject", .hybridHEVC, .mkv), ("DV configuration", .muxMKV, .mp4)
    ]
    for (stage, kind, format) in cases {
        let folder = root.appendingPathComponent("remux-working-preview-" + kind.rawValue)
        var request = original
        request.options.tempDirectory = folder.appendingPathComponent("working")
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = format
        let runner = ToolRunner()
        do {
            _ = try RemuxJob(tools: tools, runner: runner).run(request) { event in
                if event.stage == stage && event.level == .success { runner.cancel() }
            }
            throw DoviRemuxerError("Expected interruption after " + stage)
        } catch is CancellationError {}
        let files = try request.cachedWorkingFiles(tools: tools)
        guard let file = files[kind] else { throw DoviRemuxerError("Missing reusable " + kind.title) }
        var changed = request; changed.options.rpu.area.top += 1
        try expect(try changed.cachedWorkingFiles(tools: tools).isEmpty, "Changed RPU fixes invalidate the reusable video preview")
        let url = URL(fileURLWithPath: file.path)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        try expect(try request.cachedWorkingFiles(tools: tools)[kind] == nil,
                   "A replaced \(kind.title) loses its verified working-file status")
    }
    print("✓ Remux working-file previews validate settings and published file identity.")
}
