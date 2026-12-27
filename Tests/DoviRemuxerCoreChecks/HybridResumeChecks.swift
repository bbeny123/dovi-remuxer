import Foundation
import Synchronization
import DoviRemuxerCore

/// Six DV 8 frames as raw HEVC, with the RPU and the video without it.
struct HybridResumeFixture {
    let root: URL, raw: URL, source: URL, rpu: URL, asset: MediaAsset
    let config: Configuration, tools: Tools, service: RPUService, runner = ToolRunner(timeout: 90)

    init(_ root: URL) throws {
        self.root = root
        tools = try Tools(configuration: Configuration())
        raw = try hybridRaw(root, tools: tools, runner: runner)
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent("resume-temp").path
        self.config = config
        service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        source = root.appendingPathComponent("Resume.hevc")
        rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: runner)
        try service.inject(rpu, into: raw, output: source, source: raw, runner: runner)
        asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    }
}

/// Timelines, frame counts and Samples of the same source.
func checkHybridTimelines(_ root: URL) throws {
    let fixture = try HybridResumeFixture(root)
    let (raw, source, rpu, asset, config) = (fixture.raw, fixture.source, fixture.rpu, fixture.asset, fixture.config)
    let (tools, service, runner) = (fixture.tools, fixture.service, fixture.runner)
    try checkUnchangedBaseResumption(root, raw: raw, tools: tools, runner: runner)
    try checkHybridBaseTimeline(root, video: source, tools: tools, runner: runner)
    try checkHybridMatroskaFrameRate(root, config: config, service: service, runner: runner)
    for hlg in [false, true] { try checkHybridHDRCopy(root, hlg: hlg, raw: raw, donor: rpu, tools: tools, runner: runner) }
    try checkHybridTrackOnlyAutoShift(root, raw: raw, rpu: rpu, tools: tools, runner: runner)
    try checkHybridInjectionFrameCount(root, source: source, rpu: rpu, tools: tools, runner: runner)
    try checkHybridRawSampleFPS(root, source: source, asset: asset, raw: raw, rpu: rpu, service: service, runner: runner)
    try checkHybridDonorSample(root, base: source, asset: asset, raw: raw, rpu: rpu, service: service, runner: runner)
    try checkHybridSidecarSample(root, source: source, raw: raw, rpu: rpu, service: service, runner: runner)
    try checkHybridReorderedSample(root, rpu: rpu, service: service, runner: runner)
    try checkHybridProfile8Copy(root, raw: raw, tools: tools)
}

func checkHybridResumption(_ root: URL) throws {
    let fixture = try HybridResumeFixture(root)
    let (raw, source, rpu, asset, config) = (fixture.raw, fixture.source, fixture.rpu, fixture.asset, fixture.config)
    let (tools, service, runner) = (fixture.tools, fixture.service, fixture.runner)
    var options = HybridOptions(input: source, configuration: config)
    options.useDonorRPU = false; options.output = .mkv; options.fps = "24"
    options.remux.outputDirectory = root.appendingPathComponent("resumed")
    options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
    var plan = try HybridPlan(base: source, asset: asset, options: options)
    let store = try plan.workingStore(), recipe = try plan.workingRecipe()
    let video = try store.path(.hybridHEVC, recipe: recipe), finalRPU = try store.path(.finalRPU, recipe: recipe)
    try FileManager.default.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: video)
    let metadata = WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8)
    // Recording both stages, then deleting only the earlier artifact, models last-use cleanup.
    try FileManager.default.createDirectory(at: finalRPU.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: rpu, to: finalRPU)
    try store.remember(.finalRPU, recipe: recipe, files: [finalRPU], owned: true, metadata: metadata)
    try store.remember(.hybridHEVC, recipe: recipe, files: [video], owned: false, metadata: metadata)
    try FileManager.default.removeItem(at: finalRPU)
    let mux = try store.path(.muxMKV, recipe: recipe)
    try Data("unreadable later checkpoint".utf8).write(to: mux)
    let mkv = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
    try expect(FileManager.default.fileExists(atPath: mkv.path) && service.cachedExtraction(source) == nil,
               "ready Hybrid HEVC muxes without reconstructing the missing Final or Original RPU")
    try expect(FileManager.default.fileExists(atPath: video.path), "borrowed Hybrid HEVC survives successful mux")
    try FileManager.default.removeItem(at: mux)
    try FileManager.default.copyItem(at: mkv, to: mux)
    try store.remember(.muxMKV, recipe: recipe, files: [mux], owned: false, metadata: metadata)
    try FileManager.default.removeItem(at: video)
    options.output = .mp4; plan = try HybridPlan(base: source, asset: asset, options: options)
    let mp4 = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
    try expect(FileManager.default.fileExists(atPath: mp4.path) && service.cachedExtraction(source) == nil,
               "ready Mux MKV finishes MP4 without recreating HEVC or RPU")
    let summary = try service.summary(service.extract(mp4, runner: runner), runner: runner)
    try expect(summary.profile == 8 && summary.frames == 6, "resumed mux preserves all DV frames")
    var generate = GenerateOptions(input: source, configuration: config)
    generate.output = .hevc; generate.remux.outputDirectory = root.appendingPathComponent("generate-resumed")
    generate.fix.l5Mode = .manual; generate.fps = "24"
    let generated = try GeneratePlan(source: source, options: generate)
    let generatedStore = try WorkingFileStore(source: source, output: generated.outputURL().deletingLastPathComponent(), temp: config.tempURL, options: generate.remux.workingFiles)
    let generatedRecipe = try generated.workingRecipe()
    let ready = try generatedStore.path(.hybridHEVC, recipe: generatedRecipe)
    try FileManager.default.copyItem(at: source, to: ready)
    try generatedStore.remember(.hybridHEVC, recipe: generatedRecipe, files: [ready], owned: false, metadata: metadata)
    try Data("unreadable later generated checkpoint".utf8).write(to: generatedStore.path(.muxMKV, recipe: generatedRecipe))
    let irrelevant = generatedStore.output.appendingPathComponent(source.lastPathComponent + ".Generated.bin")
    try FileManager.default.createDirectory(at: irrelevant.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("unreadable earlier RPU".utf8).write(to: irrelevant)
    let irrelevantFinal = try generatedStore.path(.finalRPU, recipe: generatedRecipe)
    try Data("unreadable earlier Final RPU".utf8).write(to: irrelevantFinal)
    let events = Mutex<[LogEvent]>([])
    var noAnalysis = config; noAnalysis.tools["cm_analyze"] = "/missing/cm_analyze"
    let withoutCM = try Tools(configuration: noAnalysis)
    let resumed = try GenerateJob(plan: generated, tools: withoutCM, service: service, configuration: noAnalysis, runner: runner, log: { event in events.withLock { $0.append(event) } }).run()[0]
    try expect(FileManager.default.fileExists(atPath: resumed.path) && service.cachedExtraction(source) == nil,
               "Generate resumes ready Hybrid HEVC without cm_analyze, ProRes or Base RPU")
    try expect(!events.withLock { $0.contains { $0.level == .command && ($0.message.contains(irrelevantFinal.lastPathComponent) || $0.message.contains(irrelevant.lastPathComponent)) } },
               "ready video avoids even inspecting earlier Final and Generated RPU contents")
    generate.output = .rpu; generate.remux.outputDirectory = root.appendingPathComponent("generated-rpu-resumed")
    let rpuPlan = try GeneratePlan(source: source, options: generate)
    let cached = try WorkingFileStore(source: source, output: rpuPlan.outputURL().deletingLastPathComponent(), temp: config.tempURL, options: generate.remux.workingFiles)
    let generatedRPU = try cached.path(.generatedRPU, recipe: rpuPlan.workingRecipe())
    try FileManager.default.createDirectory(at: generatedRPU.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: rpu, to: generatedRPU)
    try cached.remember(.generatedRPU, recipe: rpuPlan.workingRecipe(), files: [generatedRPU], owned: false,
        metadata: WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8, l5: L5Configuration(area: ActiveArea()), fps: "24"))
    try Data("unreadable final RPU".utf8).write(to: cached.path(.finalRPU, recipe: rpuPlan.workingRecipe()))
    let finishedRPU = try GenerateJob(plan: rpuPlan, tools: withoutCM, service: service, configuration: noAnalysis, runner: runner).run()[0]
    try expect(try service.summary(finishedRPU, runner: runner).frames == 6, "ready Generated RPU completes without cm_analyze or a ProRes movie")
    var shifted = generate; shifted.donorShift = 17
    try expect(try GeneratePlan(source: source, options: shifted).workingRecipe() == rpuPlan.workingRecipe(), "track-only Donor timing must not invalidate generated video")
    var sample = generate; sample.fps = "25"
    try expect(try GeneratePlan(source: source, options: sample).workingRecipe() != rpuPlan.workingRecipe(), "different analysis FPS must not share a generated working artifact")
    let container = root.appendingPathComponent("Raw reuse Base.mkv")
    try FileManager.default.copyItem(at: mkv, to: container)
    let containerAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(container, runner: runner)
    var rawOptions = options
    rawOptions.output = .hevc; rawOptions.remux.outputDirectory = root.appendingPathComponent("raw-reused")
    rawOptions.fix.l5Mode = .manual; rawOptions.fix.area = ActiveArea(top: 2)
    let rawPlan = try HybridPlan(base: container, asset: containerAsset, options: rawOptions)
    let rawStore = try rawPlan.workingStore()
    let broken = try rawStore.path(.baseHEVC, recipe: rawPlan.baseHEVCRecipe(rawPlan.workingRecipe(), losesEL: false))
    try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("unreadable Base HEVC".utf8).write(to: broken)
    let borrowed = container.deletingLastPathComponent().appendingPathComponent(try MediaName.derivedName(container, suffix: "Base.hevc"))
    try FileManager.default.copyItem(at: source, to: borrowed)
    let borrowedStamp = try FileStamp(borrowed), brokenStamp = try FileStamp(broken)
    let restored = try HybridJob(plan: rawPlan, tools: tools, service: service, runner: runner).run()[0]
    try expect(try service.summary(service.extract(restored, runner: runner), runner: runner).frames == 6,
               "unreadable preferred Base HEVC falls back to a valid borrowed alternative")
    try expect(try FileStamp(borrowed) == borrowedStamp && FileStamp(broken) == brokenStamp,
               "recovery preserves both borrowed and rejected working files")
    try checkDonorShiftResumption(root, raw: raw, tools: tools, runner: runner)
    try checkGeneratedFrameRateResumption(root, source: source, rpu: rpu, tools: tools, runner: runner)
    try checkResumedGenerateCleanup(root, source: source, rpu: rpu, tools: tools, runner: runner)
    try checkPublishedHybridReuse(root, source: source, tools: tools, runner: runner)
    try checkResumedHEVCCleanup(root, source: source, tools: tools, runner: runner)
    print("✓ Backward resumption from Hybrid HEVC and Mux MKV passed with real muxers and missing upstream artifacts.")
}

private func checkHybridMatroskaFrameRate(_ root: URL, config: Configuration, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    let directory = root.appendingPathComponent("Hybrid MKV frame rate")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let raw = directory.appendingPathComponent("Raw.hevc"), video = directory.appendingPathComponent("DV.hevc")
    let frames = 48
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=white:size=128x128:rate=24000/1001",
        "-frames:v", String(frames), "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084",
        "-colorspace", "bt2020nc", "-x265-params", "pools=1:frame-threads=1:log-level=error", raw.path]), job: "Hybrid MKV frame rate", stage: "Fixture")
    let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: frames, shift: 0, runner: runner)
    try service.inject(rpu, into: raw, output: video, source: raw, runner: runner)
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    func read(_ tool: String, _ args: [String]) throws -> Data {
        try runner.run(ToolCommand(tools[tool], args, allowedExitCodes: tool == "mkvpropedit" ? [0, 1] : [0]),
                       job: "Hybrid MKV frame rate", stage: "Verify", capture: true)
    }
    func mode(_ file: URL) throws -> String {
        let data = try read("mediainfo", ["--Inform=Video;%FrameRate_Mode%", file.path])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func timing(_ file: URL, track: String) throws -> Data {
        try read("ffprobe", ["-v", "error", "-select_streams", track, "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path])
    }
    func defaultDuration(_ file: URL) throws -> Int64? {
        let data = try read("mkvmerge", ["-J", file.path])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tracks = json?["tracks"] as? [[String: Any]]
        let video = tracks?.first { $0["type"] as? String == "video" }?["properties"] as? [String: Any]
        return video?["default_duration"] as? Int64
    }
    let audio = directory.appendingPathComponent("Audio.m4a")
    _ = try read("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2.1", "-c:a", "aac", audio.path])
    for (frameRateMode, hasDefaultDuration) in [("CFR", true), ("VFR", true), ("VFR", false)] {
        let name = hasDefaultDuration ? frameRateMode : frameRateMode + "-NoDefaultDuration"
        let base = directory.appendingPathComponent(name + ".mkv")
        var args = ["-o", base.path, "--timestamp-scale", "1000", "--default-duration", "0:24000/1001fps"]
        if frameRateMode == "VFR" {
            let timing = directory.appendingPathComponent("VFR.txt")
            let values = (0..<frames).map { frame in
                let milliseconds = Double(frame) * 1001 / 24
                return String(milliseconds + 23.125 + (frame >= frames / 2 ? 20.375 : 0))
            }
            try ("# timestamp format v2\n" + values.joined(separator: "\n") + "\n").write(to: timing, atomically: true, encoding: .utf8)
            args += ["--timestamps", "0:" + timing.path]
        }
        _ = try read("mkvmerge", args + ["=" + video.path, "=" + audio.path])
        if !hasDefaultDuration {
            _ = try read("mkvpropedit", [base.path, "--edit", "track:v1", "--delete", "default-duration"])
            try expect(try defaultDuration(base) == nil, "VFR fixture has no DefaultDuration")
        }
        try expect(try mode(base) == frameRateMode, "Matroska fixture reports \(frameRateMode)")
        let asset = try inspector.inspect(base, runner: runner)
        var options = HybridOptions(input: base, configuration: config)
        options.output = .mkv; options.useDonorRPU = false
        options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2); options.fix.fixL6 = false
        options.remux.outputDirectory = directory.appendingPathComponent("Output")
        let tracks = TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: [])
        for l5 in [L5Mode.manual, .keep] {
            options.fix.l5Mode = l5
            options.remux.filename = name + "." + l5.rawValue
            let plan = try HybridPlan(base: base, asset: asset, tracks: tracks, options: options)
            let events = Mutex<[LogEvent]>([])
            let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner) { event in
                events.withLock { $0.append(event) }
            }.run()[0]
            try expect(try mode(output) == frameRateMode && defaultDuration(output) == defaultDuration(base)
                        && timing(output, track: "v:0") == timing(base, track: "v:0")
                        && timing(output, track: "a:0") == timing(base, track: "a:0"),
                       "Hybrid MKV preserves \(name) and microsecond Base PTS with L5 \(l5.rawValue)")
            if l5 == .manual {
                try expect(events.withLock { $0.contains { $0.tool == "ffmpeg" && $0.level == .tool && $0.message.contains("frame=") && $0.message.contains("time=") } },
                           "Hybrid logs FFmpeg progress while extracting the Base")
                if frameRateMode == "CFR" {
                    let fixedAsset = try inspector.inspect(output, runner: runner)
                    let fixedTracks = TrackSelection.apply(to: fixedAsset.tracks, audioLanguages: [], srtLanguages: [])
                    for fixRPU in [false, true] {
                        var remux = RemuxOptions(input: output, configuration: config)
                        remux.format = .mkv; remux.outputDirectory = options.remux.outputDirectory
                        remux.filename = fixRPU ? "Remux Matching L5" : "Remux Direct"
                        remux.rpu.enabled = fixRPU; remux.rpu.l5 = .constant; remux.rpu.area = ActiveArea(top: 2)
                        remux.rpu.fixL6 = false; remux.rpu.firstCut = false; remux.rpu.edgeCuts = false; remux.rpu.lastCut = false
                        let request = RemuxRequest(asset: fixedAsset, tracks: fixedTracks, options: remux)
                        let remuxed = try RemuxJob(tools: tools, runner: runner, service: service).run(request) { event in
                            events.withLock { $0.append(event) }
                        }.output
                        if fixRPU {
                            try expect(events.withLock { $0.contains { $0.level == .reused && $0.stage == "Fix RPU" } },
                                       "The Remux fixture already matches the selected Fix RPU settings")
                        }
                        try expect(try timing(remuxed, track: "v:0") == timing(output, track: "v:0")
                                    && timing(remuxed, track: "a:0") == timing(output, track: "a:0"),
                                   "Direct Matroska copy preserves microsecond video and audio PTS with Fix RPU \(fixRPU)")
                    }
                }
            }
        }
    }
    let base = directory.appendingPathComponent("Coarse.mkv")
    let donor = directory.appendingPathComponent("Donor.mkv")
    _ = try read("mkvmerge", ["-o", base.path, "--timestamp-scale", "10000000", "--default-duration", "0:24000/1001fps",
                             "=" + video.path, "=" + audio.path])
    _ = try read("mkvmerge", ["-o", donor.path, "--timestamp-scale", "1000000", "--default-duration", "0:24000/1001fps",
                             "=" + video.path, "--sync", "0:23", "=" + audio.path])
    let asset = try inspector.inspect(base, runner: runner)
    let donorAsset = try inspector.inspect(donor, runner: runner)
    let tracks = TrackSelection.apply(to: asset.tracks.filter { $0.kind == .video } + donorAsset.tracks.filter { $0.kind == .audio },
                                      audioLanguages: [], srtLanguages: [])
    var options = HybridOptions(input: base, configuration: config)
    options.output = .mkv; options.useDonorRPU = false; options.donorSources = [donor]
    options.sync = .manual
    options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2); options.fix.fixL6 = false
    options.remux.outputDirectory = directory.appendingPathComponent("Output")
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset)
    let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
    try expect(try timing(output, track: "v:0") == timing(base, track: "v:0")
                && timing(output, track: "a:0") == timing(donor, track: "a:0"),
               "Hybrid MKV uses a grid that preserves both the coarse Base and the finer Donor audio PTS")

    var remux = RemuxOptions(input: base, configuration: config)
    remux.format = .mkv; remux.outputDirectory = options.remux.outputDirectory; remux.filename = "Mixed Remux"
    remux.rpu.enabled = true; remux.rpu.l5 = .constant; remux.rpu.area = ActiveArea(top: 2)
    let request = RemuxRequest(asset: asset, tracks: tracks, options: remux, additionalAssets: [donorAsset])
    let remuxed = try RemuxJob(tools: tools, runner: runner, service: service).run(request).output
    try expect(try timing(remuxed, track: "v:0") == timing(base, track: "v:0")
                && timing(remuxed, track: "a:0") == timing(donor, track: "a:0"),
               "Fix RPU preserves both the coarse Base and the finer additional audio PTS")

    options.fps = " 24\n"; options.donorSources = []; options.remux.filename = "Explicit 24"
    let baseTracks = TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: [])
    let explicit = try HybridPlan(base: base, asset: asset, tracks: baseTracks, options: options)
    let cfr = try HybridJob(plan: explicit, tools: tools, service: service, runner: runner).run()[0]
    let inputAudio = String(decoding: try timing(base, track: "a:0"), as: UTF8.self).split(separator: "\n")
    let outputAudio = String(decoding: try timing(cfr, track: "a:0"), as: UTF8.self).split(separator: "\n")
    try expect(try mode(cfr) == "CFR" && outputAudio.count == inputAudio.count && outputAudio.first == inputAudio.first,
               "Explicit 24 fps remains CFR even with audio from a Base on a 10 ms grid")
}

private func checkHybridInjectionFrameCount(_ root: URL, source: URL, rpu: URL,
                                            tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("Hybrid injection frame count")
    let base = folder.appendingPathComponent(source.lastPathComponent)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.copyItem(at: source, to: base)
    var configuration = Configuration()
    configuration.tempDirectory = folder.appendingPathComponent("Working").path
    configuration.findRPUAtSource = true
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    let metadata = try Inspector(tools: tools, temp: service.temp).inspect(base, runner: runner)
    let short = try service.sync(rpu, baseFrames: 3, shift: 0, runner: runner)
    let original = folder.appendingPathComponent(try TemporaryStorage.originalName(base))
    try FileManager.default.copyItem(at: short, to: original)
    let originalStamp = try FileStamp(original)
    var options = HybridOptions(input: base, configuration: configuration)
    options.output = .hevc; options.useDonorRPU = false; options.sync = .manual
    options.fps = "24"
    options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
    options.remux.outputDirectory = folder.appendingPathComponent("Output")
    let plan = try HybridPlan(base: base, asset: metadata, options: options)
    let job = HybridJob(plan: plan, tools: tools, service: service, runner: runner)
    do {
        _ = try job.run()
        throw DoviRemuxerError("Hybrid published video with silently padded metadata")
    } catch {
        try expect(error.localizedDescription == localized("Video and RPU frame counts differ."),
                   "Hybrid detects a real injector frame-count mismatch")
    }
    try expect(!FileManager.default.fileExists(atPath: plan.outputURL().path) && FileStamp(original) == originalStamp,
               "Hybrid preserves the input RPU and keeps mismatched output unpublished")
}

private func checkHybridRawSampleFPS(_ root: URL, source: URL, asset: MediaAsset, raw: URL, rpu: URL,
                                    service: RPUService, runner: ToolRunner) throws {
    let seconds = 0.125
    let shorter = try service.extract(source, sampleSeconds: seconds, sampleVideoRate: "24", runner: runner)
    try expect(try service.summary(shorter, runner: runner).frames < 6, "The same duration at 24 fps selects fewer frames")
    var configuration = Configuration()
    configuration.tempDirectory = service.temp.path
    var options = HybridOptions(input: source, configuration: configuration)
    options.output = .hevc; options.useDonorRPU = false; options.sync = .manual; options.fps = "48"
    options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
    options.remux.sampleSeconds = seconds; options.remux.outputDirectory = root.appendingPathComponent("Raw sample FPS")
    let plan = try HybridPlan(base: source, asset: asset, options: options)
    let output = try HybridJob(plan: plan, tools: service.tools, service: service, runner: runner).run()[0]
    let extracted = try service.extract(output, runner: runner)
    try expect(try service.summary(extracted, runner: runner).frames == 6, "Hybrid samples raw Base at its explicit FPS, independently of other cached rates")
    let hdr = try Inspector(tools: service.tools, temp: service.temp).inspect(raw, runner: runner)
    options.useDonorRPU = true; options.wholeRPU = true
    options.remux.outputDirectory = root.appendingPathComponent("Raw HDR sample FPS")
    let hdrPlan = try HybridPlan(base: raw, donor: rpu, asset: hdr, options: options)
    let hdrOutput = try HybridJob(plan: hdrPlan, tools: service.tools, service: service, runner: runner).run()[0]
    let injected = try service.extract(hdrOutput, runner: runner)
    try expect(try service.summary(injected, runner: runner).frames == 6,
               "Hybrid can sample an HDR10 Base and reuse the extracted frame count at the selected rate")
}

private func checkHybridDonorSample(_ root: URL, base: URL, asset: MediaAsset, raw: URL, rpu: URL,
                                    service: RPUService, runner: ToolRunner) throws {
    let marked = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-3":false,"4-4":true,"5-5":false}}"#.utf8), runner: runner)
    let donorVideo = root.appendingPathComponent("Sample Donor.hevc")
    let donor = root.appendingPathComponent("Sample Donor.mkv")
    try service.inject(marked, into: raw, output: donorVideo, source: raw, runner: runner)
    _ = try runner.run(ToolCommand(service.tools["mkvmerge"], ["-o", donor.path, "--default-duration", "0:12fps", "=" + donorVideo.path],
                                  allowedExitCodes: [0, 1]), job: "Hybrid donor sample", stage: "Fixture")
    var options = HybridOptions(input: base, configuration: service.configuration)
    options.output = .rpu
    options.wholeRPU = true
    options.fps = "24"
    options.remux.sampleSeconds = 4.0 / 24
    options.remux.outputDirectory = root.appendingPathComponent("Donor Sample")
    options.fix.l5Mode = .keep
    options.fix.fixL6 = false
    options.fix.firstCut = false
    options.fix.edgeCuts = false
    options.fix.lastCut = false
    for mode in [RPUSync.manual, .auto] {
        options.sync = mode
        options.shift = mode == .manual ? 1 : 0
        options.automaticShift = mode == .auto ? 1 : nil
        let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
        if mode == .auto {
            let preview = try plan.preview(service: service, runner: runner)
            try expect(preview.frames == 4 && preview.automaticShift == 1, "Auto preview reuses the extracted sample with the known shift")
        }
        let prepared = try plan.prepare(service: service, runner: runner)
        try expect(prepared.summary.frames == 4 && prepared.padded == 0 && prepared.shift == 1,
                   "The Donor window covers the requested Base frames and the shift regardless of Donor FPS")
        try expect(try service.cuts(prepared.fixed.rpu, runner: runner).frames == [3],
                   "Hybrid Sample keeps the shifted Donor cut instead of padding from an early timestamp cut")
    }
    let zero = try service.edit(rpu, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
    let variable = try service.edit(zero, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":2,"bottom":2,"left":0,"right":0}],"edits":{"all":0,"4-5":1}}}"#.utf8), runner: runner)
    let video = root.appendingPathComponent("Variable Donor.hevc")
    try service.inject(variable, into: raw, output: video, source: raw, runner: runner)
    options.automaticShift = 0
    options.fix.l5Mode = .auto
    options.fix.detectionArea = ActiveArea(top: 4, bottom: 4)
    let plan = try HybridPlan(base: zero, donor: video, options: options)
    let cold = try plan.prepare(service: service, runner: runner)
    _ = try service.extract(video, runner: runner)
    let preview = try plan.preview(service: service, runner: runner)
    let warm = try plan.prepare(service: service, runner: runner)
    try expect(try preview.l5.usesDonor && cold.fixed.l5Source == preview.l5.source && warm.fixed.l5Source == preview.l5.source
               && Data(contentsOf: cold.fixed.rpu) == Data(contentsOf: warm.fixed.rpu),
               "Auto L5 uses the same Donor range with or without a cached full extraction")

}

private func checkHybridSidecarSample(_ root: URL, source: URL, raw: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("Sidecar sample")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let edited = try service.edit(rpu, json: Data(#"{"active_area":{"presets":[{"id":0,"top":7,"bottom":7,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
    // The first Base has its own RPU. The second gets one only from the file beside it.
    for (name, video) in [("DV8", source), ("HDR10", raw)] {
        let base = folder.appendingPathComponent(name + ".mkv")
        _ = try runner.run(ToolCommand(service.tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "=" + video.path],
                                       allowedExitCodes: [0, 1]), job: "Sidecar sample", stage: "Fixture")
        try FileManager.default.copyItem(at: edited, to: folder.appendingPathComponent(TemporaryStorage.originalName(base)))
        var options = HybridOptions(input: base, configuration: service.configuration)
        options.output = .rpu; options.useDonorRPU = false; options.sync = .manual; options.fps = "24"
        options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
        options.remux.sampleSeconds = 4.0 / 24; options.remux.outputDirectory = folder.appendingPathComponent("out")
        let plan = try HybridPlan(base: base, options: options)
        try expect(try plan.preview(service: service, runner: runner).frames == 4, "A \(name) sample preview reads the full RPU without extraction")
        let result = try HybridJob(plan: plan, tools: service.tools, service: service, runner: runner).run()[0]
        let area = try service.activeArea(result, runner: runner)
        try expect(try service.summary(result, runner: runner).frames == 4 && area.segments(frames: 4).map(\.area.top) == [7],
                   "A \(name) sample uses the same Original RPU beside the source as a full run")
    }
}

private func checkHybridReorderedSample(_ root: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    let raw = root.appendingPathComponent("Reordered.hevc")
    let source = root.appendingPathComponent("Reordered DV.hevc")
    let mkv = root.appendingPathComponent("Reordered DV.mkv")
    let timestamps = root.appendingPathComponent("Reordered timestamps.txt")
    let tools = service.tools
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x128:rate=24",
        "-frames:v", "48", "-pix_fmt", "yuv420p10le", "-c:v", "libx265",
        "-x265-params", "pools=1:frame-threads=1:log-level=error:bframes=4:keyint=48:scenecut=0", raw.path]),
        job: "Hybrid sample order", stage: "Fixture")
    let longRPU = try service.sync(rpu, baseFrames: 48, shift: 0, runner: runner)
    let marked = try service.edit(longRPU, json: Data(#"{"scene_cuts":{"0-3":false,"4-4":true,"5-12":false,"13-13":true,"14-23":false,"24-24":true,"25-27":false,"28-28":true,"29-47":false}}"#.utf8), runner: runner)
    try service.inject(marked, into: raw, output: source, source: raw, runner: runner)
    let timecodes = (0..<48).map { frame -> String in
        let milliseconds = frame < 20 ? frame * 55 : 1100 + (frame - 20) * 33
        return String(milliseconds)
    }.joined(separator: "\n")
    try ("# timestamp format v2\n" + timecodes + "\n").write(to: timestamps, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", mkv.path, "--timestamps", "0:" + timestamps.path, "=" + source.path],
                                  allowedExitCodes: [0, 1]), job: "Hybrid sample order", stage: "Fixture")
    func pictures(_ file: URL) throws -> [Substring] {
        let data = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", file.path, "-map", "0:V:0",
            "-fps_mode", "passthrough", "-f", "framemd5", "-"]), job: "Hybrid sample order", stage: "Verify", capture: true)
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
            .compactMap { $0.split(separator: ",").last }
    }
    let original = try pictures(source)
    for input in [source, mkv] {
        let asset = try Inspector(tools: tools, temp: service.temp).inspect(input, runner: runner)
        var options = HybridOptions(input: input, configuration: service.configuration)
        options.output = input == source ? .hevc : .mkv
        options.useDonorRPU = false
        options.fps = "24"
        options.remux.sampleSeconds = 1
        options.remux.outputDirectory = root.appendingPathComponent(input.pathExtension + "-reordered-sample")
        options.fix.l5Mode = .keep
        options.fix.fixL6 = false
        options.fix.firstCut = false
        options.fix.edgeCuts = false
        options.fix.lastCut = false
        let plan = try HybridPlan(base: input, asset: asset, options: options)
        let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
        let sample = try pictures(output)
        let limit = input == source ? 24 : 19
        try expect((limit - 7...limit).contains(sample.count) && sample == Array(original.prefix(sample.count)),
                   "A stream-copy Hybrid sample retains a contiguous presentation prefix with B-frames")
        let outputRPU = try service.extract(output, runner: runner)
        let originalCuts = try service.cuts(marked, runner: runner).frames
        try expect(try service.summary(outputRPU, runner: runner).frames == sample.count
                   && service.cuts(outputRPU, runner: runner).frames == originalCuts.filter { $0 < sample.count },
                   "The copied pictures and their RPU retain the same frame and cut numbering")
        if input == mkv {
            options.output = .rpu
            let rpuOnly = try HybridPlan(base: input, asset: asset, options: options)
            let output = try HybridJob(plan: rpuOnly, tools: tools, service: service, runner: runner).run()[0]
            try expect(try service.summary(output, runner: runner).frames == limit,
                       "RPU-only samples respect the VFR time range without snapping the picture boundary")
        }
    }
    let dense = root.appendingPathComponent("Dense VFR.mkv")
    let denseTimecodes = (0..<48).map { frame -> String in
        let milliseconds = frame < 31 ? frame * 32 : 1016 + (frame - 31) * 59
        return String(milliseconds)
    }.joined(separator: "\n")
    try ("# timestamp format v2\n" + denseTimecodes + "\n").write(to: timestamps, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", dense.path, "--timestamps", "0:" + timestamps.path, "=" + source.path],
                                  allowedExitCodes: [0, 1]), job: "Hybrid sample order", stage: "Fixture")
    let asset = try Inspector(tools: tools, temp: service.temp).inspect(dense, runner: runner)
    for donor in [nil, marked] {
        var options = HybridOptions(input: dense, configuration: service.configuration)
        options.output = .rpu
        options.useDonorRPU = donor != nil; options.wholeRPU = true
        options.sync = .manual; options.shift = 1; options.fps = "24"
        options.remux.sampleSeconds = 1
        options.remux.outputDirectory = root.appendingPathComponent(donor == nil ? "Dense Base Sample" : "Dense Donor Sample")
        options.fix.l5Mode = .keep; options.fix.fixL6 = false
        options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
        let plan = try HybridPlan(base: dense, donor: donor, asset: asset, options: options)
        let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
        try expect(try service.summary(output, runner: runner).frames == 31
                   && service.cuts(output, runner: runner).frames == (donor == nil ? [4, 13, 24, 28] : [3, 12, 23, 27]),
                   "RPU-only samples retain all frames in a dense VFR interval and include the shifted Donor prefix")
    }
}

private func checkHybridBaseTimeline(_ root: URL, video: URL, tools: Tools, runner: ToolRunner) throws {
    let directory = root.appendingPathComponent("hybrid-base-timeline")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let base = directory.appendingPathComponent("Base.mkv"), donor = directory.appendingPathComponent("Donor.mkv")
    let audio = directory.appendingPathComponent("Audio.m4a")
    let timestamps = directory.appendingPathComponent("timestamps.txt")
    let embedded = directory.appendingPathComponent("Embedded.srt"), sidecar = directory.appendingPathComponent("Donor.eng.srt")
    let chapters = directory.appendingPathComponent("chapters.txt")
    let picturePTS = [10.375, 10.417, 10.474, 10.505, 10.541, 10.583]
    let timecodes = picturePTS.map { String(Int(($0 * 1000).rounded())) }.joined(separator: "\n")
    try ("# timestamp format v2\n" + timecodes + "\n").write(to: timestamps, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "sine=duration=1",
                                                   "-c:a", "aac", audio.path]), job: "Hybrid timeline", stage: "Fixture")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps",
        "--display-dimensions", "0:80x48", "--timestamps", "0:" + timestamps.path, "=" + video.path,
        "--sync", "0:10000", "=" + audio.path, "--sync", "0:10425", "=" + audio.path],
        allowedExitCodes: [0, 1]), job: "Hybrid timeline", stage: "Fixture")
    try "1\n00:00:04,500 --> 00:00:04,900\nEmbedded\n".write(to: embedded, atomically: true, encoding: .utf8)
    try "1\n00:00:00,500 --> 00:00:00,900\nExternal\n".write(to: sidecar, atomically: true, encoding: .utf8)
    try "CHAPTER01=00:00:04.500\nCHAPTER01NAME=Donor chapter\n".write(to: chapters, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", donor.path, "--chapters", chapters.path, "--default-duration", "0:25fps",
        "--sync", "0:4125", "=" + video.path, "--sync", "0:4000", "=" + audio.path, "=" + embedded.path], allowedExitCodes: [0, 1]),
        job: "Hybrid timeline", stage: "Fixture")
    var config = Configuration()
    config.tempDirectory = directory.appendingPathComponent("work").path
    let service = RPUService(tools: tools, temp: config.tempURL)
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    let asset = try inspector.inspect(base, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    var options = HybridOptions(input: base, configuration: config)
    options.useDonorRPU = false; options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
    options.fix.fixL6 = false
    options.sync = .manual; options.donorSources = [donor, sidecar]
    options.remux.chapterSource = donor
    let donorTracks = donorAsset.tracks.filter { $0.kind != .video }.map { track in
        var selected = track
        selected.selected = true
        return selected
    }
    let tracks = TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: [])
        + donorTracks + [Subtitles.track(at: sidecar)]
    let constantPTS = picturePTS.indices.map { picturePTS[0] + Double($0) / 24 }
    for (format, origin, fps, expectedPTS, sample) in [
        (HybridOutput.mkv, 0.0, "", picturePTS, false), (.mp4, 10.0, "", picturePTS, false),
        (.mkv, 0.0, "24", constantPTS, false), (.mp4, 10.0, "24", constantPTS, false),
        (.mkv, picturePTS[0], "24", constantPTS, true), (.mp4, picturePTS[0], "24", constantPTS, true)
    ] {
        options.output = format
        options.fps = fps
        options.shift = sample ? 7 : 0
        options.remux.sampleSeconds = sample ? 0.25 : nil
        let variant = sample ? "-sample" : (fps.isEmpty ? "-source-timing" : "-fixed-rate")
        options.remux.outputDirectory = directory.appendingPathComponent(format.rawValue + variant)
        var selected = tracks
        if sample {
            for index in selected.indices where selected[index].source == base && selected[index].kind == .audio {
                selected[index].selected = true
            }
        }
        let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: selected, options: options, donorAsset: donorAsset)
        if format == .mp4, !sample {
            let stopping = ToolRunner()
            do {
                _ = try HybridJob(plan: plan, tools: tools, service: service, runner: stopping) { event in
                    if event.stage == "DV configuration", event.level == .success { stopping.cancel() }
                }.run()
                throw DoviRemuxerError("Hybrid should stop after publishing the MP4 mux input.")
            } catch is CancellationError {}
            try expect(try plan.resumeArtifacts().first?.kind == .muxMKV,
                       "The next run can reuse the prepared Matroska video.")
        }
        let fpsWarning = Mutex(false)
        let outputs = try HybridJob(plan: plan, tools: tools, service: service, runner: runner) { event in
            if event.level == .warning, event.message.contains("different frame rates") { fpsWarning.withLock { $0 = true } }
        }.run()
        try expect(fpsWarning.withLock { $0 }, "Hybrid warns about Donor frame rate mismatch and still publishes the mux")
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_packets", "-show_chapters", "-show_entries",
            "format=duration:stream=index,codec_type,start_time,display_aspect_ratio:packet=stream_index,pts_time:chapter=start_time:chapter_tags=title",
            "-of", "json", outputs[0].path]),
            job: "Hybrid timeline", stage: "Verify", capture: true)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let streams = json?["streams"] as? [[String: Any]]
        let picture = streams?.first { $0["codec_type"] as? String == "video" }
        let sound = streams?.first { $0["codec_type"] as? String == "audio" }
        let audioStart = (sound?["start_time"] as? String).flatMap(Double.init) ?? -1
        let videoIndex = picture?["index"] as? Int
        let pts = (json?["packets"] as? [[String: Any]] ?? []).compactMap { packet -> Double? in
            guard packet["stream_index"] as? Int == videoIndex, let value = packet["pts_time"] as? String else { return nil }
            return Double(value)
        }.sorted()
        try expect(pts.count == expectedPTS.count && zip(pts, expectedPTS).allSatisfy { abs($0 - ($1 - origin)) < 0.002 },
                   "Hybrid \(format.title) uses \(fps.isEmpty ? "source timing" : "the requested FPS and Base start"); got \(pts)")
        try expect(picture?["display_aspect_ratio"] as? String == "5:3", "Hybrid \(format.title) preserves Base DAR")
        let audioTimes = (streams ?? []).filter { $0["codec_type"] as? String == "audio" }
            .compactMap { ($0["start_time"] as? String).flatMap(Double.init) }
        if sample {
            let duration = ((json?["format"] as? [String: Any])?["duration"] as? String).flatMap(Double.init) ?? 0
            try expect((0.20...0.30).contains(duration) && audioTimes.count == 3 && (0...0.024).contains(audioTimes[0])
                       && abs(audioTimes[1] - 0.05) < 0.002 && (0...0.024).contains(audioTimes[2]),
                       "Hybrid \(format.title) Sample clips leading and trailing audio, retaining a genuine Base audio delay; got \(duration) s and \(audioTimes)")
        } else {
            try expect(abs(audioStart - (10.0 - origin)) < 0.002 && audioTimes.count == 2 && abs(audioTimes[1] - (10.250 - origin)) < 0.002,
                       "Hybrid \(format.title) aligns Base and Donor audio; got \(audioTimes)")
        }
        let donorOrigin = origin + (sample ? 7.0 / 24 : 0)
        let subtitleTimes = (streams ?? []).filter { $0["codec_type"] as? String == "subtitle" }.compactMap { stream -> Double? in
            let packets = json?["packets"] as? [[String: Any]] ?? []
            return packets.filter { $0["stream_index"] as? Int == stream["index"] as? Int }
                .compactMap { ($0["pts_time"] as? String).flatMap(Double.init) }.first { $0 > 0 }
        }
        try expect(subtitleTimes.count == 2 && zip(subtitleTimes, [10.750, 10.875]).allSatisfy { abs($0 - ($1 - donorOrigin)) < 0.002 },
                   "Hybrid \(format.title) aligns embedded and external Donor SRT; got \(subtitleTimes)")
        let copy = try SRTDocument(String(contentsOf: outputs[1], encoding: .utf8))
        try expect(copy.cues.first?.start == Int64(((10.875 - donorOrigin) * 1000).rounded()), "External Donor SRT copy uses the same timeline")
        let chapter = (json?["chapters"] as? [[String: Any]])?.first { ($0["tags"] as? [String: String])?["title"] == "Donor chapter" }
        let chapterStart = (chapter?["start_time"] as? String).flatMap(Double.init) ?? -1
        try expect(abs(chapterStart - (10.750 - donorOrigin)) < 0.002, "Donor chapter uses the same timeline; got \(chapterStart)")
    }
}

private func checkUnchangedBaseResumption(_ root: URL, raw: URL, tools: Tools, runner: ToolRunner) throws {
    for profile in [8, 5] {
        let directory = root.appendingPathComponent("unchanged-base-\(profile)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = Configuration(); config.tempDirectory = directory.appendingPathComponent("temp").path
        let fixtureService = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        let rpu = try fixtureService.sync(RPUFixtures.file("profile\(profile).bin"), baseFrames: 6, shift: 0, runner: runner)
        let video = directory.appendingPathComponent("Base.hevc"), base = directory.appendingPathComponent("Base.mkv")
        try fixtureService.inject(rpu, into: raw, output: video, source: raw, runner: runner)
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "=" + video.path], allowedExitCodes: [0, 1]), job: "Base", stage: "fixture")
        let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(base, runner: runner)
        var export = ExportOptions(configuration: config)
        export.kinds = [.rpu]; export.outputDirectory = directory.appendingPathComponent("mkv")
        let original = try ExportPlan(input: base, asset: asset, options: export).task(tools: tools, service: fixtureService).run(runner, { _ in })[0]
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        if profile == 8 {
            var remux = RemuxOptions(input: base, configuration: config)
            remux.outputDirectory = export.outputDirectory!; remux.filename = "Remux"; remux.format = .mkv
            remux.rpu.enabled = true; remux.rpu.l5 = .constant
            remux.rpu.area = try service.activeArea(original, runner: runner).segments(frames: 6)[0].area
            remux.rpu.fixL6 = false; remux.rpu.firstCut = false; remux.rpu.edgeCuts = false; remux.rpu.lastCut = false
            let tracks = TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: [])
            let injected = Mutex(false)
            let plan = try RemuxJob(tools: tools, runner: runner, service: service).run(RemuxRequest(asset: asset, tracks: tracks, options: remux)) { event in
                if event.level == .command, event.message.contains("inject-rpu") { injected.withLock { $0 = true } }
            }
            try expect(try !injected.withLock { $0 } && FileChecksum.sha256(service.extract(plan.output, runner: runner)) == FileChecksum.sha256(rpu),
                       "Remux skips injection when a verified RPU from Export already matches Fix RPU")
        }
        for format in [HybridOutput.mkv, .mp4] {
            var options = HybridOptions(input: base, configuration: config)
            options.useDonorRPU = false; options.output = format; options.fps = "24"
            options.remux.outputDirectory = directory.appendingPathComponent(format.rawValue)
            options.fix.l5Mode = .keep; options.fix.fixL6 = false
            options.fix.firstCut = false; options.fix.edgeCuts = false
            let plan = try HybridPlan(base: base, asset: asset, options: options)
            var failing = config
            failing.tools[format == .mp4 ? "ffmpeg" : "mkvmerge"] = "/usr/bin/false"
            var failure: String?
            do {
                _ = try HybridJob(plan: plan, tools: Tools(configuration: failing), service: service, runner: runner).run()
            } catch { failure = error.localizedDescription }
            try expect(failure != nil && (try plan.workingStore().candidates(.finalRPU, recipe: plan.workingRecipe()).contains(where: \.verified)),
                       "A failed unchanged Profile \(profile) Base \(format.rawValue) mux retains Final RPU: \(failure ?? "unexpected success")")
            let events = Mutex<[LogEvent]>([])
            let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner, log: { event in events.withLock { $0.append(event) } }).run()[0]
            try expect(!events.withLock { $0.contains { $0.level == .command && ($0.stage == "Base HEVC" || $0.message.contains("inject-rpu")) } },
                       "Retry directly remuxes unchanged Profile \(profile) Base, including Originals from Export")
            try expect(try FileChecksum.sha256(service.extract(output, runner: runner)) == FileChecksum.sha256(rpu),
                       "Unchanged Base retry preserves every Profile \(profile) RPU byte in \(format.rawValue)")
        }
        if profile == 5 {
            try checkSampledProfile5Base(directory, base: base, video: video, rpu: rpu, config: config, tools: tools, runner: runner)
            let donor = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: runner)
            var replacement = HybridOptions(input: base, configuration: config)
            replacement.wholeRPU = true; replacement.sync = .manual; replacement.fps = "24"
            replacement.remux.outputDirectory = directory.appendingPathComponent("Replacement")
            replacement.fix.l5Mode = .keep; replacement.fix.fixL6 = false
            replacement.fix.firstCut = false; replacement.fix.edgeCuts = false; replacement.fix.lastCut = false
            replacement.output = .mkv
            do {
                _ = try HybridPlan(base: base, donor: donor, asset: asset, options: replacement)
                throw NSError(domain: "Profile 5 Base replacement video accepted by planner", code: 1)
            } catch let error as DoviRemuxerError {
                try expect(error.localizedDescription.contains("Profile 5 Base requires RPU output"),
                           "Known Profile 5 Base replacement is rejected before processing")
            }
            replacement.output = .hevc
            do {
                let plan = try HybridPlan(base: video, donor: donor, options: replacement)
                _ = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()
                throw NSError(domain: "Raw Profile 5 Base replacement video accepted without metadata", code: 1)
            } catch let error as DoviRemuxerError {
                try expect(error.localizedDescription.contains("Profile 5 Base requires RPU output"),
                           "Extracted Profile 5 Base replacement is rejected without inspector metadata")
            }
            replacement.output = .rpu
            let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: replacement)
            let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
            try expect(try Data(contentsOf: output) == Data(contentsOf: donor),
                       "Profile 5 Base replacement still produces the complete Donor RPU on RPU output")
            var changed = HybridOptions(input: base, configuration: config)
            changed.useDonorRPU = false; changed.output = .mkv; changed.fps = "24"
            changed.fix.l5Mode = .manual; changed.fix.area = ActiveArea(top: 2)
            changed.fix.fixL6 = false; changed.fix.firstCut = false; changed.fix.edgeCuts = false
            for sample: Double? in [nil, 0.125] {
                changed.remux.sampleSeconds = sample
                do {
                    _ = try HybridPlan(base: base, asset: asset, options: changed).prepare(service: service, runner: runner)
                    throw NSError(domain: "Changed Profile 5 injection accepted", code: 1)
                } catch let error as DoviRemuxerError {
                    try expect(error.localizedDescription.contains("Profile 5 RPU injection is blocked"),
                               "Changing Profile 5 RPU still blocks full and sampled video injection")
                }
            }
        }
    }
}

private func checkSampledProfile5Base(_ root: URL, base: URL, video: URL, rpu: URL, config: Configuration,
                                      tools: Tools, runner: ToolRunner) throws {
    let original = try Data(contentsOf: rpu)
    let failingMux = root.appendingPathComponent("fail-mux")
    try "#!/bin/sh\nexit 2\n".write(to: failingMux, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingMux.path)
    for format in [HybridOutput.mkv, .mp4] {
        let source = root.appendingPathComponent("Sample-" + format.rawValue + ".mkv")
        try FileManager.default.copyItem(at: base, to: source)
        var config = config; config.tempDirectory = root.appendingPathComponent("sample-" + format.rawValue + "-temp").path
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
        let borrowed = root.appendingPathComponent(try MediaName.derivedName(source, suffix: "Base.hevc"))
        try FileManager.default.copyItem(at: video, to: borrowed)
        let borrowedStamp = try FileStamp(borrowed)
        var options = HybridOptions(input: source, configuration: config)
        options.useDonorRPU = false; options.output = format; options.fps = "24"
        options.remux.sampleSeconds = 0.125
        options.remux.outputDirectory = root.appendingPathComponent("sample-" + format.rawValue)
        options.fix.l5Mode = .keep; options.fix.fixL6 = false
        options.fix.firstCut = false; options.fix.edgeCuts = false
        let plan = try HybridPlan(base: source, asset: asset, options: options)
        let store = try plan.workingStore(), recipe = try plan.workingRecipe()
        if format == .mp4 {
            try store.remember(.baseHEVC, recipe: recipe, files: [borrowedStamp], owned: false)
        }
        var failing = config
        failing.tools["mkvmerge"] = failingMux.path
        var failure: ToolFailure?
        do { _ = try HybridJob(plan: plan, tools: Tools(configuration: failing), service: service, runner: runner).run() }
        catch let error as ToolFailure { failure = error }
        let hybrid = try TemporaryStorage.operationDirectory(source, kind: "hybrid", root: config.tempURL)
        let savedSample = TaskWorkspace.cachedFiles("Base sample", inputs: [source], settings: recipe, folder: hybrid)
        let savedHEVC = try store.candidates(.baseHEVC, recipe: recipe).contains { $0.verified && $0.owned }
        try expect(failure?.command.executable == failingMux
                   && (!savedSample.isEmpty || savedHEVC),
                   "Unchanged Profile 5 sample completes its frame-limited copy before a downstream failure")
        if format == .mp4 {
            failing = config; failing.tools["ffmpeg"] = "/usr/bin/false"
            failure = nil
            do { _ = try HybridJob(plan: plan, tools: Tools(configuration: failing), service: service, runner: runner).run() }
            catch let error as ToolFailure { failure = error }
            try expect(failure?.command.executable.path == "/usr/bin/false"
                       && (try store.candidates(.muxMKV, recipe: recipe).contains { $0.verified && $0.owned }),
                       "Profile 5 MP4 keeps its configured video after a downstream failure")
            for candidate in try store.candidates(.finalRPU, recipe: recipe) where candidate.owned {
                try FileManager.default.removeItem(at: candidate.url)
            }
            var rawOptions = options; rawOptions.output = .hevc
            let rawPlan = try HybridPlan(base: source, asset: asset, options: rawOptions)
            do {
                _ = try HybridJob(plan: rawPlan, tools: tools, service: service, runner: runner).run()
                throw NSError(domain: "Cached Profile 5 raw output accepted", code: 1)
            } catch let error as DoviRemuxerError {
                try expect(error.localizedDescription.contains("Profile 5 RPU injection is blocked"),
                           "A cached Profile 5 container does not bypass the raw-output restriction")
            }
        }
        let events = Mutex<[LogEvent]>([])
        let output = try HybridJob(plan: plan, tools: tools, service: service, runner: runner,
                                   log: { event in events.withLock { $0.append(event) } }).run()[0]
        let extracted = try service.extract(output, runner: runner)
        let metadata = try service.summary(extracted, runner: runner)
        let bytes = try Data(contentsOf: extracted)
        try expect(metadata.profile == 5 && (1...3).contains(metadata.frames) && original.starts(with: bytes),
                   "Profile 5 sample retains the original RPU bytes for its prefix")
        try expect(try service.videoFrameCount(output, runner: runner) == metadata.frames,
                   "Profile 5 sample keeps one original RPU for every copied video frame")
        try expect(try FileStamp(borrowed) == borrowedStamp, "Profile 5 sampling preserves unknown full-length borrowed HEVC")
        try expect(!events.withLock { $0.contains { $0.level == .command && (["Base HEVC", "Base sample"].contains($0.stage) || $0.message.contains("inject-rpu")) } },
                   "Profile 5 sample retry remuxes original video without demux or injection")
    }
}

private func checkResumedHEVCCleanup(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default
    for kind in [WorkingFileKind.hybridHEVC, .muxMKV] {
        for owned in [false, true] {
            let directory = root.appendingPathComponent("resume-hevc-cleanup-\(kind.rawValue)-\(owned)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let input = directory.appendingPathComponent("Movie.hevc")
            try fm.copyItem(at: source, to: input)
            var configuration = Configuration(); configuration.tempDirectory = directory.appendingPathComponent("work").path
            try TemporaryStorage.prepare(configuration.tempURL)
            let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
            let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(input, runner: runner)
            var options = HybridOptions(input: input, configuration: configuration)
            options.useDonorRPU = false; options.output = .hevc; options.fps = "24"
            options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
            options.remux.outputDirectory = directory.appendingPathComponent("output")
            let plan = try HybridPlan(base: input, asset: asset, options: options)
            let store = try plan.workingStore(), recipe = try plan.workingRecipe(), cached = try store.path(kind, recipe: recipe)
            try fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            func write(_ destination: URL) throws {
                if kind == .muxMKV {
                    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", destination.path, "--default-duration", "0:24fps", "=" + input.path], allowedExitCodes: [0, 1]), job: "fixture", stage: "fixture")
                } else { try fm.copyItem(at: input, to: destination) }
            }
            let files: [FileStamp]
            if owned {
                let workspace = try TaskWorkspace(input: input, kind: "hybrid", root: configuration.tempURL, runner: runner, log: { _ in })
                files = try workspace.stage("Recovered video", inputs: [input], outputs: [cached]) { try write($0[0]) }
            } else { try write(cached); files = [try FileStamp(cached)] }
            try store.remember(kind, recipe: recipe, files: files, owned: owned,
                               metadata: WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8))
            let result = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()[0]
            try expect(fm.fileExists(atPath: cached.path) == !owned, "Finishing HEVC removes owned \(kind.title), retaining borrowed video")
            try expect(try FileChecksum.sha256(service.extract(result, runner: runner)) == FileChecksum.sha256(service.extract(input, runner: runner)),
                       "Resumed \(kind.title) preserves every RPU byte in final HEVC")
        }
    }
}

private func checkPublishedHybridReuse(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    for format in [HybridOutput.mkv, .mp4, .hevc] {
        var configuration = Configuration()
        configuration.tempDirectory = root.appendingPathComponent("published-\(format.rawValue)-temp").path
        let base = root.appendingPathComponent("Published-\(format.rawValue).hevc")
        try FileManager.default.copyItem(at: source, to: base)
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(base, runner: runner)
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        var options = HybridOptions(input: base, configuration: configuration)
        options.useDonorRPU = false; options.output = .hevc; options.fps = "24"
        options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 2)
        options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
        let outputPath = root.appendingPathComponent("published-\(format.rawValue)-output").path
        options.remux.outputDirectory = URL(fileURLWithPath: outputPath)
        let first = try HybridPlan(base: base, asset: asset, options: options)
        let hevc = try HybridJob(plan: first, tools: tools, service: service, runner: runner).run()[0]
        let retained = try FileStamp(hevc)
        options.remux.outputDirectory = URL(fileURLWithPath: outputPath)
        let restarted = try HybridPlan(base: base, asset: asset, options: options)
        let reused = try HybridJob(plan: restarted, tools: tools, service: service, runner: runner).run()[0]
        try expect(try FileStamp(reused) == retained, "Rebuilding a Hybrid plan after its output directory was created reuses the result")
        options.output = format
        if format == .hevc { options.remux.outputDirectory.appendPathComponent("copy") }
        let next = try HybridPlan(base: base, asset: asset, options: options)
        let movie = try HybridJob(plan: next, tools: tools, service: service, runner: runner).run()[0]
        try expect((try? FileStamp(hevc)) == retained, "A published HEVC survives later \(format.rawValue) reuse")
        try expect(try FileChecksum.sha256(service.extract(movie, runner: runner)) == FileChecksum.sha256(service.extract(hevc, runner: runner)),
                   "Reusing a published HEVC preserves all RPU bytes")
        if format == .hevc {
            try FileManager.default.removeItem(at: hevc)
            _ = try TemporaryStorage.clean(configuration.tempURL)
            func injections(_ options: HybridOptions) throws -> Int {
                let commands = Mutex(0), fresh = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
                _ = try HybridJob(plan: HybridPlan(base: base, asset: asset, options: options), tools: tools, service: fresh, runner: runner) { event in
                    if event.level == .command, event.message.contains("inject-rpu") { commands.withLock { $0 += 1 } }
                }.run()
                return commands.withLock { $0 }
            }
            options.output = .mkv
            try expect(try injections(options) == 0, "A published copy is reused after the original result and working files are gone")
            options.fix.area = ActiveArea(top: 4); options.remux.filename = "Changed L5"
            try expect(try injections(options) == 1, "A published copy is not reused for different L5")
        }
    }
}

private func checkResumedGenerateCleanup(_ root: URL, source: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default
    var configuration = Configuration(); configuration.tempDirectory = root.appendingPathComponent("resume-cleanup-temp").path
    try TemporaryStorage.prepare(configuration.tempURL)
    var options = GenerateOptions(input: source, configuration: configuration)
    options.output = .mkv; options.fps = "24"; options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("resume-cleanup-output")
    let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(source, runner: runner)
    let plan = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options), recipe = try plan.workingRecipe(), layersRecipe = try plan.felLayerRecipe()
    let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(), temp: configuration.tempURL, options: options.remux.workingFiles)
    let video = try store.path(.hybridHEVC, recipe: recipe), bl = try store.path(.felLayers, recipe: layersRecipe, component: "BL"), el = try store.path(.felLayers, recipe: layersRecipe, component: "EL")
    let borrowed = root.appendingPathComponent("borrowed-base.hevc"), generated = try store.path(.generatedRPU, recipe: recipe)
    let metadata = WorkingFileMetadata(profile: 8, frames: 6, baseProfile: 8)
    try fm.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: generated.deletingLastPathComponent(), withIntermediateDirectories: true)
    for file in [video, borrowed] { try fm.copyItem(at: source, to: file) }
    try fm.copyItem(at: rpu, to: generated)
    let retained = try [borrowed, generated].map(FileStamp.init)
    try store.remember(.hybridHEVC, recipe: recipe, files: [video], owned: false, metadata: metadata)
    try store.remember(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: false), files: [borrowed], owned: false)
    do {
        let workspace = try TaskWorkspace(input: source, kind: "generate", root: configuration.tempURL, runner: runner, log: { _ in })
        try workspace.stage("FEL BL and EL", inputs: [source], settings: layersRecipe, outputs: [bl, el]) { files in
            for file in files { try fm.copyItem(at: source, to: file) }
        }
        try store.remember(.felLayers, recipe: layersRecipe, files: [bl, el], owned: true)
        try store.remember(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: true), files: [bl], owned: true)
        try workspace.removeTemporary(el)
    }
    configuration.tools["cm_analyze"] = "/missing/cm_analyze"
    var failing = configuration; failing.tools["mkvmerge"] = "/usr/bin/false"
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    var failed = false
    do { _ = try GenerateJob(plan: plan, tools: Tools(configuration: failing), service: service, configuration: failing, runner: runner).run() }
    catch { failed = true }
    try expect(failed && fm.fileExists(atPath: bl.path), "Failed downstream mux retains owned Generate BL for retry")
    let produced = try GenerateJob(plan: plan, tools: Tools(configuration: configuration), service: service, configuration: configuration, runner: runner).run()[0]
    try expect(!fm.fileExists(atPath: bl.path) && (try [borrowed, generated].map(FileStamp.init)) == retained,
               "Successful downstream resumption removes owned BL, preserving borrowed video and RPU")
    try expect(try FileChecksum.sha256(service.extract(produced, runner: runner)) == FileChecksum.sha256(rpu),
               "Resumed mux keeps the original RPU bytes")
    let published = try FileStamp(produced)
    options.remux.outputDirectory = URL(fileURLWithPath: options.remux.outputDirectory.path)
    let restarted = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
    let reused = try GenerateJob(plan: restarted, tools: Tools(configuration: configuration), service: service, configuration: configuration, runner: runner).run()[0]
    try expect(try FileStamp(reused) == published, "Rebuilding a Generate plan after its output directory was created reuses the result")
}
