import Foundation
import Synchronization
import DoviRemuxerCore

func checkRemuxRPU(_ root: URL, felMovie: URL? = nil) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    let service = RPUService(tools: tools, temp: root)
    let fixture = try RPUFixtures.file("profile8.bin")
    let repeated = try service.sync(fixture, baseFrames: 48, shift: 0, runner: runner)
    let bad = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-0":false,"1-3":true,"45-47":true},"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
    func run(_ tool: String, _ args: [String]) throws -> Data {
        try runner.run(ToolCommand(tools[tool], args), job: "Remux RPU check", stage: "Fixture", capture: true)
    }
    let raw = root.appendingPathComponent("base.hevc"), dv = root.appendingPathComponent("dv.hevc")
    // Keep borders exact even when the allowed non-black pixel count rounds down to zero.
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=white:size=56x40:rate=24", "-vf", "pad=64:48:4:4:black", "-frames:v", "48", "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=12:min-keyint=12:scenecut=0:lossless=1", "-f", "hevc", raw.path])
    _ = try run("dovi_tool", ["inject-rpu", "-r", bad.path, "-o", dv.path, raw.path])
    let audio = root.appendingPathComponent("audio.m4a")
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "2", "-c:a", "aac", audio.path])
    let source = root.appendingPathComponent("Film.2025.2160p.mkv")
    _ = try run("mkvmerge", ["-o", source.path, "--default-duration", "0:24fps", "--language", "0:pl-PL", "=" + dv.path, audio.path])
    var config = Configuration(); config.tempDirectory = root.path; config.createSubfolder = false
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
    request.options.outputDirectory = root.appendingPathComponent("out")
    request.options.format = .mkv
    let logs = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { logs.withLock { $0.append(event) } } }
    let job = RemuxJob(tools: tools, runner: runner, service: service)
    let conflictingSRT = root.appendingPathComponent("conflict.pl.srt")
    try Data("1\n00:00:00,000 --> 00:00:01,000\nOriginal\n".utf8).write(to: conflictingSRT)
    var blocked = request
    blocked.tracks.append(Subtitles.track(at: conflictingSRT))
    blocked.options.filename = "Blocked"; blocked.options.rpu.enabled = true
    let blockedPlan = try blocked.plan(), blockedSidecar = blockedPlan.subtitles[0].destination
    try FileManager.default.createDirectory(at: blockedSidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Different existing SRT".utf8).write(to: blockedSidecar)
    do {
        _ = try job.run(blocked, log: log)
        throw NSError(domain: "Fix RPU sidecar conflict accepted", code: 1)
    } catch is RemuxConflict {}
    try expect(logs.withLock { $0.isEmpty }, "An existing sidecar conflict stops Fix RPU before any media tool runs")
    let normal = try job.run(request, log: log)
    try expect(logs.withLock { !$0.contains { $0.tool == "dovi_tool" } } && normal.rpuOutput == nil, "Disabled fixes never read RPU")
    try request.plan().checkExistingOutput()
    var reconstructed = request
    reconstructed.options.outputDirectory = URL(fileURLWithPath: request.options.outputDirectory.path, isDirectory: false)
    reconstructed.options.tempDirectory = URL(fileURLWithPath: request.options.tempDirectory.path, isDirectory: false)
    try reconstructed.plan().checkExistingOutput()
    let normalStamp = try FileStamp(normal.output)
    let execution = try RemuxExecution(plan: request.identifyForMKV(tools: tools, runner: runner).plan(), tools: tools)
    try expect(execution.commands.map(\.executable) == [tools["mkvmerge"]],
               "Command previews expose the MKV mux without internal application tagging")
    try FileManager.default.removeItem(at: AppDataStorage.directory(source: request.asset.url, kind: "remux|" + execution.folder.path, recovery: true).appendingPathComponent("state.json"))
    logs.withLock { $0.removeAll() }
    _ = try job.run(request, log: log)
    try expect(try FileStamp(normal.output) == normalStamp && !logs.withLock { $0.contains { $0.message.contains(" -o ") } },
               "A verified receipt restores a published movie when the command checkpoint is unavailable")
    var changedSettings = request; changedSettings.options.title = "A different title"
    do { try changedSettings.plan().checkExistingOutput(); throw NSError(domain: "Mismatched output settings accepted", code: 1) }
    catch is RemuxConflict { }
    request.options.rpu.enabled = true; request.options.rpu.fixL6 = false
    request.options.rpu.firstCut = false; request.options.rpu.edgeCuts = false
    request.options.rpu.lastCut = false
    request.options.filename = "Empty fixes"; logs.withLock { $0.removeAll() }
    _ = try job.run(request, log: log)
    try expect(logs.withLock { !$0.contains { $0.tool == "dovi_tool" } } && (try request.plan().rpuOutput) == nil, "Empty effective fixes skip all RPU work despite Save RPU")
    for (offset, expected) in [(2, [0, 3, 4, 5, 47]), (-2, [0, 1, 43, 44, 45])] {
        var shifted = request
        shifted.options.rpu.offset = offset
        shifted.options.rpu.saveRPU = false
        shifted.options.filename = "Offset \(offset)"
        let result = try job.run(shifted, log: log)
        let embedded = try service.extract(result.output, runner: runner)
        try expect(try service.cuts(embedded, runner: runner).frames == expected
                   && service.summary(embedded, runner: runner).frames == 48, "Offset alone shifts embedded RPU and keeps clean edges")
        shifted.options.sampleSeconds = 1
        try expect(try !shifted.plan().fixesRPU, "Samples ignore the retained offset")
    }
    var lastCutOnly = request
    lastCutOnly.options.sampleSeconds = 1
    lastCutOnly.options.rpu.lastCut = true
    logs.withLock { $0.removeAll() }
    let lastCutSample = try job.run(lastCutOnly, log: log)
    try expect(lastCutSample.rpuOutput == nil && logs.withLock { !$0.contains { $0.tool == "dovi_tool" } },
               "Removing the source's last cut alone requires no RPU work for a Sample")
    request.options.rpu.fixL6 = true; request.options.rpu.firstCut = true; request.options.rpu.edgeCuts = true
    request.options.rpu.l5 = .constant; request.options.rpu.area = ActiveArea(top: 4, bottom: 4, left: 4, right: 4)
    request.options.rpu.lastCut = true
    request.options.filename = "Fixed movie"; logs.withLock { $0.removeAll() }
    try checkRemuxOriginalProfile(root, request: request, tools: tools, runner: runner)
    try checkRemuxReplacementFrameRate(root, request: request, rpu: bad, tools: tools, runner: runner, service: service)
    try checkRemuxWorkingPreview(root, request: request, tools: tools)
    try checkRemuxWorkingPublication(root, request: request, tools: tools, runner: runner)
    try checkPreparedRemuxPublication(root, source: dv, tools: tools, runner: runner)
    try checkRemuxResultPublication(root, request: request, tools: tools, runner: runner)
    try checkRemuxSharedRead(root, request: request, tools: tools, runner: runner)
    let fixed = try job.run(request, log: log)
    try checkRemuxVideoProperties(root, request: request, tools: tools, job: job)
    try checkRemuxDVCompatibility(root, request: request, tools: tools, job: job)
    try checkRemuxFractionalStart(root, request: request, tools: tools, job: job)
    try checkRemuxNegativeTimestamps(root, request: request, tools: tools, job: job)
    try checkSharedRemuxHEVC(root, request: request, tools: tools)
    try checkDeletedFixedRemux(root, request: request, tools: tools)
    try checkSampleRemuxEndingCuts(root, rpu: repeated, tools: tools, runner: runner, service: service)
    try checkRemuxLongGOPSample(root, rpu: repeated, tools: tools, runner: runner, service: service)
    try checkTransportVideoChanges(root, tools: tools, runner: runner, service: service, fixture: fixture)
    let identified = try JSONSerialization.jsonObject(with: run("mkvmerge", ["-J", fixed.output.path])) as? [String: Any]
    let videoTrack = (identified?["tracks"] as? [[String: Any]])?.first(where: { $0["type"] as? String == "video" })
    let videoProperties = videoTrack?["properties"] as? [String: Any]
    try expect(videoProperties?["language_ietf"] as? String == "pl-PL",
               "Fix RPU preserves the regional language tag through its raw replacement")
    let sidecar = fixed.rpuOutput!
    try expect(sidecar.lastPathComponent == "Film.2025.2160p.mkv.Fixed.bin" && FileManager.default.fileExists(atPath: sidecar.path), "Fixed sidecar retains the full source filename")
    let exported = try service.extract(fixed.output, runner: runner)
    try expect(try Data(contentsOf: exported) == Data(contentsOf: sidecar), "Sidecar is exactly the RPU injected into the resulting movie")
    try checkRemuxRPUInputReuse(root, request: request, job: job)
    try checkRemuxAttachmentRecovery(root, request: request, job: job, tools: tools)
    let summary = try service.summary(exported, runner: runner)
    try expect(summary.profile == 8 && summary.frames == 48, "Fixes preserve DV profile and video length")
    let area = try service.activeArea(exported, runner: runner).segments(frames: 48)
    try expect(area.count == 1 && area[0].area == ActiveArea(top: 4, bottom: 4, left: 4, right: 4), "Per-source constant L5 reaches the output")
    let cuts = try service.cuts(exported, runner: runner).frames
    try expect(cuts.first == 0 && !cuts.contains(1) && !cuts.contains(2) && !cuts.contains(46) && !cuts.contains(47), "First, edge and final-cut fixes reach the output")
    let l6 = try service.level6(exported, runner: runner)
    try expect(!l6.variable && l6.value.complete, "Automatic L6 produces complete constant metadata")
    func timestamps(_ file: URL, stream: String = "v:0") throws -> [Double] {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", stream, "-show_packets", "-show_entries", "packet=pts_time", "-of", "json", file.path])
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        return (json["packets"] as! [[String: Any]]).compactMap { ($0["pts_time"] as? String).flatMap(Double.init) }.sorted()
    }
    try expect(try timestamps(normal.output) == timestamps(fixed.output), "RPU injection retains the ordinary Remux video timestamps")
    let stamp = try FileStamp(fixed.output); logs.withLock { $0.removeAll() }
    try request.plan().checkExistingOutput()
    let restoredRequest = RemuxRequest(asset: request.asset,
        tracks: try JSONDecoder().decode([Track].self, from: JSONEncoder().encode(request.tracks)),
        options: try JSONDecoder().decode(RemuxOptions.self, from: JSONEncoder().encode(request.options)))
    try restoredRequest.plan().checkExistingOutput()
    _ = try job.run(request, log: log)
    try expect(logs.withLock { $0.isEmpty } && (try FileStamp(fixed.output)) == stamp, "Completed fixed remux resumes without tools or recreating removed HEVC")
    var noOp = request
    noOp.asset = try Inspector(tools: tools, temp: root).inspect(fixed.output, runner: runner)
    noOp.tracks = TrackSelection.apply(to: noOp.asset.tracks, audioLanguages: [], srtLanguages: [])
    noOp.options.filename = "Already fixed"; logs.withLock { $0.removeAll() }
    _ = try job.run(noOp, log: log)
    try expect(logs.withLock { !$0.contains { $0.tool == "dovi_tool" && ($0.message.contains("inject-rpu") || $0.message.contains("editor")) } }, "Already matching L5/L6/cuts do not edit or inject RPU")
    var withOriginal = request
    withOriginal.options.filename = "External Original"
    withOriginal.options.outputDirectory = root.appendingPathComponent("Original sidecar output")
    let original = source.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(source))
    let extraCut = !cuts.contains(12)
    let unrelated = try service.edit(exported, json: Data(#"{"scene_cuts":{"12-12":\#(extraCut)}}"#.utf8), runner: runner)
    try FileManager.default.copyItem(at: unrelated, to: original)
    let originalStamp = try FileStamp(original)
    let withSidecar = try job.run(withOriginal)
    let embedded = try service.extract(withSidecar.output, runner: runner)
    try expect(try service.cuts(embedded, runner: runner).frames == cuts
               && Data(contentsOf: withSidecar.rpuOutput!) == Data(contentsOf: embedded)
               && FileStamp(original) == originalStamp,
               "Fix RPU edits the embedded metadata and preserves the unrelated sidecar")
    try withOriginal.plan().checkExistingOutput()
    try FileManager.default.removeItem(at: original)
    try withOriginal.plan().checkExistingOutput()

    var originals = ExportOptions(configuration: config)
    originals.kinds = [.rpu]
    originals.tempDirectory = root.appendingPathComponent("moved-original-working")
    originals.outputDirectory = root.appendingPathComponent("published-original")
    let exportService = RPUService(tools: tools, temp: originals.tempDirectory)
    let exportPlan = try ExportPlan(input: fixed.output, asset: noOp.asset, options: originals)
    let savedOriginal = try exportPlan.task(tools: tools, service: exportService).run(runner) { _ in }[0]
    let movedOriginal = fixed.output.deletingLastPathComponent().appendingPathComponent(savedOriginal.lastPathComponent)
    noOp.options.tempDirectory = originals.tempDirectory
    for (name, move) in [("Other export directory", false), ("Moved Original", true)] {
        if move { try FileManager.default.moveItem(at: savedOriginal, to: movedOriginal) }
        noOp.options.outputDirectory = root.appendingPathComponent(name)
        noOp.options.filename = name
        logs.withLock { $0.removeAll() }
        let reused = try RemuxJob(tools: tools, runner: runner, service: exportService).run(noOp, log: log)
        try expect(try Data(contentsOf: reused.rpuOutput!) == Data(contentsOf: move ? movedOriginal : savedOriginal)
                   && logs.withLock { !$0.contains {
                       $0.message.contains("extract-rpu") || $0.message.contains("inject-rpu") || $0.stage == "HEVC"
                   } }, "A matching Export Original bypasses video preparation: \(name)")
    }
    request.options.format = .mp4; request.options.outputDirectory = root.appendingPathComponent("mp4")
    let mp4 = try job.run(request)
    try expect(try Inspector(tools: tools, temp: root).inspect(mp4.output, runner: runner).tracks.first?.language == "pol",
               "Fix RPU preserves the video language through the MP4 preparation stage")
    let mp4RPU = try service.extract(mp4.output, runner: runner)
    try expect(try service.summary(mp4RPU, runner: runner).profile == 8 && service.summary(mp4RPU, runner: runner).frames == 48, "MP4 fixes preserve DV configuration and length")
    let originalTimes = try timestamps(normal.output), mp4Times = try timestamps(mp4.output)
    try expect(originalTimes.count == mp4Times.count && zip(originalTimes, mp4Times).allSatisfy { abs($0 - $1) < 0.0011 }, "MP4 preserves video presentation times within Matroska timebase rounding")
    request.options.sampleSeconds = 0.5; request.options.outputDirectory = root.appendingPathComponent("sample")
    let sample = try job.run(request)
    let sampleRPU = try service.extract(sample.output, runner: runner)
    try expect(try Data(contentsOf: sampleRPU) == Data(contentsOf: sample.rpuOutput!), "Sample sidecar exactly matches the final sample video RPU")
    let sampleCount = try service.summary(sampleRPU, runner: runner).frames
    try expect(sampleCount >= 12 && sampleCount < 24, "MP4 sample stays bounded with stream-copy B-frame rounding")
    request.options.format = .mkv; request.options.outputDirectory = root.appendingPathComponent("sample-mkv")
    let mkvSample = try job.run(request)
    let mkvSampleRPU = try service.extract(mkvSample.output, runner: runner)
    try expect(try Data(contentsOf: mkvSampleRPU) == Data(contentsOf: mkvSample.rpuOutput!), "MKV sample sidecar exactly matches keyframe-trimmed output")
    let variableTimes = root.appendingPathComponent("variable-times.txt")
    let variableLines = (0..<48).map { index -> String in
        let milliseconds = 375.0 + Double(index) * (1000.0 / 24.0)
        return String(milliseconds + (index >= 24 ? 100.0 : 0.0))
    }
    try ("# timestamp format v2\n" + variableLines.joined(separator: "\n") + "\n").write(to: variableTimes, atomically: true, encoding: .utf8)
    let shifted = root.appendingPathComponent("Offset VFR.mkv")
    _ = try run("mkvmerge", ["-o", shifted.path, "--timestamps", "0:" + variableTimes.path, "--default-duration", "0:24fps", "=" + dv.path, audio.path])
    request.asset = try Inspector(tools: tools, temp: root).inspect(shifted, runner: runner)
    request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
    request.options.sampleSeconds = nil; request.options.filename = "VFR fixed"
    var unchanged = request; unchanged.options.rpu.enabled = false; unchanged.options.filename = "VFR ordinary"
    let ordinaryVFR = try job.run(unchanged)
    let fixedVFR = try job.run(request)
    try expect(try zip(timestamps(ordinaryVFR.output), variableLines).allSatisfy { abs($0 - Double($1)! / 1000) < 0.0011 },
               "An ordinary remux keeps the source's video offset and variable frame intervals")
    try expect(try timestamps(ordinaryVFR.output) == timestamps(fixedVFR.output)
               && timestamps(ordinaryVFR.output, stream: "a:0") == timestamps(fixedVFR.output, stream: "a:0"), "MKV fixes retain a nonzero video offset and variable frame intervals")

    var reuseConfiguration = config
    reuseConfiguration.tempDirectory = root.appendingPathComponent("VFR export and reuse work").path
    var exportOptions = ExportOptions(configuration: reuseConfiguration)
    exportOptions.outputDirectory = root.appendingPathComponent("VFR export")
    exportOptions.kinds = [.hevc]; exportOptions.layers = [.combined]
    let export = try ExportPlan(input: shifted, asset: request.asset, options: exportOptions)
    let reuseService = RPUService(tools: tools, temp: reuseConfiguration.tempURL)
    let publishedHEVC = try export.task(tools: tools, service: reuseService).run(runner, { _ in })[0]
    let fullHEVC = shifted.deletingLastPathComponent().appendingPathComponent(publishedHEVC.lastPathComponent)
    try FileManager.default.moveItem(at: publishedHEVC, to: fullHEVC)
    let fullStamp = try FileStamp(fullHEVC)
    var reuse = request
    reuse.options.tempDirectory = reuseConfiguration.tempURL
    reuse.options.outputDirectory = root.appendingPathComponent("VFR reuse")
    logs.withLock { $0.removeAll() }
    let reusedVFR = try RemuxJob(tools: tools, runner: runner, service: reuseService).run(reuse, log: log)
    let commands = logs.withLock { $0.map(\.message) }
    let timing = commands.filter { $0.contains("-f framecrc") }
    try expect(timing.count == 1 && !timing[0].contains("-f hevc")
               && commands.contains { $0.contains("inject-rpu") && $0.contains(fullHEVC.path) },
               "Fix RPU captures source timestamps and uses Full HEVC moved beside the source")
    try expect(try FileStamp(fullHEVC) == fullStamp
               && Data(contentsOf: reusedVFR.rpuOutput!) == Data(contentsOf: fixedVFR.rpuOutput!)
               && timestamps(reusedVFR.output) == timestamps(fixedVFR.output)
               && timestamps(reusedVFR.output, stream: "a:0") == timestamps(fixedVFR.output, stream: "a:0"),
               "Borrowing Full HEVC preserves the export, fixed RPU and A/V timestamps")

    request.options.format = .mp4; request.options.outputDirectory = root.appendingPathComponent("vfr-mp4")
    let mp4VFR = try job.run(request), expectedVFR = try timestamps(ordinaryVFR.output), actualVFR = try timestamps(mp4VFR.output)
    try expect(expectedVFR.count == actualVFR.count && zip(expectedVFR, actualVFR).allSatisfy { abs($0 - $1) < 0.0011 }
               && abs(actualVFR.first! - timestamps(mp4VFR.output, stream: "a:0").first! - 0.375) < 0.035, "MP4 fixes retain video offset and variable frame intervals")

    let delayed = root.appendingPathComponent("Delayed tracks.mkv")
    _ = try run("mkvmerge", ["-o", delayed.path, "--timestamps", "0:" + variableTimes.path,
                             "--default-duration", "0:24fps", "=" + dv.path, "--sync", "0:200", audio.path])
    let hdr10VUI = ["-bsf:v", "hevc_metadata=colour_primaries=9:transfer_characteristics=16:matrix_coefficients=9"]
    let transport = root.appendingPathComponent("Delayed video.ts")
    _ = try run("ffmpeg", ["-v", "error", "-i", delayed.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"] + hdr10VUI + [transport.path])
    for suffix in ["mkv", "mp4"] {
        let unmarked = root.appendingPathComponent("No DV record." + suffix)
        var args = ["-v", "error", "-i", transport.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"]
        if suffix == "mp4" { args += ["-strict", "-2", "-tag:v", "hvc1"] }
        _ = try run("ffmpeg", args + [unmarked.path])
        var restore = request
        restore.asset = try Inspector(tools: tools, temp: root).inspect(unmarked, runner: runner)
        restore.tracks = TrackSelection.apply(to: restore.asset.tracks, audioLanguages: [], srtLanguages: [])
        restore.options.rpu.enabled = false
        restore.options.format = .mp4
        restore.options.filename = "Restored " + suffix
        let result = try job.run(restore)
        let record = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
            "stream_side_data=dv_profile,dv_bl_signal_compatibility_id", "-of", "csv=p=0", result.output.path])
        let original = try service.extract(unmarked, runner: runner), restored = try service.extract(result.output, runner: runner)
        try expect(try String(decoding: record, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "8,1"
                   && Data(contentsOf: original) == Data(contentsOf: restored),
                   "Restoring the DV 8.1 record from \(suffix) leaves RPU bytes intact")
        let direct = result.output.deletingLastPathComponent().appendingPathComponent("Direct \(suffix).mp4")
        _ = try runner.run(try restore.plan().command(to: direct, tools: tools, writingApplication: nil),
                           job: "Remux RPU check", stage: "Timing reference")
        try expect(try timestamps(result.output) == timestamps(direct)
                   && timestamps(result.output, stream: "a:0") == timestamps(direct, stream: "a:0"),
                   "Restoring the DV record keeps the MP4 mux timestamps exactly")

        restore.asset = try Inspector(tools: tools, temp: root).inspect(unmarked, sampleDV: true, runner: runner)
        restore.tracks = TrackSelection.apply(to: restore.asset.tracks, audioLanguages: [], srtLanguages: [])
        restore.options.format = .mkv
        let reference = try restore.identifyForMKV(tools: tools, runner: runner).plan()
        try expect(reference.restoresMKVDV, "Real RPU confirms the MKV repair path for unmarked \(suffix)")
        let referenceOutput = reference.output.deletingLastPathComponent().appendingPathComponent("Unmarked reference \(suffix).mkv")
        _ = try runner.run(try reference.command(to: referenceOutput, tools: tools, writingApplication: nil),
                           job: "Remux RPU check", stage: "Timing reference")
        logs.withLock { $0.removeAll() }
        let repaired = try job.run(restore, log: log)
        let configuration = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
            "stream_side_data=dv_profile,dv_bl_signal_compatibility_id", "-of", "csv=p=0", repaired.output.path])
        let repairedRPU = try service.extract(repaired.output, runner: runner)
        try expect(try String(decoding: configuration, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "8,1"
                   && Data(contentsOf: original) == Data(contentsOf: repairedRPU)
                   && timestamps(repaired.output) == timestamps(referenceOutput)
                   && timestamps(repaired.output, stream: "a:0") == timestamps(referenceOutput, stream: "a:0"),
                   "MKV adds the DV record and retains exact RPU bytes and A/V timestamps from unmarked \(suffix)")
        try expect(logs.withLock { $0.allSatisfy { $0.tool != "dovi_tool" } },
                   "Restoring the MKV record does not extract or manipulate RPU")
        let stamp = try FileStamp(repaired.output)
        logs.withLock { $0.removeAll() }
        _ = try job.run(restore, log: log)
        try expect(try FileStamp(repaired.output) == stamp && logs.withLock { $0.isEmpty }, "MKV repair reuses the completed movie on retry")

        if suffix == "mkv", let video = restore.tracks.firstIndex(where: { $0.kind == .video }) {
            let inspected = restore.tracks[video]
            var unverified = Track(source: inspected.source, index: inspected.index, kind: .video, codec: inspected.codec)
            unverified.dvUncertain = true; unverified.selected = true
            unverified.sourceStamp = inspected.sourceStamp; unverified.frameRate = inspected.frameRate
            restore.tracks[video] = unverified
            restore.options.filename = "Record repair after Fix RPU confirms the profile"
            restore.options.rpu.enabled = true
            restore.options.rpu.l5 = .constant; restore.options.rpu.area = ActiveArea()
            restore.options.rpu.fixL6 = false; restore.options.rpu.firstCut = false
            restore.options.rpu.edgeCuts = false; restore.options.rpu.lastCut = false
            let repair = try job.run(restore, log: log)
            let saved = try service.extract(repair.output, runner: runner)
            try expect(try Data(contentsOf: saved) == Data(contentsOf: original)
                       && timestamps(repair.output) == timestamps(referenceOutput)
                       && logs.withLock { events in
                           events.contains { $0.stage == "HEVC" && $0.level == .command }
                               && !events.contains { $0.stage == "Restore MKV Dolby Vision"
                                   || $0.stage == "Fix RPU" && $0.level == .reused
                                   || $0.level == .command && $0.message.contains("inject-rpu") }
                       }, "Fix RPU repairs the newly confirmed DV record directly and keeps RPU and timing unchanged")
        }
    }
    let lateAudio = root.appendingPathComponent("Delayed audio.mkv")
    _ = try run("mkvmerge", ["-o", lateAudio.path, "--timestamps", "0:" + variableTimes.path,
                             "--default-duration", "0:24fps", "=" + dv.path, "--sync", "0:650", audio.path])
    let lateTransport = root.appendingPathComponent("Delayed audio.m2ts")
    let lateMP4 = root.appendingPathComponent("Delayed audio.mp4")
    for output in [lateTransport, lateMP4] {
        var args = ["-v", "error", "-i", lateAudio.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"]
        if output == lateMP4 { args += ["-tag:v", "hvc1"] }
        else { args += ["-c:a", "ac3", "-mpegts_m2ts_mode", "1"] + hdr10VUI }
        _ = try run("ffmpeg", args + [output.path])
    }
    for source in [transport, lateTransport, lateMP4] {
        let sourceOffset = source == transport ? 0.175 : -0.275
        var fixed = request
        fixed.asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
        fixed.tracks = TrackSelection.apply(to: fixed.asset.tracks, audioLanguages: [], srtLanguages: [])
        let formats: [OutputFormat] = source == transport ? [.mkv, .mp4, .auto] : [.mkv, .mp4]
        for format in formats {
            fixed.options.format = format
            fixed.options.outputDirectory = root.appendingPathComponent("PTS-\(source.lastPathComponent)-\(format.rawValue)")
            fixed.options.filename = "Fixed"
            if format == .auto, let video = fixed.tracks.firstIndex(where: { $0.kind == .video }) {
                fixed.tracks[video].dvProfile = nil
                fixed.tracks[video].dvUncertain = true
            }
            var ordinary = fixed; ordinary.options.rpu.enabled = false; ordinary.options.filename = "Ordinary"
            let before = try ordinary.identifyForMKV(tools: tools, runner: runner).plan()
            try FileManager.default.createDirectory(at: fixed.options.outputDirectory, withIntermediateDirectories: true)
            // Timing reference from the ordinary mux command, even when it cannot signal DV from TS in MP4.
            let command = try before.command(to: before.output, tools: tools, writingApplication: nil)
            _ = try runner.run(command, job: "Remux RPU check", stage: "Timing reference")
            let after = try job.run(fixed)
            let beforeAudio = try timestamps(before.output, stream: "a:0"), afterAudio = try timestamps(after.output, stream: "a:0")
            let beforeVideo = try timestamps(before.output), afterVideo = try timestamps(after.output)
            let expectedOffset = beforeVideo.first! - beforeAudio.first!
            let actualOffset = afterVideo.first! - afterAudio.first!
            let audioShift = afterAudio.first! - beforeAudio.first!
            // Encoder delay can move the first audio packet by a frame.
            try expect(abs(expectedOffset - sourceOffset) < 0.035 && abs(expectedOffset - actualOffset) < 0.0011,
                       "\(source.lastPathComponent) to \(format.rawValue) retains A/V offset: expected \(expectedOffset), got \(actualOffset)")
            try expect(beforeVideo.count == afterVideo.count && zip(beforeVideo, afterVideo).allSatisfy { abs($1 - $0 - audioShift) < 0.0011 },
                       "\(source.lastPathComponent) to \(format.rawValue) retains the video timeline relative to audio")
            if source == transport || source == lateTransport, format == .mp4 {
                ordinary.options.filename = "Transport DV"
                logs.withLock { $0.removeAll() }
                let result = try job.run(ordinary, log: log)
                let probe = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                    "stream_side_data=dv_profile,dv_bl_signal_compatibility_id", "-of", "csv=p=0", result.output.path])
                let video = try timestamps(result.output), audio = try timestamps(result.output, stream: "a:0")
                let originalRPU = try service.extract(source, runner: runner), outputRPU = try service.extract(result.output, runner: runner)
                try expect(try String(decoding: probe, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "8,1"
                           && Data(contentsOf: originalRPU) == Data(contentsOf: outputRPU),
                           "Ordinary \(source.pathExtension) to MP4 writes the DV 8.1 record and preserves the original RPU")
                try expect(video == beforeVideo && audio == beforeAudio,
                           "Ordinary \(source.pathExtension) to MP4 preserves A/V timestamps and the selected tracks")
                try expect(logs.withLock { $0.filter { $0.tool == "mkvmerge" }.allSatisfy { $0.stage == "DV configuration" } },
                           "Transport remux only uses mkvmerge for the short DV record sample")
                if source == lateTransport {
                    ordinary.options.sampleSeconds = 0.5
                    let sample = try job.run(ordinary)
                    let sampleVideo = try timestamps(sample.output)
                    let direct = sample.output.deletingLastPathComponent().appendingPathComponent("Direct sample.mp4")
                    _ = try runner.run(try ordinary.plan().command(to: direct, tools: tools, writingApplication: nil),
                                       job: "Remux RPU check", stage: "Sample timing reference")
                    let expectedSample = try timestamps(direct)
                    try expect(!sampleVideo.isEmpty && sampleVideo.count == expectedSample.count
                               && zip(sampleVideo, expectedSample).allSatisfy { abs($0 - $1) < 0.00015 },
                               "M2TS to MP4 includes the same video frames as a direct FFmpeg sample")
                }
            }
        }
    }

    for format in [HybridOutput.mkv, .mp4] {
        var options = HybridOptions(input: shifted, configuration: config)
        options.useDonorRPU = false; options.output = format
        options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2, bottom: 2, left: 2, right: 2)
        options.remux.outputDirectory = root.appendingPathComponent("Hybrid VFR " + format.rawValue)
        let commands = Mutex<[String]>([])
        if format == .mkv {
            let initial = try HybridPlan(base: shifted, asset: request.asset, tracks: request.tracks, options: options)
            let stopped = ToolRunner(), savedFiles = Mutex(0)
            do {
                _ = try HybridJob(plan: initial, tools: tools, service: service, runner: stopped, log: { event in
                    if event.level == .command { commands.withLock { $0.append(event.message) } }
                    if event.stage == "Base HEVC", event.level == .success, savedFiles.withLock({ $0 += 1; return $0 }) == 2 {
                        stopped.cancel()
                    }
                }).run()
                throw DoviRemuxerError("Expected Hybrid to stop after saving the Base timeline")
            } catch is CancellationError {}
            options.remux.workingFiles.baseHEVC.location = .custom
            options.remux.workingFiles.baseHEVC.customDirectory = root.appendingPathComponent("New Base working directory").path
            let resumed = try HybridPlan(base: shifted, asset: request.asset, tracks: request.tracks, options: options)
            let key = try resumed.baseHEVCRecipe(resumed.workingRecipe(), losesEL: false), files = try resumed.workingStore().candidates(.baseHEVC, recipe: key)
            try expect(files.first?.verified == true && files.first?.owned == true,
                       "Hybrid can locate owned Base HEVC after a cancelled extraction and working directory change")
        }
        let plan = try HybridPlan(base: shifted, asset: request.asset, tracks: request.tracks, options: options)
        let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: { event in
            if event.level == .command { commands.withLock { $0.append(event.message) } }
        }).run()[0]
        let actual = try timestamps(output)
        try expect(actual.count == expectedVFR.count && zip(expectedVFR, actual).allSatisfy { abs($0 - $1) < 0.0011 },
                   "Hybrid \(format.rawValue) preserves Base presentation times (first video packet \(String(describing: actual.first)), expected \(String(describing: expectedVFR.first)))")
        let timingCommands = commands.withLock { $0.filter { $0.contains("-f framecrc") } }
        if format == .mkv {
            try expect(timingCommands.count == 1 && timingCommands[0].contains("-f hevc"),
                       "Hybrid extracts HEVC and records its timeline in the same pass")
        } else {
            try expect(timingCommands.isEmpty, "Hybrid reuses the saved timeline when changing the output format")
        }
    }
    request.options.outputDirectory = root.appendingPathComponent("collision")
    let collision = try request.plan().rpuOutput!
    try FileManager.default.createDirectory(at: collision.deletingLastPathComponent(), withIntermediateDirectories: true)
    let sentinel = Data("Do not overwrite".utf8); try sentinel.write(to: collision)
    logs.withLock { $0.removeAll() }
    do { _ = try job.run(request, log: log); throw DoviRemuxerError("Existing RPU output was not rejected") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("overwrite") && error.message.contains(collision.path), "Collision identifies the protected RPU destination") }
    try expect(try Data(contentsOf: collision) == sentinel && logs.withLock { $0.isEmpty }, "An existing sidecar prevents the job before tool or video work")
    let resumePath = root.appendingPathComponent("resume").path
    request.options.outputDirectory = URL(fileURLWithPath: resumePath); request.options.format = .mkv
    let interrupted = ToolRunner()
    do {
        _ = try RemuxJob(tools: tools, runner: interrupted, service: service).run(request) { event in
            if event.stage == LogStage.mux && event.level == .success { interrupted.cancel() }
        }
        throw DoviRemuxerError("Cancellation was ignored")
    } catch is CancellationError { }
    let interruptedPlan = try request.plan(), published = try FileStamp(interruptedPlan.output)
    try interruptedPlan.checkExistingOutput()
    logs.withLock { $0.removeAll() }
    request.options.outputDirectory = URL(fileURLWithPath: resumePath)
    let resumed = try job.run(request, log: log)
    try expect(try FileStamp(resumed.output) == published && FileManager.default.fileExists(atPath: resumed.rpuOutput!.path), "Cancellation after publishing the movie resumes its missing RPU sidecar without replacing the movie")
    try expect(logs.withLock { !$0.contains { $0.message.contains("inject-rpu") || $0.tool == "mkvmerge" && $0.message.contains(" -o ") } }, "Recovery reuses injection and mux checkpoints")
    let half = try service.sync(fixture, baseFrames: 24, shift: 0, runner: runner)
    func withL6(_ cll: Int, _ fall: Int) throws -> URL {
        try service.edit(half, json: JSONSerialization.data(withJSONObject: ["level6": ["min_display_mastering_luminance": 1, "max_display_mastering_luminance": 1000, "max_content_light_level": cll, "max_frame_average_light_level": fall]]), runner: runner)
    }
    var variableData = try Data(contentsOf: withL6(1200, 400)); variableData.append(try Data(contentsOf: withL6(1000, 500)))
    let variableRPU = root.appendingPathComponent("Variable L6.bin"); try variableData.write(to: variableRPU)
    var fixes = RPUFixOptions(); fixes.l5Mode = .keep; fixes.firstCut = false; fixes.edgeCuts = false
    let constantL6 = try service.fixed(variableRPU, base: variableRPU, donor: nil, options: fixes, runner: runner)
    let constantValues = try service.level6(constantL6.rpu, runner: runner)
    try expect(!constantValues.variable && constantValues.value.max_content_light_level == 1200 && constantValues.value.max_frame_average_light_level == 500, "Variable L6 becomes constant independent maxima even with semantic no-op checks")
    let json = root.appendingPathComponent("Variable L5.json")
    try Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":4,"bottom":4,"left":0,"right":0}],"edits":{"all":0,"24-47":1}}}"#.utf8).write(to: json)
    fixes.l5Mode = .file; fixes.l5File = json; fixes.fixL6 = false
    let variableL5 = try service.fixed(repeated, base: repeated, donor: nil, options: fixes, runner: runner)
    let segments = try service.activeArea(variableL5.rpu, runner: runner).segments(frames: 48)
    try expect(segments.count == 2 && segments[0].area == ActiveArea() && segments[1].area.top == 4, "Per-source JSON retains variable L5 instead of flattening it")
    let naked = try Inspector(tools: tools, temp: root).inspect(dv, runner: runner)
    request.asset = asset; request.tracks = asset.tracks.filter { $0.kind != .video } + naked.tracks
    for i in request.tracks.indices { request.tracks[i].selected = true }
    request.options.outputDirectory = root.appendingPathComponent("raw-input")
    logs.withLock { $0.removeAll() }
    let rawResult = try job.run(request, log: log)
    try expect(logs.withLock { !$0.contains { $0.message.contains("framecrc") } } && FileManager.default.fileExists(atPath: dv.path), "Full raw HEVC is injected directly without demux/copy or removal of the source")
    try expect(try service.summary(service.extract(rawResult.output, runner: runner), runner: runner).frames == 48, "Raw HEVC replacement retains its frame count")
    let hdr = try Inspector(tools: tools, temp: root).inspect(raw, runner: runner)
    request.tracks = hdr.tracks
    request.tracks[0].selected = true; request.tracks[0].dvUncertain = true
    request.options.outputDirectory = root.appendingPathComponent("no-rpu")
    logs.withLock { $0.removeAll() }
    do { _ = try job.run(request, log: log); throw DoviRemuxerError("A source without RPU was accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("initial sample") && error.message.contains("Extract full RPU"), "A sample without RPU reports a remedy without claiming the entire film lacks RPU") }
    try expect(logs.withLock { events in
        let reads = events.filter { $0.tool?.components(separatedBy: " | ").contains("ffmpeg") == true }
        return !reads.isEmpty && reads.allSatisfy { $0.message.contains(" -t ") }
            && !events.contains { $0.message.contains("inject-rpu") }
    }, "Uncertain non-DV video is rejected using only a bounded sample, without full extraction or injection")
    if let felMovie {
        let before = try FileStamp(felMovie), media = try Inspector(tools: tools, temp: root).inspect(felMovie, runner: runner)
        var felConfig = config
        felConfig.findRPUAtSource = false; felConfig.findRPUInOutput = false
        let felService = RPUService(tools: tools, temp: root, configuration: felConfig)
        var export = ExportOptions(configuration: felConfig)
        export.outputDirectory = root.appendingPathComponent("fel-export")
        export.kinds = [.hevc]; export.layers = [.enhancement]
        let layerPlan = try ExportPlan(input: media.url, asset: media, options: export)
        let exportedEL = try layerPlan.task(tools: tools, service: felService).run(runner) { _ in }[0]
        let exportedStamp = try FileStamp(exportedEL)

        var felRequest = BatchRules(configuration: felConfig).request(for: media, subtitles: [])
        felRequest.options.format = .mkv; felRequest.options.outputDirectory = root.appendingPathComponent("fel-output")
        felRequest.options.rpu.enabled = true; felRequest.options.rpu.l5 = .constant
        felRequest.options.rpu.area = ActiveArea(top: 4, bottom: 4)
        logs.withLock { $0.removeAll() }
        let felResult = try RemuxJob(tools: tools, runner: runner, service: felService).run(felRequest, log: log)
        try expect(logs.withLock { events in
            let extracts = events.filter { $0.stage == LogStage.rpuExtraction && $0.message.contains("extract-rpu") }
            return extracts.count == 1 && extracts[0].tool == tools["dovi_tool"].lastPathComponent
                && extracts[0].message.contains(exportedStamp.path)
        }, "Remux extracts the full Original RPU from verified Export EL without rereading the MKV for RPU")
        try expect(try FileStamp(exportedEL) == exportedStamp, "Remux preserves borrowed Export EL")
        let info = try service.summary(service.extract(felResult.output, runner: runner), runner: runner)
        try expect(info.profile == 7 && info.enhancementLayer == "FEL", "Real Profile 7 remains FEL after Remux RPU fixes")
        var layers: [Data] = []
        for (index, input) in [felMovie, felResult.output].enumerated() {
            let el = root.appendingPathComponent("EL-\(index).hevc")
            _ = try runner.pipeline([
                ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
                ToolCommand(tools["dovi_tool"], ["demux", "--el-only", "--el-out", el.path, "-"])
            ], job: "FEL preservation", stage: "EL")
            // dovi_tool puts RPU alongside EL. Compare the enhancement payload, excluding changed RPU NALs.
            let bytes = [UInt8](try Data(contentsOf: el))
            var payload = Data(), start: Int?, index = 0
            while index + 3 < bytes.count {
                let prefix = bytes[index] == 0 && bytes[index + 1] == 0
                    ? (bytes[index + 2] == 1 ? 3 : bytes[index + 2] == 0 && bytes[index + 3] == 1 ? 4 : 0) : 0
                if prefix > 0 {
                    if let start, (bytes[start] >> 1) & 63 != 62 { payload.append(contentsOf: bytes[start..<index]) }
                    start = index + prefix; index += prefix
                } else { index += 1 }
            }
            if let start, (bytes[start] >> 1) & 63 != 62 { payload.append(contentsOf: bytes[start...]) }
            layers.append(payload)
        }
        try expect(!layers[0].isEmpty && layers[0] == layers[1], "Real enhancement layer bytes are unchanged")
        try expect(try FileStamp(felMovie) == before, "Real FEL source remains untouched")
    }
    print("PASS: real Remux RPU fixes, disabled/empty/no-op bypasses, exact sidecar, DV/MKV/MP4 timestamps and checkpoint reuse")
}

/// A certain RPU change reads the source once for RPU and video, with the same result as two separate reads.
private func checkRemuxSharedRead(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    func remux(_ name: String, from movie: URL, format: OutputFormat, extractFirst: Bool) throws -> (plan: RemuxPlan, copies: [String]) {
        let folder = root.appendingPathComponent("shared-read-\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Film.mkv")
        try FileManager.default.copyItem(at: movie, to: source)
        var request = original
        request.asset = try Inspector(tools: tools, temp: folder).inspect(source, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        request.options.tempDirectory = folder.appendingPathComponent("temp")
        request.options.outputDirectory = folder.appendingPathComponent("out")
        request.options.format = format
        let service = RPUService(tools: tools, temp: request.options.tempDirectory)
        if extractFirst { _ = try service.extract(source, runner: runner) }
        let commands = Mutex<[String]>([])
        let plan = try RemuxJob(tools: tools, runner: runner, service: service).run(request) { event in
            if event.level == .command, event.message.contains("-f framecrc") { commands.withLock { $0.append(event.message) } }
        }
        return (plan, commands.withLock { $0 })
    }
    func hash(_ file: URL, _ stream: String) throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", file.path, "-map", "0:" + stream, "-c", "copy", "-f", "framemd5", "-"]),
                       job: "Shared read", stage: "Verify", capture: true)
    }
    for format in [OutputFormat.mkv, .mp4] {
        let shared = try remux("\(format)-once", from: original.asset.url, format: format, extractFirst: false)
        let separate = try remux("\(format)-twice", from: original.asset.url, format: format, extractFirst: true)
        try expect(shared.copies.count == 1 && shared.copies[0].contains("extract-rpu"), "Fix RPU reads RPU and video together: \(shared.copies)")
        try expect(separate.copies.count == 1 && !separate.copies[0].contains("extract-rpu"), "Existing RPU is not extracted again: \(separate.copies)")
        for stream in ["v", "a"] {
            try expect(try hash(shared.plan.output, stream) == hash(separate.plan.output, stream), "One read gives the same \(format) \(stream) packets and timestamps as two")
        }
        try expect(try Data(contentsOf: shared.plan.rpuOutput!) == Data(contentsOf: separate.plan.rpuOutput!), "One read gives the same saved RPU")
        let names = try FileManager.default.subpathsOfDirectory(atPath: shared.plan.request.options.tempDirectory.path)
        try expect(!names.contains { $0.hasSuffix(".hevc") }, "The shared read leaves no video behind: \(names)")
        if format == .mkv {
            let unchanged = try remux("unchanged", from: shared.plan.output, format: format, extractFirst: false)
            try expect(unchanged.copies.isEmpty, "RPU that already matches the rules needs no copy of the video")
        }
    }
}

private func checkRemuxOriginalProfile(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    var configuration = Configuration()
    configuration.tempDirectory = root.appendingPathComponent("wrong-rpu-working").path
    configuration.rpuLocation = .output
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    var request = original
    request.options.tempDirectory = configuration.tempURL
    request.options.outputDirectory = root.appendingPathComponent("wrong-rpu-output")
    let plan = try request.plan()
    let folder = plan.output.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let sidecar = folder.appendingPathComponent(try TemporaryStorage.originalName(request.asset.url))
    let profile5 = try RPUFixtures.file("profile5.bin")
    let wrong = try service.sync(profile5, baseFrames: 48, shift: 0, runner: runner)
    try FileManager.default.copyItem(at: wrong, to: sidecar)
    let wrongStamp = try FileStamp(sidecar)
    let readSidecar = Mutex(false)
    let result = try RemuxJob(tools: tools, runner: runner, service: service).run(request) { event in
        if event.level == .command, event.message.contains(sidecar.path) { readSidecar.withLock { $0 = true } }
    }
    let video = try Inspector(tools: tools, temp: configuration.tempURL).inspect(result.output, runner: runner).tracks.first { $0.kind == .video }
    try expect(video?.dvProfile == 8 && !readSidecar.withLock { $0 } && (try FileStamp(sidecar)) == wrongStamp,
               "Fix RPU reads the embedded profile even when an unrelated sidecar occupies its output path")
}

private func checkRemuxReplacementFrameRate(_ root: URL, request original: RemuxRequest, rpu: URL,
                                            tools: Tools, runner: ToolRunner, service: RPUService) throws {
    let raw = root.appendingPathComponent("Replacement 30.hevc"), dv = root.appendingPathComponent("Replacement 30 DV.hevc")
    func run(_ tool: String, _ arguments: [String]) throws -> Data {
        try runner.run(ToolCommand(tools[tool], arguments), job: "Replacement FPS", stage: "Fixture", capture: true)
    }
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=30", "-frames:v", "48",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
        "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=12:scenecut=0:bframes=0", raw.path])
    let cuts = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-47":true}}"#.utf8), runner: runner)
    try service.inject(cuts, into: raw, output: dv, source: raw, runner: runner)
    _ = try service.extract(dv, sampleSeconds: 1, runner: runner)
    let inspector = Inspector(tools: tools, temp: root)
    let asset = try inspector.inspect(dv, runner: runner)
    guard var video = asset.tracks.first(where: { $0.kind == .video }) else { throw DoviRemuxerError("Missing replacement video") }
    try expect(video.frameRate == "30/1", "The replacement reports a different frame rate from the 24 fps base")
    video.selected = true
    var request = original
    request.tracks = request.tracks.filter { $0.kind != .video } + [video]
    request.options.rpu.saveRPU = true
    let job = RemuxJob(tools: tools, runner: runner, service: service)
    for format in [OutputFormat.mkv, .mp4] {
        request.options.format = format
        request.options.outputDirectory = root.appendingPathComponent("Replacement FPS " + format.rawValue)
        for sample in [false, true] {
            request.options.sampleSeconds = sample ? 1 : nil
            let frames = sample ? 24 : 48
            for fix in [false, true] {
                request.options.rpu.enabled = fix
                request.options.filename = fix ? "Fixed replacement" : "Replacement"
                let result = try job.run(request)
                let data = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_packets",
                                               "-show_entries", "packet=pts_time", "-of", "csv=p=0", result.output.path])
                let times = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Double($0) }.sorted()
                try expect(times.count == frames && abs((times.last ?? 0) - Double(frames - 1) / 24) < 0.0011,
                           "\(format.rawValue) plays the replacement at the base rate with Fix RPU \(fix ? "on" : "off")")
                if sample, fix {
                    guard let sidecar = result.rpuOutput else { throw DoviRemuxerError("Missing replacement sample RPU") }
                    try expect(try service.cuts(sidecar, runner: runner).frames == [0, 23],
                               "RPU fixes use the same frame boundary as the video sample")
                }
            }
        }
    }
    let replaced = root.appendingPathComponent("Replacement with stale RPU.hevc")
    try FileManager.default.copyItem(at: dv, to: replaced)
    let sidecar = root.appendingPathComponent(try TemporaryStorage.originalName(replaced))
    let short = try service.sync(cuts, baseFrames: 24, shift: 0, runner: runner)
    try FileManager.default.copyItem(at: short, to: sidecar)
    let replacement = try inspector.inspect(replaced, runner: runner)
    let tracks = TrackSelection.apply(to: replacement.tracks, audioLanguages: [], srtLanguages: [])
    request.tracks = original.tracks.filter { $0.kind != .video } + tracks
    request.options.outputDirectory = root.appendingPathComponent("Mismatched RPU")
    request.options.format = .mkv
    request.options.sampleSeconds = nil
    request.options.rpu.enabled = true
    let repaired = try job.run(request)
    try expect(try service.summary(repaired.rpuOutput!, runner: runner).frames == 48
               && service.summary(sidecar, runner: runner).frames == 24,
               "Fix RPU reads the full embedded RPU from a replacement HEVC even when a short sidecar exists")

    let counted = root.appendingPathComponent("Video with stale RPU.mp4")
    _ = try run("ffmpeg", ["-v", "error", "-i", original.asset.url.path, "-map", "0:V:0", "-c:v", "copy",
                           "-strict", "-2", "-tag:v", "hvc1", counted.path])
    try FileManager.default.copyItem(at: short, to: root.appendingPathComponent(try TemporaryStorage.originalName(counted)))
    request.asset = try inspector.inspect(counted, runner: runner)
    request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
    request.options.filename = "Fixed original MP4"
    request.options.rpu.l5 = .constant; request.options.rpu.area = ActiveArea()
    request.options.rpu.fixL6 = false; request.options.rpu.firstCut = false
    request.options.rpu.edgeCuts = false; request.options.rpu.lastCut = false
    let countedPlan = try job.run(request)
    try expect(try service.summary(countedPlan.rpuOutput!, runner: runner).frames == 48,
               "Fix RPU compares rules against the complete MP4 RPU even when a short sidecar exists")
}
