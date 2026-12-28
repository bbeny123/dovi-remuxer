import Foundation
import Synchronization
import DoviRemuxerCore

func checkExports(_ root: URL, source: URL, referenceRPU: URL, service: RPUService, runner: ToolRunner) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    let asset = try Inspector(tools: service.tools, temp: root).inspect(source, runner: runner)
    let original = try FileStamp(source), tools = service.tools
    try checkExportIO(root, source: source, asset: asset, tools: tools)
    try checkPublishedExportIdentity(root, source: source, asset: asset, tools: tools, runner: runner)
    try checkExportRPUPublication(root, source: source, tools: tools, runner: runner)
    try checkExportRPUDiscoveryDuringPublication(root, asset: asset, rpu: referenceRPU)
    try checkMetadataPublication(root, rpu: referenceRPU, tools: tools, runner: runner)
    try checkExportCheckpointDependencies(root, rpu: referenceRPU, service: service, runner: runner)
    try checkStreamExports(root, source: source, asset: asset, service: service, runner: runner)
    try checkMetadataExports(root, source: source, referenceRPU: referenceRPU, service: service, runner: runner)
    try checkSubtitleImageExports(root, service: service, runner: runner)
    try expect(try FileStamp(source) == original, "Export never modifies the movie source")
    print("✓ Real multi-export, shared reads, original RPU, BL/EL, MP3, L5, topsubs and independent resume passed.")
}

private func checkStreamExports(_ root: URL, source: URL, asset: MediaAsset, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var options = ExportOptions(configuration: configuration)
    options.outputDirectory = root.appendingPathComponent("exports")
    options.sampleSeconds = 0.5; options.kinds = [.hevc, .rpu, .srt, .mp3]
    options.srtLanguages.all = true; options.audioLanguages.all = true
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let logs = Recorder<LogEvent>()
    let results = try plan.task(tools: tools, service: service).run(runner, logs.fullLog)
    let hevc = plan.items.first { $0.kind == .hevc }!.output, rpu = plan.items.first { $0.kind == .rpu }!.output
    let reextracted = try service.extract(hevc, runner: runner)
    try expect(try FileChecksum.sha256(rpu) == FileChecksum.sha256(reextracted), "shared HEVC/RPU export preserves identical original metadata")
    try expect(try service.summary(rpu, runner: runner).frames < 20, "sample export is bounded to the requested time")
    let commands = logs.values.filter { $0.level == .command }
    try expect(commands.filter { $0.stage == "Stream export" }.count == 1 && plan.commands(tools: tools).count == 1, "HEVC/RPU and selected audio/subtitles share one source read in execution and preview")
    try expect(results.count == plan.items.count && results.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "all selected exports are published")
    let unknownInput = root.appendingPathComponent("Unknown profile." + source.pathExtension)
    try FileManager.default.copyItem(at: source, to: unknownInput)
    var unknownAsset = try Inspector(tools: tools, temp: root).inspect(unknownInput, runner: runner)
    for index in unknownAsset.tracks.indices where unknownAsset.tracks[index].kind == .video {
        unknownAsset.tracks[index].dvProfile = nil; unknownAsset.tracks[index].dvUncertain = true
        unknownAsset.tracks[index].dvSignalled = false
    }
    var unknownOptions = options
    unknownOptions.kinds = [.hevc, .rpu]; unknownOptions.layers = [.combined]
    unknownOptions.outputDirectory = root.appendingPathComponent("unknown-profile-export")
    let unknownPlan = try ExportPlan(input: unknownInput, asset: unknownAsset, options: unknownOptions)
    let unknownLogs = Recorder<LogEvent>()
    _ = try unknownPlan.task(tools: tools, service: service).run(runner, unknownLogs.fullLog)
    for item in unknownPlan.items {
        let expected = item.kind == .hevc ? hevc : rpu
        try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(expected), "unknown DV profile preserves Full HEVC and RPU bytes")
    }
    let unknownReads = unknownLogs.values.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) }
    try expect(unknownReads.count == 2 && unknownReads[0].message.contains("filter_units=pass_types=62") && unknownReads[1].stage == "Stream export"
               && unknownPlan.commands(tools: tools).count == 1, "An unsignalled source shares the export pass after the bounded RPU probe")
    let reference = root.appendingPathComponent("export-reference")
    try FileManager.default.createDirectory(at: reference, withIntermediateDirectories: true)
    for item in plan.items where item.kind == .hevc || item.track != nil {
        let output = reference.appendingPathComponent(item.output.lastPathComponent)
        var args = ["-v", "error", "-nostdin", "-i", source.path, "-map", item.track.map { "0:\($0.index)" } ?? "0:v:0"]
        if item.kind.supportsSample { args += ["-t", "0.5"] }
        if item.kind == .hevc { args += ["-c:v", "copy", "-f", "hevc"] }
        else {
            args += ["-map_metadata", "-1", "-map_chapters", "-1"]
            args += item.kind == .mp3 ? ["-c:a", "libmp3lame", "-q:a", "2"] : ["-c:s", "copy"]
        }
        try runner.media(tools["ffmpeg"], args + [output.path])
        try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(output), "grouping preserves the bytes of each independently exported HEVC/audio/subtitle, including full SRT beside sampled video")
    }
    let stamps = try results.map(FileStamp.init)
    _ = try plan.task(tools: tools, service: service).run(runner, logs.log)
    try expect(try results.map(FileStamp.init) == stamps && logs.values.filter { $0.level == .command }.count == commands.count, "completed multi-export resumes without rewriting or rerunning tools")
    var expanded = options
    expanded.outputDirectory = root.appendingPathComponent("expanded-exports"); expanded.kinds = [.hevc]
    let first = try ExportPlan(input: source, asset: asset, options: expanded).task(tools: tools, service: service).run(runner, { _ in })[0]
    let firstStamp = try FileStamp(first)
    expanded.kinds = options.kinds
    let expandedPlan = try ExportPlan(input: source, asset: asset, options: expanded)
    let additions = Recorder<LogEvent>()
    let expandedFiles = try expandedPlan.task(tools: tools, service: service).run(runner, additions.fullLog)
    try expect(try FileStamp(first) == firstStamp && expandedFiles.count == expandedPlan.items.count
               && additions.values.filter { $0.level == .command && $0.stage == "Stream export" }.count == 1,
               "adding RPU/audio/subtitles reuses completed HEVC and produces missing exports in one source read")
    expanded.kinds = [.rpu, .mp3, .srt]; expanded.outputDirectory = root.appendingPathComponent("rpu-track-exports")
    additions.removeAll()
    let withoutVideo = try ExportPlan(input: source, asset: asset, options: expanded)
    let withoutVideoFiles = try withoutVideo.task(tools: tools, service: service).run(runner, additions.fullLog)
    for item in withoutVideo.items {
        let original = plan.items.first { $0.kind == item.kind && $0.track?.index == item.track?.index }!
        try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(original.output), "RPU and tracks without HEVC preserve independent export bytes")
    }
    try expect(withoutVideoFiles.count == withoutVideo.items.count
               && additions.values.filter { $0.level == .command && $0.stage == "Stream export" }.count == 1,
               "RPU plus audio/subtitles also share one read without writing an intermediate HEVC")
    options.kinds = [.rpu]
    _ = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })
    try expect(try FileStamp(rpu) == stamps[results.firstIndex(of: rpu)!], "RPU-only selection reuses a previous joint export")
}

/// L5, Cuts and EDL from an RPU, a movie and each other.
private func checkMetadataExports(_ root: URL, source: URL, referenceRPU: URL, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var options = ExportOptions(configuration: configuration)
    options.outputDirectory = root.appendingPathComponent("metadata-exports"); options.kinds = [.l5, .cuts, .edl]
    let metadata = try ExportPlan(input: referenceRPU, asset: nil, options: options)
    let files = try metadata.task(tools: tools, service: service).run(runner, { _ in })
    let exportedL5 = try L5Configuration(data: Data(contentsOf: files.first { $0.lastPathComponent.hasSuffix("L5.json") }!))
    try expect(try exportedL5.segments(frames: 12).first?.area == reportedActiveArea(referenceRPU, service: service, runner: runner), "L5 export remains compatible with dovi_tool presets/edits")
    let txt = files.first { $0.pathExtension == "txt" }!, edl = files.first { $0.pathExtension == "edl" }!
    let sceneStarts = try service.cuts(referenceRPU, runner: runner)
    let frameCount = try service.summary(referenceRPU, runner: runner).frames
    try expect(try SceneCuts.read(txt) == sceneStarts && SceneCuts.read(edl).frames == sceneStarts.frames + [frameCount],
               "RPU exports preserve scene starts in TXT and include the end of the last scene in EDL")
    let singleScene = try service.edit(referenceRPU, json: Data(#"{"scene_cuts":{"0-0":true,"1-\#(frameCount - 1)":false}}"#.utf8), runner: runner)
    var singleSceneOptions = options
    singleSceneOptions.kinds = [.edl]
    let singleScenePlan = try ExportPlan(input: singleScene, asset: nil, options: singleSceneOptions)
    let singleSceneFiles = try singleScenePlan.task(tools: tools, service: service).run(runner) { _ in }
    try expect(try singleSceneFiles.count == 1 && SceneCuts.read(singleSceneFiles[0]).frames == [0, frameCount],
               "A single RPU scene exports as one EDL range covering the whole source")
    let rateMovie = root.appendingPathComponent("source-25fps.mkv")
    let rateHEVC = root.appendingPathComponent("source-25fps.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", "2", "-c:v", "copy", "-f", "hevc", rateHEVC.path])
    try runner.media(tools["mkvmerge"], ["-o", rateMovie.path, "--default-duration", "0:25fps", rateHEVC.path])
    let rateAsset = try Inspector(tools: tools, temp: root).inspect(rateMovie, runner: runner)
    var rateOptions = options
    rateOptions.kinds = [.edl]; rateOptions.fps = "invalid"; rateOptions.outputDirectory = root.appendingPathComponent("export-25fps")
    let ratePlan = try ExportPlan(input: rateMovie, asset: rateAsset, options: rateOptions)
    try expect(try MediaTime.fps(ratePlan.options.fps) == 25, "Detected video FPS takes precedence over the shared fallback")
    let rateFiles = try ratePlan.task(tools: tools, service: service).run(runner, { _ in })
    try expect(rateFiles.count == 1, "The 25 FPS fixture exports an EDL")
    let rateEDL = rateFiles[0]
    let rateRPU = try service.extract(rateMovie, runner: runner)
    let rateFrameCount = try service.summary(rateRPU, runner: runner).frames
    try expect(try SceneCuts.read(rateEDL, fps: "25").frames == sceneStarts.frames + [rateFrameCount],
               "EDL uses source FPS and ends at the total RPU frame count")
    rateOptions.fps = "25"
    let fromTXT = try ExportPlan(input: txt, asset: nil, options: rateOptions).task(tools: tools, service: service).run(runner, { _ in })[0]
    try expect(try SceneCuts.read(fromTXT, fps: "25") == sceneStarts, "TXT to EDL uses the supplied boundaries and fallback FPS")
    rateOptions.kinds = [.cuts]
    let backToTXT = try ExportPlan(input: fromTXT, asset: nil, options: rateOptions).task(tools: tools, service: service).run(runner, { _ in })[0]
    try expect(try Data(contentsOf: backToTXT) == Data(contentsOf: txt), "EDL to TXT reverses the conversion at the same FPS")
    rateOptions.fps = "invalid"
    try expect(try ExportPlan(input: txt, asset: nil, options: rateOptions).items.count == 1, "Plain Cuts TXT does not require FPS")
    options.kinds = [.l5]; options.sampleSeconds = .nan; options.maximumY = -1; options.fps = "invalid"
    try expect(try ExportPlan(input: referenceRPU, asset: nil, options: options).items.count == 1, "unselected export options do not block a full L5 export")
}

/// Topsubs, a picture and text subtitles from small generated files.
private func checkSubtitleImageExports(_ root: URL, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var options = ExportOptions(configuration: configuration)
    options.kinds = [.topsubs]; options.topsubsOutput = .imagesAndSUP; options.outputDirectory = root.appendingPathComponent("export-pgs")
    let sup = root.appendingPathComponent("positioned.sup")
    try pgsFixture().write(to: sup)
    let pgs = try ExportPlan(input: sup, asset: nil, options: options)
    try checkTopsubsPublication(root, source: sup, asset: nil, tools: tools, runner: runner)
    let pgsFiles = try pgs.task(tools: tools, service: service).run(runner, { _ in })
    try expect(pgsFiles.count == 3 && pgsFiles.contains(where: { $0.lastPathComponent.contains("Y200") }), "topsubs retains SUP and only qualifying positioned PNGs")
    try expect(try Data(contentsOf: pgsFiles[0]) == Data(contentsOf: sup), "topsubs preserves original SUP bytes")
    var changedThreshold = options; changedThreshold.maximumY -= 1
    let changedPGS = try ExportPlan(input: sup, asset: nil, options: changedThreshold)
    try expect(changedPGS.reusableOutputs(in: Set(changedPGS.outputs.filter { FileManager.default.fileExists(atPath: $0.path) })) == [pgs.items[0].output],
               "Topsubs preflight reuses the verified SUP for a new threshold")
    let task = try pgs.task(tools: tools, service: service)
    let replay = Recorder<LogEvent>()
    let restored = try task.run(runner, replay.fullLog)
    try expect(restored == pgsFiles, "a completed Topsubs export returns its original outputs")
    let events = replay.values
    try expect(events.contains { $0.stage == "Topsubs" && $0.level == .reused }
               && !events.contains { $0.stage == "Topsubs PNG" }, "completed Topsubs skips individual PNG stages")
    let png = pgsFiles[1], pixels = try Data(contentsOf: png)
    try FileManager.default.removeItem(at: png)
    try expect(try task.run(runner, { _ in }) == pgsFiles && Data(contentsOf: png) == pixels, "resume recreates a missing Topsubs image")
    try pixels.write(to: png, options: .atomic)
    do {
        _ = try task.run(runner, { _ in })
        throw DoviRemuxerError("Changed Topsubs image accepted")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("Output of stage Topsubs PNG changed"), "completed Topsubs verifies the published images")
    }
    options.maximumY = 100
    let noHits = try ExportPlan(input: sup, asset: nil, options: options).task(tools: tools, service: service).run(runner, { _ in })
    try expect(noHits.count == 2, "no qualifying PGS is a successful export with retained SUP")
    options.maximumY = 600; options.sampleSeconds = 2
    let supSample = try ExportPlan(input: sup, asset: nil, options: options).task(tools: tools, service: service).run(runner, { _ in })
    try expect(supSample.count == 3, "standalone SUP sample retains the selected first two seconds")
    var sampleImages: [PGS.Image] = []
    _ = try PGS.images(supSample[0], maximumY: 2000) { sampleImages.append($0) }
    try expect(sampleImages.count == 1 && sampleImages[0].seconds == 1, "SUP sample preserves the original one-second timestamp and excludes later objects")
    let video = root.appendingPathComponent("pgs-video.mkv"), movie = root.appendingPathComponent("PGS.2024.mkv")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-t", "5", "-c:v", "libx264", video.path])
    try runner.media(tools["mkvmerge"], ["-o", movie.path, video.path, "--language", "0:pol", "--forced-display-flag", "0:1", "--hearing-impaired-flag", "0:1", sup.path])
    let pgsAsset = try Inspector(tools: tools, temp: root).inspect(movie, runner: runner)
    try checkTopsubsPublication(root, source: movie, asset: pgsAsset, tools: tools, runner: runner)
    options.topsubsLanguages = ExportLanguages(["pl"])
    let pgsPlan = try ExportPlan(input: movie, asset: pgsAsset, options: options)
    let moviePGS = try pgsPlan.task(tools: tools, service: service).run(runner, { _ in })
    try expect(moviePGS.count == 3 && moviePGS[0].lastPathComponent.contains(".forced.sdh.pl."), "movie PGS sample respects language/forced/SDH and exports one positioned PNG")
    try checkTopsubsOutputs(root, sources: [(sup, nil), (movie, pgsAsset)], tools: tools, runner: runner)
    options.kinds = [.png]; options.sampleSeconds = nil; options.pictureTimes = [.seconds(1)]
    let pictures = try ExportPlan(input: movie, asset: pgsAsset, options: options).task(tools: tools, service: service).run(runner, { _ in })
    let expectedPNG = root.appendingPathComponent("sdr-reference.png")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-ss", "1", "-i", movie.path, "-map", "0:v:0",
        "-map_metadata", "-1", "-map_chapters", "-1", "-frames:v", "1", "-compression_level", "3", "-update", "1", expectedPNG.path])
    try expect(pictures.count == 1 && (try Data(contentsOf: pictures[0]) == Data(contentsOf: expectedPNG)),
               "SDR PNG at the selected time matches independent FFmpeg")
    options.kinds = [.rpu, .hevc, .srt]
    let missing = try ExportPlan(input: sup, asset: nil, options: options)
    try expect(missing.items.isEmpty && missing.skipped.count == 3, "missing export types have individual reasons")
    try expect(ExportPlan.autoPictureTimes(duration: 2403.9) == [.seconds(600), .seconds(1201), .seconds(1802)]
               && ExportPlan.autoPictureTimes(duration: 0.3) == [.seconds(0), .seconds(0), .seconds(0)],
               "PNG Auto captures 25%, 50% and 75% of the video in whole seconds")
    let replaced = try Data(contentsOf: movie); try replaced.write(to: movie, options: .atomic)
    options.kinds = [.png]; options.sampleSeconds = nil; options.fps = ""; options.pictureTimes = [.seconds(1)]
    do {
        _ = try ExportPlan(input: movie, asset: pgsAsset, options: options).task(tools: tools, service: service).run(runner, { _ in })
        throw DoviRemuxerError("Stale metadata accepted")
    } catch let error as DoviRemuxerError { try expect(error.message.contains("Reload the file"), "replacement before submission cannot export tracks using stale metadata") }
    try checkMP4Subtitles(root, video: video, tools: tools, service: service, runner: runner)
}

func checkMP4Subtitles(_ root: URL, video: URL, tools: Tools, service: RPUService, runner: ToolRunner) throws {
    let polish = root.appendingPathComponent("polish.srt"), english = root.appendingPathComponent("english.srt")
    try "1\n00:00:00,000 --> 00:00:01,000\n<i>Zażółć gęślą jaźń</i>\n\n".write(to: polish, atomically: true, encoding: .utf8)
    try "1\n00:00:00,000 --> 00:00:01,000\nHello world\n\n".write(to: english, atomically: true, encoding: .utf8)
    let movie = root.appendingPathComponent("Captions.2024.mp4")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", video.path, "-i", polish.path, "-i", english.path,
        "-map", "0:v:0", "-map", "1:s:0", "-map", "2:s:0", "-c:v", "copy", "-c:s", "mov_text",
        "-metadata:s:s:0", "language=pol", "-metadata:s:s:1", "language=eng", movie.path])
    let asset = try Inspector(tools: tools, temp: root).inspect(movie, runner: runner)
    let tracks = asset.tracks.filter { $0.kind == .subtitles }
    try expect(tracks.count == 2 && tracks.allSatisfy { $0.codec == "mov_text" }, "MP4 contains actual timed-text tracks")
    var options = ExportOptions(configuration: Configuration())
    options.tempDirectory = root; options.outputDirectory = root.appendingPathComponent("mp4-subtitles"); options.kinds = [.srt]
    options.srtLanguages = ExportLanguages(["en"])
    let filtered = try ExportPlan(input: movie, asset: asset, options: options)
    try expect(filtered.items.count == 1 && filtered.items[0].track?.language == "eng", "SRT filters include MP4 timed text")
    options.trackIDs = [tracks[0].id]
    let outputs = try ExportPlan(input: movie, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })
    let text = try String(contentsOf: outputs[0], encoding: .utf8)
    try expect(outputs.count == 1 && outputs[0].lastPathComponent.contains(".pl.") && text.contains("Zażółć gęślą jaźń")
               && text.contains("<i>") && text.contains("00:00:00,000 --> 00:00:01,000") && !text.contains("Hello world"),
               "Explicit MP4 track selection converts to UTF-8 SRT with the original text, italics and timing")
}

private func checkTopsubsOutputs(_ root: URL, sources: [(URL, MediaAsset?)], tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    for (source, asset) in sources {
        let folder = root.appendingPathComponent("topsubs-outputs-\(asset == nil)")
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        let service = RPUService(tools: tools, temp: config.tempURL)
        func plan(_ output: TopsubsOutput, _ directory: String, y: Int = 600) throws -> ExportPlan {
            var options = ExportOptions(configuration: config)
            options.kinds = [.topsubs]; options.topsubsOutput = output; options.topsubsLanguages.all = true; options.maximumY = y
            options.outputDirectory = folder.appendingPathComponent(directory)
            return try ExportPlan(input: source, asset: asset, options: options)
        }
        func run(_ output: TopsubsOutput, _ directory: String, y: Int = 600) throws {
            let plan = try plan(output, directory, y: y)
            let existing = Set(plan.outputs.filter { manager.fileExists(atPath: $0.path) })
            try expect(plan.reusableOutputs(in: existing) == existing, "Topsubs \(output) at \(y) have no conflict in \(directory)")
            _ = try plan.task(tools: tools, service: service).run(runner, { _ in })
        }
        func files(_ directory: String) throws -> [String] {
            let items = manager.enumerator(at: folder.appendingPathComponent(directory), includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            return items.filter { !$0.hasDirectoryPath }.map(\.pathExtension).sorted()
        }
        let images = try plan(.images, "images")
        let results = try images.task(tools: tools, service: service).run(runner, { _ in })
        try expect(try files("images") == ["json", "png"] && results.count == 2 && results.allSatisfy { manager.fileExists(atPath: $0.path) },
                   "Topsubs alone keep SUP out of the output")
        try expect(images.reusableOutputs(in: Set(images.outputs)) == Set(images.outputs), "Finished Topsubs can run again")
        // Only the receipts remain after a working files cleanup.
        try manager.removeItem(at: images.items[0].output)
        try expect(images.reusableOutputs(in: Set(images.outputs)) == Set(images.outputs)
                   && images.task(tools: tools, service: service).run(runner, { _ in }) == results, "Topsubs are reused without their working SUP")
        for (output, y) in [(TopsubsOutput.sup, 600), (.imagesAndSUP, 600), (.images, 500), (.images, 600), (.imagesAndSUP, 500)] {
            try run(output, "images", y: y)
        }
        try run(.imagesAndSUP, "second"); try run(.images, "images"); try run(.images, "second")
        if asset != nil {
            let copied = Mutex(false)
            _ = try plan(.sup, "copied").task(tools: tools, service: service).run(runner) { event in
                if event.stage == localized("Stream export") { copied.withLock { $0 = true } }
            }
            try expect(try files("copied") == ["sup"] && !copied.withLock { $0 }, "A recorded SUP is copied without reading the source again")
        }
        let foreign = try plan(.images, "foreign")
        try manager.createDirectory(at: foreign.outputs[0], withIntermediateDirectories: true)
        try Data().write(to: foreign.outputs[0].appendingPathComponent("picture.png"))
        try expect(foreign.reusableOutputs(in: Set(foreign.outputs)).isEmpty, "An unrelated image folder is a conflict")
        let interrupted = try plan(.images, "interrupted"), index = interrupted.outputs[0].appendingPathComponent(TopsubsIndex.filename)
        _ = try interrupted.task(tools: tools, service: service).run(runner, { _ in })
        try manager.removeItem(at: index)
        try manager.removeItem(at: images.items[0].output)
        try run(.imagesAndSUP, "interrupted")
        try expect(manager.fileExists(atPath: index.path), "Another mode finishes interrupted Topsubs")
        _ = try plan(.sup, "sup").task(tools: tools, service: service).run(runner, { _ in })
        try expect(try files("sup") == ["sup"], "SUP alone creates no images")
    }
    print("✓ Topsubs export images, SUP or both.")
}
