import Foundation
import DoviRemuxerCore

func checkRemuxSubtitleRules(_ root: URL) throws {
    let checks = try RemuxSubtitleChecks(root), tools = checks.tools, runner = checks.runner
    try checks.checkStyledText()
    for format in [OutputFormat.mkv, .mp4] {
        try checks.checkContainerText(format)
        try checks.checkEncodings(format)
        try checks.checkExternalCopies(format)
        try checks.checkWithoutCopies(format)
        try checks.checkLanguages(format)
    }
    try checks.checkFineClock()
    try checkRemuxSampleSubtitles(root)
    try checkLongRemuxSampleSubtitles(root)
    try checkRemuxInputChanges(root, asset: checks.asset, tools: tools)
    try checkDeletedRemuxOutput(root, asset: checks.asset, tools: tools, runner: runner)
    print("✓ Remux text rules: real mov_text selection, MKV/MP4 validation, UTF-8 content and exact subtitle timestamps.")
}

/// A movie with two timed-text tracks and SRT files in several encodings.
private struct RemuxSubtitleChecks {
    let root: URL, tools: Tools, runner = ToolRunner()
    let source: URL, asset: MediaAsset, config: Configuration
    let subtitles: URL, legacy: URL, wide: URL, swedish: URL
    let legacyBytes: Data, wideBytes: Data, expected: SRTDocument

    init(_ root: URL) throws {
        self.root = root; tools = try Tools(configuration: Configuration())
        subtitles = root.appendingPathComponent("text.pol.srt")
        let other = root.appendingPathComponent("text.swe.ass")
        let content = "1\n00:00:00,250 --> 00:00:00,800\nFirst line\n\n2\n00:00:01,000 --> 00:00:01,800\nZażółć gęślą\n"
        try content.write(to: subtitles, atomically: true, encoding: .utf8)
        try #"""
        [Script Info]
        ScriptType: v4.00+
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Chalkboard,26,&H00FF00FF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,1,8,2,2,2,1
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.10,0:00:00.90,Default,,0,0,0,,TEST {\i1}ITALICS{\i0} {\c&H00FFFF&}Color
        """#.write(to: other, atomically: true, encoding: .utf8)
        legacy = root.appendingPathComponent("legacy.pol.srt")
        legacyBytes = content.data(using: SubtitleEncoding.windows1250.encoding)!
        try legacyBytes.write(to: legacy)
        swedish = root.appendingPathComponent("manual.sv.srt")
        try content.write(to: swedish, atomically: true, encoding: .utf8)
        // Without a BOM, only the application's own encoding detection can read it.
        wide = root.appendingPathComponent("UTF-16 without BOM.pol.srt")
        wideBytes = content.data(using: .utf16LittleEndian)!
        try wideBytes.write(to: wide)
        source = root.appendingPathComponent("Text source.mp4")
        try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x48:rate=24", "-i", subtitles.path,
            "-i", other.path, "-map", "0:v", "-map", "1:s", "-map", "2:s", "-t", "2", "-c:v", "libx264", "-c:s", "mov_text",
            "-metadata:s:s:0", "language=pol", "-metadata:s:s:1", "language=swe", source.path])
        asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
        var config = Configuration(); config.tempDirectory = root.path; config.remux.srtLanguages = ["pol"]
        config.createSubfolder = false
        self.config = config
        expected = try SRTDocument(content)
    }

    func arguments(_ request: RemuxRequest) throws -> [String] {
        let identified = try request.options.format == .mkv ? request.identifyForMKV(tools: tools, runner: runner) : request
        let plan = try identified.plan()
        return try plan.command(to: plan.output, tools: tools, writingApplication: nil).arguments
    }
    func hasLanguage(_ arguments: [String]) -> Bool {
        arguments.contains("--language") || arguments.contains { $0.hasPrefix("language=") }
    }
    func packetHashes(_ file: URL, stream: String) throws -> Data {
        try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", stream, "-show_packets", "-show_data_hash", "sha256", "-show_entries",
                           "packet=pts_time,duration_time,data_hash", "-of", "csv=p=0", file.path])
    }
    func document(_ movie: URL) throws -> SRTDocument {
        let data = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:s:0", "-f", "srt", "-"])
        return try SRTDocument(String(decoding: data, as: UTF8.self))
    }
    func rules(_ format: OutputFormat) -> BatchRules {
        var rules = BatchRules(configuration: config)
        rules.format = format; rules.outputDirectory = root.appendingPathComponent("text-" + format.rawValue)
        return rules
    }

    func checkStyledText() throws {
        var swedishRules = BatchRules(configuration: config)
        swedishRules.srtLanguages = ["sv"]; swedishRules.format = .mp4
        swedishRules.outputDirectory = root.appendingPathComponent("styled")
        let styledRequest = swedishRules.request(for: asset, subtitles: [])
        try expect(styledRequest.chosen.count == 2 && styledRequest.chosen.last?.language == "swe", "A short sv filter selects the Swedish container track")
        let styled = try RemuxJob(tools: tools, runner: runner).run(styledRequest)
        try expect(try packetHashes(styled.output, stream: "s:0") == packetHashes(source, stream: "s:1"),
                   "MP4 copies stylized timed-text packets byte for byte")
    }

    func checkContainerText(_ format: OutputFormat) throws {
        let request = rules(format).request(for: asset, subtitles: [])
        try expect(request.chosen.count == 2 && request.chosen.last?.codec == "mov_text" && request.chosen.last?.language == "pol",
                   "Text rules automatically select only matching MP4 timed text")
        try expect(request.chosen.allSatisfy { $0.languageOverride.isEmpty } && !hasLanguage(try arguments(request)),
                   "Container languages remain detected placeholders and add no language override")
        let plan = try RemuxJob(tools: tools, runner: runner).run(request)
        let result = try Inspector(tools: tools, temp: root).inspect(plan.output, runner: runner)
        try expect(result.tracks.last?.codec == (format == .mkv ? "subrip" : "mov_text") && result.tracks.count == 2,
                   "Remux validates the container's actual text codec and selected track count")
        try expect(result.tracks.last?.language == "pol", "Container subtitle language survives without an override")
        try expect(try document(plan.output) == expected,
                   "Text subtitle content and timestamps survive MP4 input to MKV/MP4 output")
    }

    func checkEncodings(_ format: OutputFormat) throws {
        var rules = rules(format); rules.srtLanguages = []
        var legacyRequest = rules.request(for: asset, subtitles: [Subtitles.track(at: legacy)])
        legacyRequest.options.filename = "Windows-1250"
        let legacyPlan = try RemuxJob(tools: tools, runner: runner).run(legacyRequest)
        try expect(try document(legacyPlan.output) == expected
                   && Data(contentsOf: legacyPlan.subtitles[0].destination) == legacyBytes,
                   "\(format.rawValue) preserves Windows-1250 subtitle text and copies the original SRT unchanged")
        if format == .mkv {
            var wideRequest = rules.request(for: asset, subtitles: [Subtitles.track(at: wide)])
            wideRequest.options.filename = "UTF-16"
            let widePlan = try RemuxJob(tools: tools, runner: runner).run(wideRequest)
            try expect(try document(widePlan.output) == expected
                       && Data(contentsOf: widePlan.subtitles[0].destination) == wideBytes,
                       "UTF-16 text is embedded while its full-film sidecar keeps the original bytes")
        }
    }

    func checkExternalCopies(_ format: OutputFormat) throws {
        var rules = rules(format); rules.srtLanguages = []
        let external = [Subtitles.track(at: subtitles)]
        let copying = rules.request(for: asset, subtitles: external)
        try expect(try copying.plan().subtitles.count == 1, "External SRT is copied beside output by default")
        var shifted = copying
        shifted.options.filename = "Shifted external"
        shifted.options.sourceOffsets[subtitles.resolvingSymlinksInPath().path] = 0.25
        let shiftedPlan = try shifted.plan(), sidecar = shiftedPlan.subtitles[0].destination
        try FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: subtitles).write(to: sidecar)
        do {
            _ = try RemuxJob(tools: tools, runner: runner).run(shifted)
            throw NSError(domain: "Unshifted sidecar accepted for shifted output", code: 1)
        } catch is RemuxConflict {}
        try expect(!FileManager.default.fileExists(atPath: shiftedPlan.output.path),
                   "A shifted sidecar conflict fails before publishing the movie")
        try shiftedPlan.subtitles[0].data().write(to: sidecar)
        let sidecarStamp = try FileStamp(sidecar)
        _ = try RemuxJob(tools: tools, runner: runner).run(shifted)
        try expect(try FileStamp(sidecar) == sidecarStamp && SRTDocument(String(decoding: Data(contentsOf: sidecar), as: UTF8.self)).cues[0].start == 500,
                   "An existing shifted sidecar is reused without rewriting its correct timestamps")
        let selfSource = root.appendingPathComponent("text.pl.srt")
        try Data(contentsOf: subtitles).write(to: selfSource)
        var selfCopy = rules.request(for: asset, subtitles: [Subtitles.track(at: selfSource)])
        selfCopy.options.outputDirectory = subtitles.deletingLastPathComponent()
        selfCopy.options.filename = "text"
        selfCopy.options.sourceOffsets[selfSource.resolvingSymlinksInPath().path] = 0.25
        try expect(try selfCopy.plan().subtitles[0].destination == selfSource, "The conflict fixture targets its source SRT")
        do {
            try selfCopy.plan().checkExistingOutput()
            throw NSError(domain: "Source SRT accepted as a shifted destination", code: 1)
        } catch is RemuxConflict {}
        try expect(try arguments(copying).contains(format == .mkv ? "0:pol" : "language=pol"),
                   "An empty external language field uses its detected language in the mux command")
    }

    private func requestWithoutCopies(_ format: OutputFormat) -> RemuxRequest {
        var rules = rules(format); rules.srtLanguages = []; rules.copyExternalSRT = false
        return rules.request(for: asset, subtitles: [Subtitles.track(at: subtitles)])
    }

    func checkWithoutCopies(_ format: OutputFormat) throws {
        var noCopy = requestWithoutCopies(format)
        noCopy.options.title = ""; noCopy.options.filename = "External no copy"; noCopy.options.createSubfolder = true
        let externalPlan = try RemuxJob(tools: tools, runner: runner).run(noCopy)
        try expect(try Inspector(tools: tools, temp: root).inspect(externalPlan.output, runner: runner).tracks.last?.language == "pol",
                   "A detected external subtitle language reaches the output")
        try expect(externalPlan.subtitles.isEmpty && noCopy.hasTitleWarning
                   && externalPlan.output.deletingLastPathComponent().lastPathComponent == MediaName(source).title,
                   "An empty title warns and keeps a valid source-derived output folder; disabled copying creates no sidecar")
        try expect(try document(externalPlan.output) == expected
                   && !FileManager.default.contentsOfDirectory(at: externalPlan.output.deletingLastPathComponent(), includingPropertiesForKeys: nil).contains { $0.pathExtension == "srt" },
                   "Disabling external copies preserves muxed subtitle content and timestamps in MKV/MP4")
    }

    func checkLanguages(_ format: OutputFormat) throws {
        var override = rules(format).request(for: asset, subtitles: [])
        override.options.filename = "Language override"
        override.tracks.append(Subtitles.track(at: swedish))
        override.tracks[override.tracks.count - 1].title = "Swedish commentary"
        let index = override.tracks.firstIndex { $0.selected && $0.kind == .subtitles }!
        override.tracks[index].languageOverride = " en "
        let overridden = try RemuxJob(tools: tools, runner: runner).run(override)
        let overriddenTracks = try Inspector(tools: tools, temp: root).inspect(overridden.output, runner: runner).tracks.suffix(2)
        try expect(overriddenTracks.last?.title == "Swedish commentary" && overriddenTracks.last?.language == "swe",
                   "\(format.rawValue) preserves custom track names and converts short Swedish language codes")
        try expect(overriddenTracks.first?.language == "eng"
                   && override.tracks[index].language == "pol",
                   "A manual language override changes the output without replacing the detected language")
        try expect(try JSONDecoder().decode([Track].self, from: JSONEncoder().encode(override.tracks))[index].languageOverride == " en ",
                   "Queued settings retain an explicit language override")
        try expect(TrackSelection.apply(to: override.tracks, audioLanguages: [], srtLanguages: ["pol"])[index].selected,
                   "Output language edits do not change source-language filtering")
        override.tracks.removeLast()
        override.tracks[index].languageOverride = "und"
        try expect(try arguments(override).contains(format == .mkv ? "1:und" : "language=und"), "An explicit und overrides a known container language")
        override.tracks[index].languageOverride = "  "
        try expect(!hasLanguage(try arguments(override)), "Clearing an override restores unchanged container metadata")
        var unknown = requestWithoutCopies(format)
        unknown.options.filename = "Unknown external language"
        unknown.tracks[unknown.tracks.count - 1].language = "und"
        try expect(!hasLanguage(try arguments(unknown)), "An unknown external language adds no mux override")
        unknown.tracks[unknown.tracks.count - 1].languageOverride = "en"
        try expect(try arguments(unknown).contains(format == .mkv ? "0:eng" : "language=eng"), "An unknown external language accepts a manual override")
    }

    func checkFineClock() throws {
        let fineMKV = root.appendingPathComponent("Fine clock.mkv")
        try runner.media(tools["mkvmerge"], ["-o", fineMKV.path, "--timestamp-scale", "1500", "--no-subtitles", source.path])
        let fineAsset = try Inspector(tools: tools, temp: root).inspect(fineMKV, runner: runner)
        var fineRules = BatchRules(configuration: config)
        fineRules.format = .mkv
        fineRules.outputDirectory = root.appendingPathComponent("fine-clock")
        func videoTimes(_ file: URL) throws -> Data {
            try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts:stream=time_base", "-of", "compact", file.path])
        }
        let sourceTimes = String(decoding: try videoTimes(fineMKV), as: UTF8.self).split(separator: "\n")
        for (start, end, offset, sample, preservesVideo, duration) in [
            ("300", "600", 0.0, nil as Double?, true, "0.300000"), ("300", "601", 0.0, nil, false, "0.301000"),
            ("299", "599", 0.001, nil, true, "0.300000"), ("300", "602", 0.0, 0.54, true, "0.240000"),
            ("300", "603", 0.0, 0.541, false, "0.241000")
        ] {
            let srt = root.appendingPathComponent("Fine clock \(end).pl.srt")
            try "1\n00:00:00,\(start) --> 00:00:00,\(end)\nTekst\n".write(to: srt, atomically: true, encoding: .utf8)
            var request = fineRules.request(for: fineAsset, subtitles: [Subtitles.track(at: srt)])
            request.options.filename = "Fine clock \(end)"
            request.options.sourceOffsets[srt.resolvingSymlinksInPath().path] = offset
            request.options.sampleSeconds = sample
            let plan = try request.identifyForMKV(tools: tools, runner: runner).plan()
            let task = JobTask(input: fineMKV, plan: .success(plan), tools: tools, temp: root)
            try expect(task.error == nil && task.commands.isEmpty == (sample != nil),
                       "Queue previews whole-file commands and leaves clipped-sample commands to the job log")
            let output = try task.run(runner, { _ in })[0]
            let outputTimes = String(decoding: try videoTimes(output), as: UTF8.self).split(separator: "\n")
            let sameTimeline = outputTimes.count > 1 && outputTimes.last == sourceTimes.last
                && outputTimes.dropLast().elementsEqual(sourceTimes.dropLast().prefix(outputTimes.count - 1))
                && (sample != nil || outputTimes.count == sourceTimes.count)
            try expect(sameTimeline == preservesVideo,
                       "A 1500 ns MKV keeps exact PTS when both SRT boundaries align and uses rounded PTS otherwise")
            let subtitleTimes = try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", "s:0", "-show_entries", "packet=pts_time,duration_time",
                                               "-of", "csv=p=0", output.path])
            try expect(String(decoding: subtitleTimes, as: UTF8.self) == "0.300000,\(duration)\n",
                       "Both compatible and incompatible SRT timings survive muxing")
        }
    }
}

private func checkRemuxSampleSubtitles(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    let untagged = root.appendingPathComponent("Sample subtitles untagged.mkv")
    let source = root.appendingPathComponent("Subtitle's sample.2024.mkv")
    let crossing = root.appendingPathComponent("Subtitle's sample.2024.pol.srt"), late = root.appendingPathComponent("Subtitle's sample.2024.eng.srt")
    try Data("1\n00:00:00,700 --> 00:00:04,700\nOverlapping cue\n\n2\n00:00:05,000 --> 00:00:06,000\nLate cue\n".utf8).write(to: crossing)
    try Data("1\n00:00:05,000 --> 00:00:06,000\nLate internal cue\n".utf8).write(to: late)
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x48:rate=24:duration=6",
        "-i", crossing.path, "-i", late.path, "-map", "0:v", "-map", "1:s", "-map", "2:s", "-c:v", "libx264",
        "-g", "12", "-sc_threshold", "0", "-c:s", "copy", "-disposition:s:0", "+original+comment", untagged.path])
    try runner.media(tools["mkvmerge"], ["-o", source.path, "--language", "1:pt-BR", untagged.path])
    let inspector = Inspector(tools: tools, temp: root)
    let asset = try inspector.inspect(source, runner: runner)
    let job = RemuxJob(tools: tools, runner: runner)
    var config = Configuration(); config.tempDirectory = root.path
    let expected = try SRTDocument("1\n00:00:00,700 --> 00:00:01,000\nOverlapping cue\n")
    for format in [OutputFormat.mkv, .mp4] {
        var rules = BatchRules(configuration: config)
        rules.format = format
        rules.outputDirectory = root.appendingPathComponent("sample-text-" + format.rawValue)
        rules.sampleSeconds = 1
        rules.srtAllLanguages = true
        rules.skipCommentary.subtitles = false
        let request = rules.request(for: asset, subtitles: [Subtitles.track(at: crossing)])
        let result = try job.run(request)
        let tracks = try inspector.inspect(result.output, runner: runner)
        let subtitleCount = tracks.tracks.filter { $0.kind == .subtitles }.count
        try expect(subtitleCount == (format == .mkv ? 2 : 3) && (tracks.duration ?? 10) < 1.2,
                   "\(format.rawValue) keeps the sample short even if subtitles cross or start after the cut")
        if format == .mkv {
            let data = try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", "s", "-show_entries", "stream_disposition=original,comment",
                                           "-of", "json", result.output.path])
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let streams = json?["streams"] as? [[String: Any]]
            let flags = streams?.compactMap { $0["disposition"] as? [String: Int] }
            try expect(flags == [["original": 1, "comment": 1], ["original": 0, "comment": 0]],
                       "Sample MKV preserves the internal subtitle's Original and Commentary flags")
            let identified = try runner.media(tools["mkvmerge"], ["-J", result.output.path])
            let tracks = (try JSONSerialization.jsonObject(with: identified) as? [String: Any])?["tracks"] as? [[String: Any]]
            let text = tracks?.filter { $0["type"] as? String == "subtitles" }
            let tags = text?.compactMap { ($0["properties"] as? [String: Any])?["language_ietf"] as? String }
            try expect(tags == ["pt-BR", "pl"], "Sample MKV preserves the internal language variant and detected external language")
        }
        for index in [0, subtitleCount - 1] {
            let data = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", result.output.path, "-map", "0:s:\(index)", "-f", "srt", "-"])
            try expect(try SRTDocument(String(decoding: data, as: UTF8.self)) == expected,
                       "\(format.rawValue) clips both internal and external subtitles")
        }
        try expect(try SRTDocument(String(contentsOf: result.subtitles[0].destination, encoding: .utf8)) == expected,
                   "\(format.rawValue) uses the same sample cutoff for the SRT beside the output")
        let saved = try FileStamp(result.output)
        _ = try job.run(request)
        try expect(try FileStamp(result.output) == saved, "A completed sample can be resumed without rerunning the mux")
    }

    var rules = BatchRules(configuration: config)
    rules.format = .mkv; rules.outputDirectory = root; rules.createSubfolder = false
    rules.sampleSeconds = 1; rules.srtAllLanguages = true
    let nearby = try Subtitles.discover(beside: source)
    try expect(Set(nearby.map(\.source)) == [crossing, late], "The original nearby SRTs are eligible for remux")
    let request = rules.request(for: asset, subtitles: nearby)
    let plan = try request.plan()
    try expect(plan.subtitles.map(\.source) == [crossing], "The sample leaves empty SRT copies out of its planned outputs")
    let sample = try job.run(request)
    let emptyCopy = root.appendingPathComponent("Subtitle's sample.sample.en.srt")
    try expect(!FileManager.default.fileExists(atPath: emptyCopy.path), "The sample writes no SRT for a track without cues in its time range")
    let sampleCopy = sample.subtitles[0].destination
    try expect(try Subtitles.discover(beside: sample.output).map(\.source) == [sampleCopy],
               "The copy remains discoverable beside its own sample")
    try FileManager.default.removeItem(at: sample.output)
    try expect(try Subtitles.discover(beside: source).map(\.source) == nearby.map(\.source),
               "An existing sample subtitle copy stays out of the original's Nearby SRT after deleting the sample video")
    rules.sampleSeconds = nil
    let full = try job.run(rules.request(for: asset, subtitles: nearby))
    try expect(try Subtitles.discover(beside: source).map(\.source) == nearby.map(\.source),
               "The original's Nearby SRT also ignores verified full-remux copies")
    let edited = full.subtitles[0].destination
    try Data("1\n00:00:00,000 --> 00:00:01,000\nEdited copy\n".utf8).write(to: edited, options: .atomic)
    try expect(try Subtitles.discover(beside: source).contains { $0.source == edited },
               "An edited output SRT is eligible again as a nearby subtitle")
}

private func checkLongRemuxSampleSubtitles(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    let source = root.appendingPathComponent("Long sample with TrueHD.mp4")
    let subtitles = root.appendingPathComponent("Long sample fixture.srt")
    let early = "1\n00:00:00,500 --> 00:00:02,000\nEarly\n"
    try (early + "\n2\n00:02:25,000 --> 00:02:26,000\nLate\n").write(to: subtitles, atomically: true, encoding: .utf8)
    func ffmpeg(_ args: [String], capture: Bool = false) throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error"] + args), job: "Long sample subtitle check", stage: "Fixture", capture: capture)
    }
    // At 125 seconds, a TrueHD track's packet records exceed the JSON capture limit.
    _ = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=s=64x48:r=12:d=150", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=150",
                    "-i", subtitles.path, "-map", "0:v:0", "-map", "1:a:0", "-map", "2:s:0",
                    "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "truehd", "-c:s", "mov_text", "-strict", "-2", source.path])
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var rules = BatchRules(configuration: configuration)
    rules.format = .mkv; rules.outputDirectory = root.appendingPathComponent("Long remux sample")
    rules.sampleSeconds = 125; rules.srtAllLanguages = true
    var request = rules.request(for: asset, subtitles: [])
    for i in request.tracks.indices where request.tracks[i].kind == .audio { request.tracks[i].selected = false }
    let result = try RemuxJob(tools: tools, runner: runner).run(request)
    let data = try ffmpeg(["-i", result.output.path, "-map", "0:s:0", "-f", "srt", "pipe:1"], capture: true)
    try expect(try SRTDocument(String(decoding: data, as: UTF8.self)) == SRTDocument(early),
               "A long MKV sample keeps only in-range subtitle cues even with a high-packet-count input audio track")
}
