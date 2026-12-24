import Foundation
import DoviRemuxerCore
import Synchronization

func checkHybrid(_ root: URL, source: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    let log: LogSink = { event in if ProcessInfo.processInfo.environment["DOVI_REMUXER_VERBOSE_CHECKS"] == "1" { FileHandle.standardError.write(Data((event.text + "\n").utf8)) } }
    let tools = service.tools, count = try service.summary(rpu, runner: runner, log: log).frames
    let l6 = try RPUL6(values: [L6Metadata(minimum: 1, maximum: 1000, cll: 1200, fall: 400), L6Metadata(minimum: 1, maximum: 1000, cll: 1000, fall: 500)])
    try expect(l6.value.max_content_light_level == 1200 && l6.value.max_frame_average_light_level == 500 && l6.variable, "L6 takes independent maxima, not one selected frame")
    let cuts = try SceneCuts([0, 1, 2, 3, 20, 21, 22, count - 3, count - 2, count - 1])
    var cutOptions = RPUFixOptions(); cutOptions.lastCut = false
    let edits = try cutOptions.cutEdits(cuts, frames: count)
    try expect(edits["1-1"] == false && edits["2-2"] == false && edits["\(count - 2)-\(count - 2)"] == false && edits["21-21"] == nil, "only the middle of edge cut runs is cleared")
    let zero = try service.edit(rpu, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner, log: log)
    let letterboxed = try service.edit(rpu, json: Data(#"{"active_area":{"presets":[{"id":0,"top":276,"bottom":276,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner, log: log)
    let fallback = try service.fixed(zero, base: zero, donor: letterboxed, options: RPUFixOptions(), runner: runner, log: log)
    try expect(!fallback.l5Warning && (try fallback.l5?.segments(frames: count).first?.area.top) == 276, "nonzero Donor L5 is a resolved Auto source")
    let variableJSON = Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":100,"bottom":100,"left":0,"right":0}],"edits":{"all":0,"10-19":1}}}"#.utf8)
    let variable = try service.edit(rpu, json: variableJSON, runner: runner, log: log)
    let preserved = try service.fixed(variable, base: variable, donor: rpu, options: RPUFixOptions(), runner: runner, log: log)
    try expect(!preserved.l5Warning && (try preserved.l5?.segments(frames: count).count) == 3, "variable base L5, including zero ranges, is preserved")
    let noL5 = try service.edit(rpu, json: Data(#"{"active_area":{"drop_l5":"all"}}"#.utf8), runner: runner, log: log)
    let missing = try service.fixed(noL5, base: noL5, donor: letterboxed, options: RPUFixOptions(), runner: runner, log: log)
    try expect(!missing.l5Warning && (try missing.l5?.segments(frames: count).first?.area.top) == 276, "absent Base L5 permits resolved Donor L5")
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var options = HybridOptions(input: rpu, configuration: configuration)
    options.output = .rpu; options.sync = .manual; options.shift = 0
    options.remux.outputDirectory = root.appendingPathComponent("hybrid-results"); options.remux.filename = "Metadata"
    let plan = try HybridPlan(base: rpu, donor: variable, options: options)
    let output = try plan.task(tools: tools, service: service).run(runner, log)[0]
    try expect(try service.summary(output, runner: runner, log: log).profile == 7 && service.summary(output, runner: runner, log: log).frames == count, "level transfer keeps P7 FEL and frame count")
    let retained = try FileStamp(output)
    _ = try plan.task(tools: tools, service: service).run(runner, log)
    try expect(try FileStamp(output) == retained, "completed Hybrid output is reused")
    options.wholeRPU = true; options.remux.outputDirectory = root.appendingPathComponent("hybrid-synced"); options.shift = 5
    options.fix.l5Mode = .keep; options.fix.fixL6 = false; options.fix.firstCut = false; options.fix.edgeCuts = false
    let synced = try HybridPlan(base: rpu, donor: variable, options: options).task(tools: tools, service: service).run(runner, log)[0]
    try expect(try service.frame(synced, index: 10, runner: runner, log: log) == service.frame(variable, index: 15, runner: runner, log: log), "standalone sync uses base N = donor N + shift exactly")
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner, log: log)
    options = HybridOptions(input: source, configuration: configuration)
    options.output = .mkv; options.sync = .manual; options.shift = 0
    options.remux.sampleSeconds = 0.5; options.remux.outputDirectory = root.appendingPathComponent("hybrid-results"); options.remux.filename = "Movie"
    let unknownRate = try HybridPlan.rpuSampling(frameRate: "0/0", hasDonor: false, donorTimingForMux: false, options: options)
    try expect(unknownRate.basePrefix?.frames == 12, "Without a reported rate Hybrid uses 23.976 FPS for the sample")
    var invalidOverride = options; invalidOverride.fps = "0/0"
    try expect((try? HybridPlan.rpuSampling(frameRate: "25", hasDonor: false, donorTimingForMux: false, options: invalidOverride)) == nil,
               "Hybrid rejects an explicitly entered invalid FPS")
    let film = try HybridPlan(base: source, donor: rpu, asset: asset, tracks: TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: ["pol"]), options: options)
    let workingVideo = try film.workingStore().path(.hybridHEVC, recipe: film.workingRecipe())
    let saved = root.appendingPathComponent("hybrid-checkpoint-link.hevc"), savedVideo = Mutex<URL?>(nil)
    let movie = try film.task(tools: tools, service: service).run(runner) { event in
        log(event)
        if event.stage == LogStage.mux, event.level == .success {
            try? FileManager.default.linkItem(at: workingVideo, to: saved)
            savedVideo.withLock { $0 = workingVideo }
        }
    }[0]
    let result = try Inspector(tools: tools, temp: root).inspect(movie, runner: runner, log: log)
    try expect(result.tracks.first?.dvProfile == 7 && result.tracks.contains(where: { $0.kind == .audio }), "one Hybrid job injects and muxes P7 with selected base audio")
    let movieRPU = try service.extract(movie, runner: runner, log: log)
    let packets = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-count_packets", "-select_streams", "V:0",
        "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0", movie.path]), job: "Hybrid reference", stage: "Sample", capture: true)
    let movieFrames = Int(String(decoding: packets, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    let rpuFrames = try service.summary(movieRPU, runner: runner, log: log).frames
    let sampleFPS = try MediaTime.fps(asset.tracks.first(where: { $0.kind == .video })?.frameRate ?? "")
    try expect(movieFrames == rpuFrames && (1...Int(ceil(0.5 * sampleFPS))).contains(rpuFrames),
               "sample Hybrid video and RPU have the same frame count within the requested duration")
    let movieStamp = try FileStamp(movie)
    guard let video = savedVideo.withLock({ $0 }) else { throw DoviRemuxerError("Missing Hybrid intermediate") }
    try expect(!FileManager.default.fileExists(atPath: video.path), "completed Hybrid removes the muxed HEVC")
    try FileManager.default.linkItem(at: saved, to: video)
    let resumed = Mutex<[LogEvent]>([])
    _ = try film.task(tools: tools, service: service).run(runner) { event in if event.level == .command { resumed.withLock { $0.append(event) } } }
    try expect(try FileStamp(movie) == movieStamp && !FileManager.default.fileExists(atPath: video.path) && resumed.withLock { $0.isEmpty },
               "finished Hybrid resumes interrupted cleanup without rebuilding HEVC or touching the final movie")
    try FileManager.default.removeItem(at: saved)
    options.remux.filename = "Existing subtitle"
    let subtitleDirectory = try HybridPlan(base: source, donor: rpu, asset: asset, tracks: film.tracks, options: options).outputURL().deletingLastPathComponent()
    let existingSRT = subtitleDirectory.appendingPathComponent("Existing subtitle.sample.pl.srt")
    try "1\n00:00:00,000 --> 00:00:01,000\nAlready placed\n".write(to: existingSRT, atomically: true, encoding: .utf8)
    let originalSubtitle = try FileStamp(existingSRT)
    let conflict = try HybridPlan(base: source, donor: rpu, asset: asset, tracks: film.tracks + [Subtitles.track(at: existingSRT)], options: options)
    do {
        _ = try conflict.task(tools: tools, service: service).run(runner, log)
        throw DoviRemuxerError("Sample overwrote an existing full-length SRT")
    } catch let error as RemuxConflict {
        try expect(error.destination == existingSRT && FileStamp(existingSRT) == originalSubtitle,
                   "Hybrid Sample reports the conflicting SRT and preserves it")
    }
    try "1\n00:00:00,000 --> 00:00:00,030\nAlready placed\n".write(to: existingSRT, atomically: true, encoding: .utf8)
    let subtitleStamp = try FileStamp(existingSRT)
    let withSRT = try HybridPlan(base: source, donor: rpu, asset: asset, tracks: film.tracks + [Subtitles.track(at: existingSRT)], options: options)
    let placed = try withSRT.task(tools: tools, service: service).run(runner, log)
    try expect(placed.count == 1 && FileStamp(existingSRT) == subtitleStamp, "Hybrid muxes an already clipped SRT without rewriting it")
    try expect(try Inspector(tools: tools, temp: root).inspect(placed[0], runner: runner).tracks.contains { $0.codec == "subrip" }, "already placed SRT remains muxed")
    let p8 = try service.edit(rpu, json: Data(#"{"mode":2}"#.utf8), runner: runner, log: log)
    options.wholeRPU = true; options.output = .mp4; options.remux.filename = "P8 movie"
    let lossyOnly = film.tracks.map { track in var track = track; if track.lossless { track.selected = false }; return track }
    let p8Plan = try HybridPlan(base: source, donor: p8, asset: asset, tracks: lossyOnly, options: options)
    let p8Movie = try p8Plan.task(tools: tools, service: service).run(runner, log)[0]
    let p8Asset = try Inspector(tools: tools, temp: root).inspect(p8Movie, runner: runner, log: log)
    try expect(p8Asset.tracks.first?.dvProfile == 8, "whole P8.1 drops P7 EL and muxes MP4 with DV configuration")
    options.output = .rpu; options.remux.sampleSeconds = nil; options.remux.filename = "One source"
    let one = try HybridPlan(base: variable, options: options).task(tools: tools, service: service).run(runner, log)[0]
    try expect(try service.activeArea(one, runner: runner).segments(frames: count).count == 3, "single-source fix preserves full variable L5")
    let cm29 = try service.edit(rpu, json: Data(#"{"remove_cmv4":true}"#.utf8), runner: runner, log: log)
    options.wholeRPU = false; options.remux.filename = "CM4 transfer"
    let cm4 = try HybridPlan(base: cm29, donor: rpu, options: options).task(tools: tools, service: service).run(runner, log)[0]
    try expect(try service.summary(cm4, runner: runner).text.contains("CM v4.0") && service.summary(cm4, runner: runner).profile == 7, "CM4 transfer into CM2.9 keeps original profile")
    print("✓ Hybrid level transfer, L5 fallback/variable/missing, independent L6 maxima, sync, sample injection/mux and resume passed.")
}
