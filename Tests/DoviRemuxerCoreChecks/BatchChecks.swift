import Foundation
import DoviRemuxerCore

func checkBatchRules() throws {
    let batchSource = URL(fileURLWithPath: "/Show.2020.S01E02.1080p.mkv")
    var batchTracks = [Track(source: batchSource, index: 0, kind: .video, codec: "hevc"),
                       Track(source: batchSource, index: 1, kind: .audio, codec: "truehd"),
                       Track(source: batchSource, index: 2, kind: .audio, codec: "ac3"),
                       Track(source: batchSource, index: 3, kind: .audio, codec: "ac3"),
                       Track(source: batchSource, index: 4, kind: .subtitles, codec: "subrip"),
                       Track(source: batchSource, index: 5, kind: .subtitles, codec: "hdmv_pgs_subtitle")]
    for i in batchTracks.indices { batchTracks[i].language = i < 3 ? "eng" : "pol" }
    let batchAttachment = try JSONDecoder().decode(Attachment.self, from: Data(#"{"id":1,"name":"font","selected":true}"#.utf8))
    let batchAsset = MediaAsset(url: batchSource, tracks: batchTracks, chapterCount: 3, attachments: [batchAttachment])
    var batchRules = BatchRules(configuration: Configuration())
    batchRules.outputDirectory = URL(fileURLWithPath: "/output")
    batchRules.audioLanguages = ["pl"]; batchRules.srtLanguages = ["pl"]
    batchRules.createSubfolder = true; batchRules.keepChapters = false; batchRules.keepAttachments = false
    let batchRequest = batchRules.request(for: batchAsset, subtitles: [Subtitles.track(at: URL(fileURLWithPath: "/Show.eng.srt"))])
    try expect(batchRequest.chosen.filter { $0.kind == .audio }.map(\.index) == [1, 2, 3], "batch reuses TrueHD/compat and additional-language rules in source order")
    try expect(batchRequest.chosen.filter { $0.kind == .subtitles }.map(\.codec) == ["subrip", "subrip"], "batch keeps internal configured SRT and external SRT, excluding bitmap")
    try expect(batchRequest.asset.attachments.isEmpty && !batchRequest.options.keepChapters, "batch can omit chapters and attachments")
    try expect(try batchRequest.plan().output.path == "/output/S01E02/Show S01E02.mkv", "batch derives episode subfolder, filename and title without year")
    batchRules.autoSubtitles = false
    try expect(!batchRules.request(for: batchAsset, subtitles: [Subtitles.track(at: URL(fileURLWithPath: "/Show.eng.srt"))]).chosen.contains(where: \.isExternal), "batch can disable external subtitles")
    batchRules.createSubfolder = false
    let collisionPlans = try ["/first/Troy.2004.mkv", "/second/Troy.2005.mkv"].map { path in
        let input = URL(fileURLWithPath: path)
        let track = Track(source: input, index: 0, kind: .video, codec: "hevc")
        return try batchRules.request(for: MediaAsset(url: input, tracks: [track]), subtitles: []).plan()
    }
    try expect(Batch.conflicts(in: collisionPlans).count == 2, "batch flags both inputs sharing a destination before either runs")
    try expect(Batch.conflicts(in: Array(collisionPlans.prefix(1))).isEmpty, "a single selected input has no queue conflict")
    let sidecarCollisions = try collisionPlans.enumerated().map { index, plan in
        var request = plan.request
        request.options.format = index == 0 ? .mkv : .mp4
        request.tracks.append(Subtitles.track(at: URL(fileURLWithPath: "/\(index)/Troy.eng.srt")))
        return try request.plan()
    }
    try expect(Set(sidecarCollisions.map(\.output)).count == 2 && Batch.conflicts(in: sidecarCollisions).count == 2, "distinct MKV/MP4 outputs cannot share a copied SRT destination")
}

func checkConfigurationFile(_ file: URL) throws {
    var config = Configuration()
    config.remux.audioLanguages = ["pl", "eng"]
    config.rememberOutputDirectory = true
    config.tools["cm_analyze"] = "/path with spaces/cm_analyze"
    try config.save(to: file)
    let loaded = try Configuration.load(from: file)
    try expect(loaded.remux.audioLanguages == ["pl", "eng"] && loaded.rememberOutputDirectory && loaded.tools == config.tools, "JSON round trip")
    try expect(try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: file)) == loaded,
               "Saved settings are standard JSON")
    try """
    {
      // Partial settings can use JSON5 syntax.
      remux: { srt_languages: ['pl'], },
    }
    """.write(to: file, atomically: true, encoding: .utf8)
    let partial = try Configuration.load(from: file)
    try expect(partial.remux.srtLanguages == ["pl"] && partial.tempDirectory == config.tempDirectory, "Partial JSON5 preserves defaults")
}

func checkBatchScan(_ folder: URL) throws {
    let inputs = folder.appendingPathComponent("inputs"), nested = inputs.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    for name in ["Video2.MKV", "Video10.ts", ".hidden.mkv", "ignored.srt", "nested/Video1.mp4"] {
        try Data().write(to: inputs.appendingPathComponent(name))
    }
    let alias = inputs.appendingPathComponent("alias.mkv")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: inputs.appendingPathComponent("Video2.MKV"))
    let top = try Batch.inputs([inputs, alias], recursive: false)
    try expect(top.map(\.lastPathComponent) == ["Video2.MKV", "Video10.ts"], "batch scans first level, deduplicates symlinks and sorts episode numbers naturally")
    try expect(Set(try Batch.inputs([inputs], recursive: true).map(\.lastPathComponent)) == ["Video1.mp4", "Video2.MKV", "Video10.ts"], "recursive batch includes nested video while excluding hidden and unsupported files")
    let missing = inputs.appendingPathComponent("missing.mkv")
    try expect(try Batch.inputs([missing], recursive: false) == [missing], "missing supported file reaches per-file validation instead of aborting the whole queue")
    do { _ = try Batch.inputs([inputs], recursive: true, checkCancellation: { throw CancellationError() }); throw DoviRemuxerError("batch scan should cancel") }
    catch is CancellationError { }
    let level3 = nested.appendingPathComponent("level3"), level4 = level3.appendingPathComponent("level4")
    try FileManager.default.createDirectory(at: level4, withIntermediateDirectories: true)
    let within = level3.appendingPathComponent("within.mkv"), outside = level4.appendingPathComponent("outside.mkv")
    try Data().write(to: within); try Data().write(to: outside)
    try expect(try Batch.inputs([inputs], recursive: true).contains(within) && !Batch.inputs([inputs], recursive: true).contains(outside), "Default depth includes root plus two nested levels")
    try expect(try Batch.inputs([inputs], recursive: true, maxLevels: 4).contains(outside), "Configured deeper scans include level four")
    try expect(try Batch.inputs([within, inputs.appendingPathComponent("Video2.MKV")], recursive: false) == [within, inputs.appendingPathComponent("Video2.MKV")], "Explicit input order is preserved")
    let empty = folder.appendingPathComponent("empty-scan")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    try expect(try !Batch.discoverInputs([empty], recursive: false, searchSubfoldersIfEmpty: true).recursive, "An empty deeper search does not enable Subfolders")
    try expect(try Watcher.scan(inputs, runner: ToolRunner()).contains(where: { $0.path == within.path }) && !Watcher.scan(inputs, runner: ToolRunner()).contains(where: { $0.path == outside.path }), "Watcher respects the same root-inclusive depth")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: empty.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: empty.path) }
    try expect((try? Watcher.scan(empty, runner: ToolRunner())) == nil, "Watcher reports a folder that it cannot read")
    try checkRemuxDrop(folder, inputs: inputs, alias: alias)
}

private func checkRemuxDrop(_ folder: URL, inputs: URL, alias: URL) throws {
    let movie = inputs.appendingPathComponent("Video2.MKV")
    let subtitle = inputs.appendingPathComponent("ignored.srt")
    let hevc = inputs.appendingPathComponent("replacement.HEVC")
    try Data().write(to: hevc)
    let mixed = try RemuxDrop([movie, alias, subtitle, hevc, subtitle])
    try expect(mixed.inputs == [movie] && mixed.auxiliary == [subtitle, hevc], "drop deduplicates main inputs and keeps SRT/HEVC as auxiliary files")
    try expect(try RemuxDrop([subtitle, hevc]).inputs.isEmpty, "auxiliary-only drop has no main input")
    try expect(try RemuxDrop([inputs, movie]).inputs == [movie, inputs.appendingPathComponent("Video10.ts")], "folder and overlapping explicit inputs are deduplicated")
    let one = folder.appendingPathComponent("one"), onlyNested = folder.appendingPathComponent("only-nested")
    try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true)
    try Data().write(to: one.appendingPathComponent("one.mp4"))
    try FileManager.default.createDirectory(at: onlyNested.appendingPathComponent("child"), withIntermediateDirectories: true)
    try Data().write(to: onlyNested.appendingPathComponent("child/nested.mkv"))
    try expect(try RemuxDrop([one]).inputs.count == 1, "single-film folder resolves to one main input")
    try expect(try RemuxDrop([onlyNested], recursive: true).inputs.count == 1, "explicit recursive drop includes nested video")
    let emptyDrop = try RemuxDrop([onlyNested])
    try expect(emptyDrop.inputs.isEmpty && emptyDrop.roots == [onlyNested], "drop preserves an empty top-level folder for explicit recursive scanning")
    let autoDrop = try RemuxDrop([onlyNested], searchSubfoldersIfEmpty: true)
    try expect(autoDrop.recursive && autoDrop.inputs == [onlyNested.appendingPathComponent("child/nested.mkv")], "empty shallow discovery enables subfolders and returns nested inputs")
    let shallowDrop = try RemuxDrop([one], searchSubfoldersIfEmpty: true)
    try expect(!shallowDrop.recursive && shallowDrop.inputs.count == 1, "a direct input keeps automatic subfolder discovery off")
    let filtered = try Batch.discoverInputs([inputs], recursive: false, searchSubfoldersIfEmpty: true, extensions: ["srt"])
    try expect(!filtered.recursive && filtered.inputs == [subtitle], "folder discovery uses the caller's supported extensions")
    let noMatches = try Batch.discoverInputs([onlyNested], recursive: false, searchSubfoldersIfEmpty: true, extensions: ["bin"])
    try expect(!noMatches.recursive && noMatches.inputs.isEmpty, "Subfolders stays unchanged when the deeper search has no supported inputs")
    try FileManager.default.createSymbolicLink(at: one.appendingPathComponent("nested"), withDestinationURL: onlyNested)
    try expect(try RemuxDrop([one]).inputs.count == 1, "automatic drop scan does not follow subfolders or directory symlinks")
    for rejected in [[inputs, subtitle], [hevc, inputs.appendingPathComponent("other.hevc")], [URL(string: "https://example.com/movie.mkv")!], [inputs.appendingPathComponent("other.txt")]] {
        do { _ = try RemuxDrop(rejected); throw DoviRemuxerError("invalid drop should fail") }
        catch let error as DoviRemuxerError { try expect(error.message != "invalid drop should fail", "invalid drop is rejected") }
    }
    do { _ = try RemuxDrop([one], checkCancellation: { throw CancellationError() }); throw DoviRemuxerError("drop scan should cancel") }
    catch is CancellationError { }
}
