import Foundation
import Synchronization
import DoviRemuxerCore

func checkRemuxRPU(_ root: URL) throws {
    let checks = try RemuxRPUChecks(root)
    try checks.checkSkippedFixes()
    try checks.checkFixedMovie()
    try checks.checkMP4AndSamples()
    try checks.checkSidecarCollision()
    try checks.checkSidecarRecovery()
    try checks.checkVariableLevel6()
    try checks.checkRawVideo()
    try checks.checkVideoWithoutRPU()
}

func checkRemuxRPUTiming(_ root: URL) throws {
    let checks = try RemuxRPUChecks(root), request = checks.fixedRequest, tools = checks.tools, runner = checks.runner
    try checkRemuxReplacementFrameRate(root, request: request, rpu: checks.unfixedRPU, tools: tools, runner: runner, service: checks.service)
    try checkRemuxFractionalStart(root, request: request, tools: tools, job: checks.job)
    try checkRemuxNegativeTimestamps(root, request: request, tools: tools, job: checks.job)
    try checks.checkVariableFrameRate()
    let transport = try checks.delayedTransport()
    try checks.checkMissingDVRecord(transport)
    try checks.checkTransportOffsets(transport)
}

func checkRemuxRPUWorkingFiles(_ root: URL, felMovie: URL?) throws {
    let checks = try RemuxRPUChecks(root), request = checks.fixedRequest
    let tools = checks.tools, runner = checks.runner, service = checks.service, rpu = checks.rpu
    try checkRemuxWorkingPreview(root, request: request, tools: tools)
    try checkRemuxWorkingPublication(root, request: request, tools: tools, runner: runner)
    try checkPreparedRemuxPublication(root, source: checks.dv, tools: tools, runner: runner)
    try checkRemuxResultPublication(root, request: request, tools: tools, runner: runner)
    try checkRemuxSharedRead(root, request: request, tools: tools, runner: runner)
    try checkRemuxVideoProperties(root, request: request, tools: tools, job: checks.job)
    try checkRemuxDVCompatibility(root, request: request, tools: tools, job: checks.job)
    try checkSharedRemuxHEVC(root, request: request, tools: tools)
    try checkDeletedFixedRemux(root, request: request, tools: tools)
    try checkSampleRemuxEndingCuts(root, rpu: rpu, tools: tools, runner: runner, service: service)
    try checkRemuxLongGOPSample(root, rpu: rpu, tools: tools, runner: runner, service: service)
    try checkTransportVideoChanges(root, tools: tools, runner: runner, service: service, fixture: checks.fixture)
    if let felMovie { try checks.checkFEL(felMovie) }
}

func checkRemuxP7Conversion(_ root: URL, movie: URL) throws { try RemuxRPUChecks(root).checkP7Conversion(movie) }

/// One DV 8 movie with audio, whose RPU breaks every rule that Fix RPU can repair.
private final class RemuxRPUChecks: Sendable {
    let root: URL, tools: Tools, runner = ToolRunner(), service: RPUService, job: RemuxJob, config: Configuration
    let fixture: URL, rpu: URL, unfixedRPU: URL
    let raw: URL, dv: URL, audio: URL, source: URL, asset: MediaAsset
    /// Fix RPU is off in the first request and every rule is on in the second.
    let request: RemuxRequest, fixedRequest: RemuxRequest
    let logs = Mutex<[LogEvent]>([])
    var log: LogSink { { [self] event in if event.level == .command { logs.withLock { $0.append(event) } } } }

    init(_ root: URL) throws {
        self.root = root
        tools = try Tools(configuration: Configuration())
        service = RPUService(tools: tools, temp: root)
        job = RemuxJob(tools: tools, runner: runner, service: service)
        fixture = try RPUFixtures.file("profile8.bin")
        rpu = try service.sync(fixture, baseFrames: 48, shift: 0, runner: runner)
        unfixedRPU = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-0":false,"1-3":true,"45-47":true},"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
        let tools = tools, runner = runner
        func media(_ tool: String, _ args: [String]) throws {
            _ = try runner.run(ToolCommand(tools[tool], args), job: "Remux RPU check", stage: "Fixture", capture: true)
        }
        raw = root.appendingPathComponent("base.hevc"); dv = root.appendingPathComponent("dv.hevc")
        // Keep borders exact even when the allowed non-black pixel count rounds down to zero.
        try media("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=white:size=56x40:rate=24", "-vf", "pad=64:48:4:4:black", "-frames:v", "48", "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-x265-params", "pools=1:frame-threads=1:log-level=error:keyint=12:min-keyint=12:scenecut=0:lossless=1", "-f", "hevc", raw.path])
        try media("dovi_tool", ["inject-rpu", "-r", unfixedRPU.path, "-o", dv.path, raw.path])
        audio = root.appendingPathComponent("audio.m4a")
        try media("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "2", "-c:a", "aac", audio.path])
        source = root.appendingPathComponent("Film.2025.2160p.mkv")
        try media("mkvmerge", ["-o", source.path, "--default-duration", "0:24fps", "--language", "0:pl-PL", "=" + dv.path, audio.path])
        var config = Configuration(); config.tempDirectory = root.path; config.createSubfolder = false
        asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
        var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
        request.options.outputDirectory = root.appendingPathComponent("out")
        request.options.format = .mkv
        self.config = config
        self.request = request
        request.options.rpu.enabled = true; request.options.rpu.saveRPU = true
        request.options.rpu.fixL6 = true; request.options.rpu.firstCut = true; request.options.rpu.edgeCuts = true
        request.options.rpu.l5 = .constant; request.options.rpu.area = ActiveArea(top: 4, bottom: 4, left: 4, right: 4)
        request.options.rpu.lastCut = true
        request.options.filename = "Fixed movie"
        fixedRequest = request
    }

    func run(_ tool: String, _ args: [String]) throws -> Data {
        try runner.run(ToolCommand(tools[tool], args), job: "Remux RPU check", stage: "Fixture", capture: true)
    }

    func timestamps(_ file: URL, stream: String = "v:0") throws -> [Double] {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", stream, "-show_packets", "-show_entries", "packet=pts_time", "-of", "json", file.path])
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        return (json["packets"] as! [[String: Any]]).compactMap { ($0["pts_time"] as? String).flatMap(Double.init) }.sorted()
    }

    func dvRecord(_ file: URL) throws -> String {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                       "stream_side_data=dv_profile,dv_bl_signal_compatibility_id", "-of", "csv=p=0", file.path])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The last half of the frames is 100 ms late and the first frame starts at 375 ms.
    func variableTimes() throws -> (file: URL, milliseconds: [Double]) {
        let file = root.appendingPathComponent("variable-times.txt")
        let times = (0..<48).map { frame -> Double in
            let start: Double = frame < 24 ? 375 : 475
            return start + Double(frame) * 1000 / 24
        }
        try ("# timestamp format v2\n" + times.map { "\($0)\n" }.joined()).write(to: file, atomically: true, encoding: .utf8)
        return (file, times)
    }

    let hdr10VUI = ["-bsf:v", "hevc_metadata=colour_primaries=9:transfer_characteristics=16:matrix_coefficients=9"]
    func delayedTransport() throws -> URL {
        let delayed = root.appendingPathComponent("Delayed tracks.mkv")
        _ = try run("mkvmerge", ["-o", delayed.path, "--timestamps", "0:" + variableTimes().file.path,
                                 "--default-duration", "0:24fps", "=" + dv.path, "--sync", "0:200", audio.path])
        let transport = root.appendingPathComponent("Delayed video.ts")
        _ = try run("ffmpeg", ["-v", "error", "-i", delayed.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"] + hdr10VUI + [transport.path])
        return transport
    }

    func checkSkippedFixes() throws {
        var request = request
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
    }

    func checkFixedMovie() throws {
        let request = fixedRequest
        logs.withLock { $0.removeAll() }
        let fixed = try job.run(request, log: log)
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
        try expect(try timestamps(source) == timestamps(fixed.output), "RPU injection retains the source video timestamps")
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
    }

    func checkMP4AndSamples() throws {
        var request = fixedRequest
        request.options.format = .mp4; request.options.outputDirectory = root.appendingPathComponent("mp4")
        let mp4 = try job.run(request)
        try expect(try Inspector(tools: tools, temp: root).inspect(mp4.output, runner: runner).tracks.first?.language == "pol",
                   "Fix RPU preserves the video language through the MP4 preparation stage")
        let mp4RPU = try service.extract(mp4.output, runner: runner)
        try expect(try service.summary(mp4RPU, runner: runner).profile == 8 && service.summary(mp4RPU, runner: runner).frames == 48, "MP4 fixes preserve DV configuration and length")
        let originalTimes = try timestamps(source), mp4Times = try timestamps(mp4.output)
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
    }

    func checkVariableFrameRate() throws {
        var request = fixedRequest
        let variableTimes = try variableTimes()
        let shifted = root.appendingPathComponent("Offset VFR.mkv")
        _ = try run("mkvmerge", ["-o", shifted.path, "--timestamps", "0:" + variableTimes.file.path, "--default-duration", "0:24fps", "=" + dv.path, audio.path])
        request.asset = try Inspector(tools: tools, temp: root).inspect(shifted, runner: runner)
        request.tracks = TrackSelection.apply(to: request.asset.tracks, audioLanguages: [], srtLanguages: [])
        request.options.sampleSeconds = nil; request.options.filename = "VFR fixed"
        var unchanged = request; unchanged.options.rpu.enabled = false; unchanged.options.filename = "VFR ordinary"
        let ordinaryVFR = try job.run(unchanged)
        let fixedVFR = try job.run(request)
        try expect(try zip(timestamps(ordinaryVFR.output), variableTimes.milliseconds).allSatisfy { abs($0 - $1 / 1000) < 0.0011 },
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
    }

    func checkMissingDVRecord(_ transport: URL) throws {
        let request = fixedRequest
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
            let original = try service.extract(unmarked, runner: runner), restored = try service.extract(result.output, runner: runner)
            try expect(try dvRecord(result.output) == "8,1"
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
            let repairedRPU = try service.extract(repaired.output, runner: runner)
            try expect(try dvRecord(repaired.output) == "8,1"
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
    }

    func checkTransportOffsets(_ transport: URL) throws {
        let request = fixedRequest
        let lateAudio = root.appendingPathComponent("Delayed audio.mkv")
        _ = try run("mkvmerge", ["-o", lateAudio.path, "--timestamps", "0:" + variableTimes().file.path,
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
                    let video = try timestamps(result.output), audio = try timestamps(result.output, stream: "a:0")
                    let originalRPU = try service.extract(source, runner: runner), outputRPU = try service.extract(result.output, runner: runner)
                    try expect(try dvRecord(result.output) == "8,1"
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
    }

    func checkSidecarCollision() throws {
        var request = fixedRequest
        request.options.outputDirectory = root.appendingPathComponent("collision")
        let collision = try request.plan().rpuOutput!
        try FileManager.default.createDirectory(at: collision.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = Data("Do not overwrite".utf8); try sentinel.write(to: collision)
        logs.withLock { $0.removeAll() }
        do { _ = try job.run(request, log: log); throw DoviRemuxerError("Existing RPU output was not rejected") }
        catch let error as DoviRemuxerError { try expect(error.message.contains("overwrite") && error.message.contains(collision.path), "Collision identifies the protected RPU destination") }
        try expect(try Data(contentsOf: collision) == sentinel && logs.withLock { $0.isEmpty }, "An existing sidecar prevents the job before tool or video work")
    }

    func checkSidecarRecovery() throws {
        var request = fixedRequest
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
    }

    func checkVariableLevel6() throws {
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
    }

    func checkRawVideo() throws {
        var request = fixedRequest
        let naked = try Inspector(tools: tools, temp: root).inspect(dv, runner: runner)
        request.asset = asset; request.tracks = asset.tracks.filter { $0.kind != .video } + naked.tracks
        for i in request.tracks.indices { request.tracks[i].selected = true }
        request.options.outputDirectory = root.appendingPathComponent("raw-input")
        logs.withLock { $0.removeAll() }
        let rawResult = try job.run(request, log: log)
        try expect(logs.withLock { !$0.contains { $0.message.contains("framecrc") } } && FileManager.default.fileExists(atPath: dv.path), "Full raw HEVC is injected directly without demux/copy or removal of the source")
        try expect(try service.summary(service.extract(rawResult.output, runner: runner), runner: runner).frames == 48, "Raw HEVC replacement retains its frame count")
    }

    func checkVideoWithoutRPU() throws {
        var request = fixedRequest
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
    }

    func checkP7Conversion(_ felMovie: URL) throws {
        var config = config
        config.remux.rpu.enabled = true; config.remux.rpu.fixL6 = false; config.remux.rpu.firstCut = false
        config.remux.rpu.edgeCuts = false; config.remux.rpu.lastCut = false
        let felRaw = root.appendingPathComponent("FEL.hevc"), melRaw = root.appendingPathComponent("MEL.hevc"), mel = root.appendingPathComponent("MEL.mkv")
        _ = try run("ffmpeg", ["-v", "error", "-i", felMovie.path, "-map", "0:v:0", "-c", "copy", "-f", "hevc", felRaw.path])
        _ = try run("dovi_tool", ["-m", "1", "convert", felRaw.path, "-o", melRaw.path])
        _ = try run("mkvmerge", ["-o", mel.path, "--default-duration", "0:24000/1001fps", "=" + melRaw.path, audio.path])
        func request(_ movie: URL, _ conversion: P7Conversion, _ name: String) throws -> RemuxRequest {
            var config = config; config.remux.rpu.convertP7 = conversion
            var request = BatchRules(configuration: config).request(for: try Inspector(tools: tools, temp: root).inspect(movie, runner: runner), subtitles: [])
            request.options.outputDirectory = root.appendingPathComponent(name)
            return request
        }
        /// Hashes compressed base layer slices, which needs no decoding.
        func picture(_ file: URL) throws -> [Substring] {
            String(decoding: try run("ffmpeg", ["-v", "error", "-i", file.path, "-map", "0:v:0", "-c", "copy", "-bsf:v", "hevc_mp4toannexb,filter_units=pass_types=0-31", "-f", "framemd5", "-"]), as: UTF8.self)
                .split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.split(separator: ",")[5] }
        }
        func converted(_ request: RemuxRequest) throws -> URL {
            try expect(request.plan().convertsP7 && !request.mp4Problems.contains(localized("Dolby Vision Profile 7")), "The plan announces Profile 8.1")
            let source = request.asset.url
            let output = try RemuxJob(tools: tools, runner: runner, service: service).run(request, log: log).output
            let raw = root.appendingPathComponent(UUID().uuidString + ".hevc"), el = root.appendingPathComponent(UUID().uuidString + ".hevc")
            _ = try run("ffmpeg", ["-v", "error", "-i", output.path, "-map", "0:v:0", "-c", "copy", "-f", "hevc", raw.path])
            _ = try run("ffmpeg", ["-v", "error", "-i", raw.path, "-c", "copy", "-bsf:v", "filter_units=pass_types=63", "-f", "hevc", el.path])
            let pictures = try picture(output), original = try picture(source)
            try expect(try dvRecord(output) == "8,1" && ((try? Data(contentsOf: el))?.isEmpty ?? true), "Converted output is Profile 8.1 without EL")
            // A copied sample ends in decoding order, so its last pictures can come from slightly later in the movie.
            try expect(request.options.sampleSeconds == nil ? pictures == original : pictures.count > 20 && Set(pictures).isSubset(of: original),
                       "Conversion keeps base layer pictures of \(output.lastPathComponent)")
            let rpu = try service.extract(output, runner: runner)
            if request.options.sampleSeconds == nil {
                let expected = try service.edit(service.extract(source, runner: runner), json: Data(#"{"mode":2}"#.utf8), runner: runner)
                try expect(try Data(contentsOf: rpu) == Data(contentsOf: expected), "Conversion changes only what dovi_tool mode 2 changes")
                try expect(pictures.count == service.summary(rpu, runner: runner).frames, "Every picture has its RPU")
            }
            return output
        }
        let fel = try request(felMovie, .mel, "p7-fel-kept")
        try expect(fel.chosen.video?.enhancementLayer == "FEL" && !fel.plan().fixesRPU && fel.resolvedFormat == .mkv
                   && fel.mp4Problems.contains(localized("Dolby Vision Profile 7")), "MEL only leaves a FEL movie in Profile 7")
        // An older MediaInfo does not name the layer, so the RPU decides at Run.
        var unnamed = fel
        for index in unnamed.tracks.indices { unnamed.tracks[index].enhancementLayer = nil }
        try expect(unnamed.plan().fixesRPU && !unnamed.plan().convertsP7, "An unknown layer is checked at Run")
        try expect(try dvRecord(RemuxJob(tools: tools, runner: runner, service: service).run(unnamed, log: log).output).hasPrefix("7,"), "FEL found at Run stays Profile 7")
        let mkv = try converted(request(felMovie, .all, "p7-mkv"))
        try expect(try zip(timestamps(mkv), timestamps(felMovie)).allSatisfy { abs($0 - $1) < 0.002 }, "Conversion keeps video timestamps")
        try checkOneRead([("fel", felMovie, .off), ("fel-p81", felMovie, .all), ("mel", mel, .off), ("mel-p81", mel, .mel), ("p8", mkv, .off)], request: request)
        var sample = try request(felMovie, .all, "p7-sample"); sample.options.sampleSeconds = 1
        _ = try converted(sample)
        let melRequest = try request(mel, .mel, "p7-mel")
        try expect(melRequest.chosen.video?.enhancementLayer == "MEL" && melRequest.resolvedFormat == .mp4, "MEL without lossless audio uses MP4 automatically")
        _ = try converted(melRequest)
        // Without a named layer only the RPU shows that BL alone is needed, so BL+EL must not be copied first.
        var unnamedMEL = try request(mel, .mel, "p7-mel-unnamed")
        for index in unnamedMEL.tracks.indices { unnamedMEL.tracks[index].enhancementLayer = nil }
        unnamedMEL.options.rpu.l5 = .constant; unnamedMEL.options.rpu.area = ActiveArea(top: 20, bottom: 20)
        unnamedMEL.options.tempDirectory = root.appendingPathComponent("p7-mel-unnamed-work")
        let unnamedOutput = try RemuxJob(tools: tools, runner: runner, service: RPUService(tools: tools, temp: unnamedMEL.options.tempDirectory)).run(unnamedMEL, log: log).output
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: unnamedMEL.options.tempDirectory.path).filter { $0.hasSuffix(".hevc") }
        try expect(try dvRecord(unnamedOutput) == "8,1" && leftovers.isEmpty, "MEL found at Run leaves no video copy: \(leftovers)")
        _ = try converted(request(felRaw, .all, "p7-raw"))

        func hybrid(_ base: URL, donor: URL? = nil, whole: Bool = true, _ conversion: P7Conversion, _ name: String) throws -> (output: URL, kind: HybridOutput) {
            let asset = try Inspector(tools: tools, temp: root).inspect(base, runner: runner)
            var options = HybridOptions(input: base, configuration: config)
            options.useDonorRPU = donor != nil; options.wholeRPU = donor != nil && whole; options.sync = .manual
            options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
            options.fix.convertP7 = conversion
            options.remux.outputDirectory = root.appendingPathComponent(name); options.remux.createSubfolder = false
            let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: asset.tracks, options: options)
            let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: log).run()[0]
            return (output, plan.resolvedOutput)
        }
        func expectConverted(_ output: URL, rpu source: URL, picture base: URL) throws {
            let expected = try service.edit(service.extract(source, runner: runner), json: Data(#"{"mode":2}"#.utf8), runner: runner)
            try expect(try dvRecord(output) == "8,1" && picture(output) == picture(base)
                       && Data(contentsOf: service.extract(output, runner: runner)) == Data(contentsOf: expected), "Hybrid \(output.lastPathComponent) is Profile 8.1")
        }
        let kept = root.appendingPathComponent("p7-hybrid-kept")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let sidecar = try kept.appendingPathComponent(TemporaryStorage.originalName(felMovie))
        try FileManager.default.copyItem(at: service.extract(mel, runner: runner), to: sidecar)
        // New tools start without the metadata read earlier in the session.
        let unread = try RPUService(tools: Tools(configuration: config), temp: root.appendingPathComponent("p7-unread"), configuration: config)
        try expect(try unread.existingOriginal(felMovie, outputDirectory: kept, runner: runner) == nil, "A MEL Original RPU is rejected for FEL without cached metadata")
        try expect(try dvRecord(hybrid(felMovie, .mel, "p7-hybrid-kept").output).hasPrefix("7,"),
                   "MEL only keeps FEL even with a mismatched MEL Original RPU in the output directory")
        for (suffix, input) in [("Final.bin", sidecar), ("Mux.mkv", mel)] {
            let folder = root.appendingPathComponent("p7-resume-" + suffix)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let borrowed = folder.appendingPathComponent(felMovie.lastPathComponent + "." + suffix)
            try FileManager.default.copyItem(at: input, to: borrowed)
            do {
                _ = try hybrid(felMovie, .all, folder.lastPathComponent)
                try expect(false, "Borrowed P7 \(suffix) must not bypass P8.1 conversion")
            } catch let error as DoviRemuxerError {
                try expect(error.localizedDescription.contains("8.1") && error.localizedDescription.contains(borrowed.lastPathComponent),
                           "Identify the incompatible working file and requested profile")
            }
        }
        try expectConverted(hybrid(felMovie, .all, "p7-hybrid-fel").output, rpu: felMovie, picture: felMovie)
        let melHybrid = try hybrid(mel, .mel, "p7-hybrid-mel")
        try expect(melHybrid.kind == .mp4, "Converted MEL uses MP4 automatically in Hybrid")
        try expectConverted(melHybrid.output, rpu: mel, picture: mel)
        try expectConverted(hybrid(mkv, donor: felMovie, .all, "p7-hybrid-donor").output, rpu: felMovie, picture: mkv)
        try expectConverted(hybrid(felMovie, donor: mel, .mel, "p7-hybrid-replaced").output, rpu: mel, picture: felMovie)
        let transferred = try hybrid(felMovie, donor: mkv, whole: false, .all, "p7-hybrid-levels").output
        try expect(try dvRecord(transferred) == "8,1" && picture(transferred) == picture(felMovie), "Transferred levels are written as Profile 8.1")
        let melAsset = try Inspector(tools: tools, temp: root).inspect(mel, runner: runner)
        var generate = GenerateOptions(input: mel, configuration: config); generate.transferLevels = true; generate.output = .auto
        for (conversion, output) in [(P7Conversion.off, HybridOutput.mkv), (.mel, .mp4)] {
            generate.fix.convertP7 = conversion
            let plan = try GeneratePlan(source: mel, asset: melAsset, tracks: melAsset.tracks, options: generate)
            try expect(plan.resolvedOutput == output && plan.outputsBL == (output == .mp4), "Generate + transfer with \(conversion) writes \(output)")
        }
        print("✓ P7 to P8.1: FEL and MEL in Remux and Hybrid, layer found at Run, MKV, MP4, sample and raw HEVC.")
    }

    /// With the RPU already extracted, constant L5, L6 and conversion need one read. The result must match injection of the edited RPU.
    private func checkOneRead(_ movies: [(name: String, movie: URL, conversion: P7Conversion)],
                              request: (URL, P7Conversion, String) throws -> RemuxRequest) throws {
        func packets(_ file: URL) throws -> [Substring] {
            String(decoding: try run("ffmpeg", ["-v", "error", "-i", file.path, "-map", "0:v:0", "-c", "copy", "-f", "framemd5", "-"]), as: UTF8.self)
                .split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.split(separator: ",")[5] }
        }
        func injected(_ movie: URL, rpu: URL, baseOnly: Bool) throws -> URL {
            let raw = root.appendingPathComponent("one-read.hevc"), video = root.appendingPathComponent("one-read-injected.hevc"), mkv = root.appendingPathComponent("one-read.mkv")
            _ = try run("ffmpeg", ["-v", "error", "-y", "-i", movie.path, "-map", "0:v:0", "-c", "copy"] + (baseOnly ? ["-bsf:v", "dovi_split=mode=bl"] : []) + ["-f", "hevc", raw.path])
            _ = try run("dovi_tool", ["inject-rpu", "-i", raw.path, "-r", rpu.path, "-o", video.path])
            _ = try run("mkvmerge", ["-o", mkv.path, "--default-duration", "0:24000/1001fps", "=" + video.path])
            return mkv
        }
        func remux(_ request: RemuxRequest) throws -> (plan: RemuxPlan, converted: Bool) {
            _ = try service.extract(request.asset.url, runner: runner)
            logs.withLock { $0.removeAll() }
            let plan = try RemuxJob(tools: tools, runner: runner, service: service).run(request, log: log)
            let messages = logs.withLock { $0.map(\.message) }
            let converted = messages.contains { $0.contains(" convert ") }
            try expect(converted != messages.contains { $0.contains("inject-rpu") }, "Fix RPU writes the video once")
            return (plan, converted)
        }
        // Profile 5 and a cut on the last frame need their own RPU on the same pictures.
        let p8 = movies.last!.movie, original = try service.extract(p8, runner: runner), count = try service.summary(original, runner: runner).frames
        let p5Config = root.appendingPathComponent("p5.json"), p5RPU = root.appendingPathComponent("p5.bin"), p5 = root.appendingPathComponent("P5.mkv")
        try Data(#"{"cm_version":"V40","profile":"5","length":\#(count),"level6":{"max_display_mastering_luminance":1000,"min_display_mastering_luminance":1,"max_content_light_level":1000,"max_frame_average_light_level":400}}"#.utf8).write(to: p5Config)
        _ = try run("dovi_tool", ["generate", "-j", p5Config.path, "-o", p5RPU.path])
        try FileManager.default.moveItem(at: injected(p8, rpu: p5RPU, baseOnly: false), to: p5)
        for (name, movie, conversion) in movies + [("p5", p5, .off)] {
            var constant = try request(movie, conversion, "one-read-" + name)
            constant.options.rpu.l5 = .constant; constant.options.rpu.area = ActiveArea(top: 276, bottom: 276, left: 0, right: 0)
            constant.options.rpu.fixL6 = true; constant.options.rpu.saveRPU = true
            let (plan, converted) = try remux(constant)
            try expect(converted, "\(name) is fixed in one read")
            try expect(try Data(contentsOf: service.extract(plan.output, runner: runner)) == Data(contentsOf: plan.rpuOutput!)
                       && packets(plan.output) == packets(injected(movie, rpu: plan.rpuOutput!, baseOnly: conversion != .off)),
                       "One read of \(name) gives the same video as injection")
        }
        // convert silently ignores these edits.
        let cutRPU = try service.edit(original, json: Data(#"{"scene_cuts":{"\#(count - 1)-\#(count - 1)":true}}"#.utf8), runner: runner), cut = root.appendingPathComponent("Last cut.mkv")
        try FileManager.default.moveItem(at: injected(p8, rpu: cutRPU, baseOnly: false), to: cut)
        var lastCut = try request(cut, .off, "one-read-cut")
        lastCut.options.rpu.l5 = .constant; lastCut.options.rpu.area = ActiveArea(top: 276, bottom: 276, left: 0, right: 0)
        lastCut.options.rpu.lastCut = true
        var variable = try request(p8, .off, "one-read-variable"), file = root.appendingPathComponent("variable-l5.json")
        try Data(#"{"active_area":{"presets":[{"id":0,"left":0,"right":0,"top":276,"bottom":276},{"id":1,"left":0,"right":0,"top":0,"bottom":0}],"edits":{"0-9":0,"10-\#(count - 1)":1}}}"#.utf8).write(to: file)
        file.resolveSymlinksInPath()
        variable.options.rpu.l5 = .file; variable.options.rpu.l5File = file
        for (name, request) in [("last cut", lastCut), ("variable L5", variable)] {
            var request = request; request.options.rpu.saveRPU = true
            let (plan, converted) = try remux(request)
            try expect(try !converted && Data(contentsOf: service.extract(plan.output, runner: runner)) == Data(contentsOf: plan.rpuOutput!)
                       && Data(contentsOf: plan.rpuOutput!) != Data(contentsOf: service.extract(request.asset.url, runner: runner)), "A \(name) fix still uses injection")
        }
    }

    func checkFEL(_ felMovie: URL) throws {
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
        // dovi_tool puts RPU alongside EL. Compare the enhancement payload, excluding changed RPU NALs.
        let layers = try [felMovie, felResult.output].enumerated().map { index, input in
            let el = root.appendingPathComponent("EL-\(index).hevc"), payload = root.appendingPathComponent("EL-\(index) without RPU.hevc")
            _ = try runner.pipeline([
                ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
                ToolCommand(tools["dovi_tool"], ["demux", "--el-only", "--el-out", el.path, "-"])
            ], job: "FEL preservation", stage: "EL")
            _ = try run("ffmpeg", ["-v", "error", "-i", el.path, "-c", "copy", "-bsf:v", "filter_units=remove_types=62", "-f", "hevc", payload.path])
            return try Data(contentsOf: payload)
        }
        try expect(!layers[0].isEmpty && layers[0] == layers[1], "Real enhancement layer bytes are unchanged")
        try expect(try FileStamp(felMovie) == before, "Real FEL source remains untouched")
    }
}

/// A certain RPU change reads the source once for RPU and video, with the same result as two separate reads.
private func checkRemuxSharedRead(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    func remux(_ name: String, from movie: URL, format: OutputFormat, extractFirst: Bool) throws -> (plan: RemuxPlan, copies: [String]) {
        let folder = root.appendingPathComponent("shared-read-\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Film." + movie.pathExtension)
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
    let transport = root.appendingPathComponent("Shared read.ts"), profile5 = root.appendingPathComponent("Shared read P5.mkv")
    let run = fixtureRunner(tools, runner)
    _ = try run("ffmpeg", ["-v", "error", "-i", original.asset.url.path, "-map", "0:v", "-map", "0:a", "-c", "copy", transport.path])
    let raw = root.appendingPathComponent("Shared read.hevc"), rawP5 = root.appendingPathComponent("Shared read P5.hevc")
    _ = try run("ffmpeg", ["-v", "error", "-i", original.asset.url.path, "-map", "0:v", "-c", "copy", "-bsf:v", "filter_units=remove_types=62", raw.path])
    let service = RPUService(tools: tools, temp: root)
    let rpu = try service.edit(service.sync(RPUFixtures.file("profile5.bin"), baseFrames: 48, shift: 0, runner: runner),
                               json: Data(#"{"scene_cuts":{"0-0":false,"1-3":true}}"#.utf8), runner: runner)
    try service.inject(rpu, into: raw, output: rawP5, source: raw, runner: runner)
    _ = try run("mkvmerge", ["-o", profile5.path, "--default-duration", "0:24fps", "=" + rawP5.path, "--no-video", original.asset.url.path])
    for (movie, format) in [(original.asset.url, OutputFormat.mkv), (original.asset.url, .mp4), (transport, .mkv), (profile5, .mkv), (profile5, .mp4)] {
        let name = movie.deletingPathExtension().lastPathComponent + "-" + movie.pathExtension + "-\(format)"
        let shared = try remux(name + "-once", from: movie, format: format, extractFirst: false)
        let separate = try remux(name + "-twice", from: movie, format: format, extractFirst: true)
        try expect(shared.copies.count == 1 && shared.copies[0].contains("extract-rpu"), "Fix RPU reads RPU and video together: \(shared.copies)")
        try expect(separate.copies.count == 1 && !separate.copies[0].contains("extract-rpu"), "Existing RPU is not extracted again: \(separate.copies)")
        for stream in ["v", "a"] {
            try expect(try hash(shared.plan.output, stream) == hash(separate.plan.output, stream), "One read gives the same \(format) \(stream) packets and timestamps as two")
        }
        try expect(try Data(contentsOf: shared.plan.rpuOutput!) == Data(contentsOf: separate.plan.rpuOutput!), "One read gives the same saved RPU")
        let names = try FileManager.default.subpathsOfDirectory(atPath: shared.plan.request.options.tempDirectory.path)
        try expect(!names.contains { $0.hasSuffix(".hevc") }, "The shared read leaves no video behind: \(names)")
        if movie == original.asset.url, format == .mkv {
            let unchanged = try remux("unchanged", from: shared.plan.output, format: format, extractFirst: false)
            try expect(unchanged.copies.isEmpty, "RPU that already matches the rules needs no copy of the video")
        }
    }
}

private func checkReplacementDelay(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner, job: RemuxJob) throws {
    let run = fixtureRunner(tools, runner)
    let audio = root.appendingPathComponent("Delay audio.ac3"), delayed = root.appendingPathComponent("Replacement delay.mkv")
    let transport = root.appendingPathComponent("Replacement delay.ts")
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=d=2", "-c:a", "ac3", audio.path])
    _ = try run("mkvmerge", ["-q", "-o", delayed.path, "--no-audio", "--no-subtitles", "--no-chapters", "--sync", "0:500", original.asset.url.path, audio.path])
    _ = try run("ffmpeg", ["-v", "error", "-i", delayed.path, "-map", "0", "-c", "copy", transport.path])
    func start(_ stream: String, _ file: URL) throws -> Double {
        let data = try run("ffprobe", ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path])
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Double($0) }.min() ?? .nan
    }
    var request = original
    request.options.sampleSeconds = nil; request.options.rpu.saveRPU = false
    for source in [delayed, transport] {
        request.asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
        request.tracks = request.asset.tracks.filter { $0.kind == .audio } + original.tracks.filter { $0.kind == .video }
        for i in request.tracks.indices { request.tracks[i].selected = true }
        for format in [OutputFormat.mkv, .mp4] {
            for fix in [false, true] {
                request.options.format = format; request.options.rpu.enabled = fix
                request.options.outputDirectory = root.appendingPathComponent("Delay \(source.pathExtension) \(format.rawValue) \(fix)")
                let output = try job.run(request).output, delay = try start("v:0", output) - start("a:0", output)
                try expect(abs(delay - 0.5) < 0.02, "A replacement keeps the source video delay: \(source.pathExtension) to \(format.rawValue), Fix RPU \(fix): \(delay)")
            }
        }
    }
    // The transport stream holds times rounded to milliseconds, from which mkvmerge guesses a wrong rate.
    request.tracks = request.asset.tracks
    for i in request.tracks.indices { request.tracks[i].selected = true }
    request.options.format = .mkv; request.options.rpu.enabled = false
    request.options.outputDirectory = root.appendingPathComponent("Transport rate")
    let rate = try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate", "-of", "csv=p=0", job.run(request).output.path])
    try expect(String(decoding: rate, as: UTF8.self).hasPrefix(request.asset.tracks.video?.frameRate ?? "-"),
               "MKV from a transport stream keeps its frame rate: \(String(decoding: rate, as: UTF8.self))")
}

private func checkRemuxReplacementFrameRate(_ root: URL, request original: RemuxRequest, rpu: URL,
                                            tools: Tools, runner: ToolRunner, service: RPUService) throws {
    let raw = root.appendingPathComponent("Replacement 30.hevc"), dv = root.appendingPathComponent("Replacement 30 DV.hevc")
    let run = fixtureRunner(tools, runner)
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
            for fix in sample ? [true] : [false, true] {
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
    try checkReplacementDelay(root, request: request, tools: tools, runner: runner, job: job)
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
}
