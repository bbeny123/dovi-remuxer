import Foundation
import DoviRemuxerCore

func checkSubtitleFilenameTags() throws {
    func track(_ name: String) -> Track { Subtitles.track(at: URL(fileURLWithPath: "/Film." + name + ".srt")) }
    let input = URL(fileURLWithPath: "/Film.mkv")
    var video = Track(source: input, index: 0, kind: .video, codec: "hevc"); video.mkvID = 0
    var config = Configuration(); config.createSubfolder = false; config.tempDirectory = FileManager.default.temporaryDirectory.path
    func plan(_ names: [String], commentary: Bool = true) throws -> RemuxPlan {
        var rules = BatchRules(configuration: config); rules.outputDirectory = URL(fileURLWithPath: "/Output"); rules.format = .mkv
        rules.skipCommentary.subtitles = commentary
        return try rules.request(for: MediaAsset(url: input, tracks: [video]), subtitles: names.map(track)).plan()
    }
    let copies = try plan(["en.sdh", "en", "en.forced", "en.commentary"], commentary: false).subtitles.map(\.destination.lastPathComponent)
    try expect(copies == ["Film.en.sdh.srt", "Film.en.srt", "Film.en.forced.srt", "Film.en.commentary.srt"], "Subtitle copies keep their flags: \(copies)")
    try expect(try plan(["en", "en.commentary"]).subtitles.count == 1, "Automatic selection skips an external commentary by its filename")
}

func checkCommentaryRules() throws {
    let source = URL(fileURLWithPath: "/Film.mkv")
    func track(_ index: Int, _ kind: TrackKind, _ codec: String, _ title: String = "") -> Track {
        var track = Track(source: source, index: index, kind: kind, codec: codec)
        track.language = "eng"; track.title = title; track.sourceTitle = title
        return track
    }
    let tracks = [track(0, .audio, "ac3", "Director's Commentary"), track(1, .audio, "truehd"), track(2, .audio, "ac3", "Cast commentary"),
                  track(3, .audio, "ac3"), track(4, .subtitles, "subrip"), track(5, .subtitles, "subrip", "Commentary")]
    func selected(_ tracks: [Track], all: Bool, _ rules: CommentaryRules) -> [Int] {
        TrackSelection.apply(to: tracks, audioLanguages: [], srtLanguages: [], audioAllLanguages: all, srtAllLanguages: all, skipCommentary: rules)
            .filter(\.selected).map(\.index)
    }
    var rules = CommentaryRules()
    try expect(rules.audio && rules.subtitles, "Commentary is skipped by default")
    try expect(selected(tracks, all: false, rules) == [1, 3], "The main and compatibility audio skip commentary")
    try expect(selected(tracks, all: true, rules) == [1, 3, 4], "All languages still skips commentary")
    try expect(selected([tracks[0]], all: false, rules) == [0], "Commentary stays selected when it is the only audio")
    rules.audio = false
    try expect(selected(tracks, all: true, rules) == [0, 1, 2, 3, 4], "Audio and subtitle settings are independent")
    rules.audio = true; rules.subtitles = false
    try expect(selected(tracks, all: true, rules) == [1, 3, 4, 5], "Subtitle commentary has its own setting")
    var edited = tracks; edited[3].title = "Commentary"
    try expect(selected(edited, all: true, CommentaryRules()) == [1, 3, 4], "Editing an output title does not change the selection")

    let settings = FileManager.default.temporaryDirectory.appendingPathComponent("commentary-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: settings) }
    try #"{"skip_commentary":{"audio":false}}"#.write(to: settings, atomically: true, encoding: .utf8)
    let config = try Configuration.load(from: settings)
    try expect(!config.skipCommentary.audio && config.skipCommentary.subtitles, "Omitted commentary settings keep their defaults")
    var export = ExportOptions(configuration: Configuration()); export.kinds = [.mp3, .srt]
    export.audioLanguages.all = true; export.srtLanguages.all = true
    func exported() throws -> [Int] {
        try ExportPlan(input: source, asset: MediaAsset(url: source, tracks: tracks), options: export).items.compactMap(\.track?.index)
    }
    try expect(Set(try exported()) == [1, 3, 4], "Export skips commentary with language rules")
    export.trackIDs = [tracks[0].id]
    try expect(try exported() == [0], "An explicit Export choice includes commentary")
    export.trackIDs = [tracks[0].id, tracks[4].id, tracks[5].id]
    let names = try ExportPlan(input: source, asset: MediaAsset(url: source, tracks: tracks), options: export).outputs.map(\.lastPathComponent)
    try expect(Set(names) == ["Film.mkv.en.commentary.track-0.mp3", "Film.mkv.track-4.en.srt", "Film.mkv.track-5.commentary.en.srt"],
               "Export filenames mark commentary: \(names)")
}

/// mkvmerge renames these codecs or ignores tracks that ffprobe lists.
func checkTransportAudioRemux(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 60)
    let fixtures: [(name: String, args: [String], audio: [Int], codec: String?)] = [
        ("LPCM.m2ts", ["-map", "1", "-c:a", "pcm_bluray", "-ac", "2", "-mpegts_m2ts_mode", "1"], [1], "pcm_s16le"),
        ("LATM.ts", ["-map", "1", "-c:a", "aac", "-ac", "2", "-mpegts_flags", "latm"], [1], "aac"),
        ("Unsupported.ts", ["-map", "1", "-c:a", "s302m", "-ac", "2", "-strict", "-2"], [], nil)
    ]
    for fixture in fixtures {
        let source = root.appendingPathComponent(fixture.name)
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=24:duration=1",
            "-f", "lavfi", "-i", "sine=duration=1:sample_rate=48000", "-map", "0", "-c:v", "libx265", "-x265-params", "pools=1:log-level=error"]
            + fixture.args + [source.path]), job: "fixture", stage: "fixture")
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent("transport-work").path
        try FileManager.default.createDirectory(at: config.tempURL, withIntermediateDirectories: true)
        var request = BatchRules(configuration: config).request(for: try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner), subtitles: [])
        for i in request.tracks.indices where request.tracks[i].kind == .audio { request.tracks[i].selected = fixture.audio.contains(request.tracks[i].index) }
        request.options.format = .mkv; request.options.outputDirectory = root.appendingPathComponent("transport-out")
        if fixture.name == "LATM.ts" {
            var automatic = request; automatic.options.format = .auto
            automatic.tracks[0].dvProfile = 8
            try expect(automatic.resolvedFormat == .mkv && automatic.mp4Problems == ["LATM audio"], "Auto avoids MP4 for LATM: \(automatic.mp4Problems)")
            var asset = automatic.asset; asset.tracks = automatic.tracks
            let hybrid = try HybridPlan(base: source, asset: asset, tracks: automatic.tracks, options: HybridOptions(input: source, configuration: config))
            var generation = GenerateOptions(input: source, configuration: config); generation.output = .auto
            let generate = try GeneratePlan(source: source, asset: asset, tracks: automatic.tracks, options: generation)
            try expect(hybrid.outputFiles().map(\.pathExtension) == ["mkv"] && generate.outputFiles().map(\.pathExtension) == ["mkv"], "Hybrid and Generate Auto avoid MP4 for LATM")
        }
        let output = try RemuxJob(tools: tools, runner: runner).run(request).output
        let audio = try Inspector(tools: tools, temp: config.tempURL).inspect(output, runner: runner).tracks.first { $0.kind == .audio }
        try expect(audio?.codec == fixture.codec, "\(fixture.name) remuxes to MKV: \(audio?.codec ?? "no audio")")
    }
    print("✓ Blu-ray PCM, LATM and unselected unsupported audio remux to MKV.")
}

func checkTrackDescriptions(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 60)
    let source = root.appendingPathComponent("Commentary.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=24:duration=1",
        "-f", "lavfi", "-i", "sine=duration=1", "-map", "0", "-map", "1", "-map", "1", "-map", "1", "-c:v", "libx265", "-x265-params", "pools=1:log-level=error", "-c:a", "ac3",
        "-metadata:s:a:0", "title=Release name", "-metadata:s:a:1", "title=Commentary by Director", "-metadata:s:a:2", "title=Cast and crew",
        "-disposition:a:2", "comment", source.path]), job: "fixture", stage: "fixture")
    let names = ["pt-BR", "zh-Hant", "en.sdh", "pt-XX"]
    for name in names {
        try "1\n00:00:00,100 --> 00:00:00,900\nText\n".write(to: root.appendingPathComponent("Commentary." + name + ".srt"), atomically: true, encoding: .utf8)
    }
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("descriptions-work").path
    try FileManager.default.createDirectory(at: config.tempURL, withIntermediateDirectories: true)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    let audio = asset.tracks.filter { $0.kind == .audio }
    try expect(Array(audio.map(\.title).dropFirst()) == ["Commentary by Director", "Cast and crew"] && audio[0].title != "Release name",
               "Automatic names keep commentary titles: \(audio.map(\.title))")
    var rules = BatchRules(configuration: config); rules.audioAllLanguages = true; rules.format = .mkv
    rules.outputDirectory = root.appendingPathComponent("descriptions-out")
    let tags = ["pt-BR", "zh-Hant", "pl-PL", "pt-PT", "en", "de-AT"].map { Subtitles.track(at: root.appendingPathComponent("Commentary." + $0 + ".srt")) }
    var copies = rules.request(for: asset, subtitles: tags)
    copies.options.copyExternalSRT = true; copies.options.sampleSeconds = nil
    copies.tracks[copies.tracks.count - 1].languageOverride = "eng"
    let copied = try copies.plan().subtitles.map { $0.destination.lastPathComponent.components(separatedBy: ".").dropFirst().joined(separator: ".") }
    try expect(copied == ["pt-BR.srt", "zh-Hant.srt", "pl.srt", "pt.srt", "en.srt", "en.2.srt"],
               "Copies keep a meaningful region or script, and an edited language replaces it: \(copied)")
    for sample in [nil, 0.5] {
        rules.sampleSeconds = sample
        var request = rules.request(for: asset, subtitles: names.map { Subtitles.track(at: root.appendingPathComponent("Commentary." + $0 + ".srt")) })
        try expect(request.chosen.filter { $0.kind == .audio }.map(\.index) == [1], "Titles and flags both identify commentary audio")
        let external = request.tracks.indices.filter { request.tracks[$0].isExternal }
        request.tracks[external[0]].forced = true; request.tracks[external[1]].isDefault = true
        let output = try RemuxJob(tools: tools, runner: runner).run(request).output
        let json = try JSONSerialization.jsonObject(with: runner.run(ToolCommand(tools["mkvmerge"], ["-J", output.path]), job: "fixture", stage: "fixture", capture: true)) as? [String: Any]
        let subtitles = (json?["tracks"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "subtitles" }.compactMap { $0["properties"] as? [String: Any] }
        let tags = subtitles.map { $0["language_ietf"] as? String ?? "" }, sdh = subtitles.map { $0["flag_hearing_impaired"] as? Bool ?? false }
        try expect(Array(tags.prefix(3)) == ["pt-BR", "zh-Hant", "en"] && !tags[3].contains("XX"), "MKV keeps known subtitle regions and scripts: \(tags)")
        try expect(sdh == [false, false, true, false], "MKV marks SDH subtitles")
        for (flag, index) in [("forced_track", 0), ("default_track", 1)] {
            try expect(subtitles.map { $0[flag] as? Bool ?? false } == (0..<4).map { $0 == index }, "MKV keeps edited \(flag)")
        }
    }
    // SRT carries SDH into MP4, and MP4 carries SDH and commentary flags into MKV.
    rules.sampleSeconds = nil; rules.format = .mp4; rules.outputDirectory = root.appendingPathComponent("flags-out")
    rules.skipCommentary.audio = false; rules.skipCommentary.subtitles = false; rules.srtAllLanguages = true
    let sdh = root.appendingPathComponent("Commentary.en.sdh.srt")
    var request = rules.request(for: asset, subtitles: [Subtitles.track(at: sdh)])
    for expected in [OutputFormat.mp4, .mkv] {
        request.options.format = expected
        let output = try RemuxJob(tools: tools, runner: runner).run(request).output
        let result = try Inspector(tools: tools, temp: config.tempURL).inspect(output, runner: runner)
        let probe = try JSONSerialization.jsonObject(with: runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_streams", "-of", "json", output.path]),
                                                                      job: "fixture", stage: "fixture", capture: true)) as? [String: Any]
        let flags = (probe?["streams"] as? [[String: Any]] ?? []).map { $0["disposition"] as? [String: Int] ?? [:] }
        try expect(flags.last?["hearing_impaired"] == 1 && flags.filter { $0["comment"] == 1 }.count == 1,
                   "\(expected.rawValue) keeps SDH and commentary flags: \(flags)")
        request = rules.request(for: result, subtitles: [])
    }
    print("✓ Commentary titles, subtitle regions and SDH flags reach the MKV.")
}

/// ffprobe lists TS tracks in program order and MediaInfo by PID. TrueHD also has an AC-3 core with the same PID.
func checkTransportTrackNames(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 60)
    let input = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=24:duration=1", "-f", "lavfi", "-i", "anullsrc=cl=5.1", "-f", "lavfi", "-i", "anullsrc=cl=stereo",
                 "-map", "0", "-map", "1", "-map", "2", "-t", "1", "-c:v", "libx264", "-c:a", "ac3"]
    for (file, options, expected) in [("Order.ts", ["-streamid", "0:256", "-streamid", "1:300", "-streamid", "2:290"], ["AC-3 5.1", "AC-3 2.0"]),
                                      ("TrueHD.m2ts", ["-c:a:0", "truehd", "-strict", "-2", "-mpegts_m2ts_mode", "1"], ["TrueHD 5.1", "AC-3 2.0"])] {
        let source = root.appendingPathComponent(file)
        _ = try runner.run(ToolCommand(tools["ffmpeg"], input + options + [source.path]), job: "fixture", stage: "fixture")
        let titles = try Inspector(tools: tools, temp: root).inspect(source, runner: runner).tracks.filter { $0.kind == .audio }.map(\.title)
        try expect(titles.filter { !$0.isEmpty } == expected, "\(file) names each audio track after its own format: \(titles)")
    }
}
