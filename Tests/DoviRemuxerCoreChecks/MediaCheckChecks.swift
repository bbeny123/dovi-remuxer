import Foundation
import DoviRemuxerCore
import Synchronization

func checkMediaRules() throws {
    try checkL6Summaries()
    let source = URL(fileURLWithPath: "/Troy.mkv")
    var facts = CheckFacts(), options = CheckOptions()
    options.subtitleLanguages = ["pl", "eng"]
    facts.summary = try RPUSummary(text: "Frames: 100\nProfile: 7 (FEL)\nDM version: 2 (CM v4.0)")
    facts.cuts = try SceneCuts([0, 1, 25, 50, 98, 99])
    facts.l5 = L5Configuration(area: ActiveArea())
    facts.l6 = try RPUL6(values: [L6Metadata(minimum: 1, maximum: 1000, cll: 1000, fall: 400), L6Metadata(minimum: 1, maximum: 1000, cll: 0, fall: 400)])
    var thd = Track(source: source, index: 1, kind: .audio, codec: "truehd")
    thd.language = "eng"; thd.title = "TrueHD Atmos 7.1"; thd.automaticTitle = thd.title; thd.sourceTitle = "Old name"
    var beforeDiagnostics = thd; beforeDiagnostics.automaticTitle = nil; beforeDiagnostics.sourceTitle = nil
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    try expect(try encoder.encode(beforeDiagnostics) == encoder.encode(thd), "Diagnostic track names preserve existing media checkpoint settings")
    var ac3 = Track(source: source, index: 2, kind: .audio, codec: "ac3"); ac3.language = "pol"
    var sub = Track(source: source, index: 3, kind: .subtitles, codec: "mov_text"); sub.language = "pol"
    facts.asset = MediaAsset(url: source, tracks: [thd, ac3, sub], title: "Troy")
    let file = URL(fileURLWithPath: "/Troy.pl.srt")
    let plain = "1\n00:00:00,000 --> 00:00:01,000\nŻółć\n"
    facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: file), data: Data(plain.utf8))]
    func finding(_ rule: CheckRule, _ path: URL = source) -> CheckFinding {
        facts.evaluate(source: path, options: options).first { $0.rule == rule }!
    }
    try expect(finding(.lastCut).status == .warning, "A last-frame scene cut is reported independently")
    try expect(finding(.firstCut).status == .ok && finding(.startCuts).status == .error && finding(.endCuts).status == .error,
               "Even two consecutive edge cuts fail, while frame zero passes")
    try expect(finding(.firstCut).detail == "Yes", "A scene cut on the first frame needs no redundant frame number")
    try expect(facts.evaluate(source: source, options: options).allSatisfy { !$0.detail.hasSuffix(".") }, "Check values omit terminal sentence periods")
    facts.cuts = try SceneCuts([0, 40, 41, 42])
    try expect(finding(.firstCut).status == .ok && finding(.endCuts).status == .ok,
               "Adjacent cuts within the video do not count as consecutive final frames")
    facts.cuts = try SceneCuts([2, 3, 80, 81])
    try expect(finding(.firstCut).status == .error && finding(.startCuts).status == .ok && finding(.endCuts).status == .ok,
               "Neither end of the cut list is a video boundary when the first and last frames have no cuts")
    facts.cuts = try SceneCuts([2, 20, 50])
    try expect(finding(.firstCut).status == .error && finding(.startCuts).status == .ok && finding(.endCuts).status == .ok,
               "Missing first cut fails independently of consecutive cuts")
    try expect(finding(.firstCut).detail == "No · first scene cut: frame 2", "A missing first-frame cut identifies the actual first scene cut")
    facts.cuts = try SceneCuts([])
    try expect(finding(.firstCut).status == .error && finding(.firstCut).detail == "No · no scene cuts", "Empty cuts report no scene cuts instead of inventing a frame number")
    try expect(finding(.l5).status == .warning, "All-zero L5 warns")
    facts.l5 = nil
    try expect(finding(.l5).status == .error, "Missing L5 is an error")
    facts.l5 = L5Configuration(area: ActiveArea(top: 10, bottom: 10))
    try expect(finding(.l5).status == .ok && finding(.l6).status == .warning && finding(.variableL6).status == .warning,
               "Nonzero L5 passes; zero L6 in only one frame and variable L6 warn")
    facts.l6 = nil
    try expect(finding(.l6).status == .warning, "Absent L6 warns")
    try expect(finding(.cm).status == .ok && facts.summary?.profileName == "DV 7 FEL", "CM 4.0 passes and FEL is displayed")
    facts.summary = try RPUSummary(text: "Frames: 100\nProfile: 8\nDM version: 1 + 2 (CM 2.9 and 4.0)")
    try expect(finding(.cm).status == .warning && facts.cm.contains("Mixed CM"), "Mixed CM warns")
    facts.summary = try RPUSummary(text: "Frames: 100\nProfile: 8\nDM version: 1 (CM v2.9)")
    try expect(finding(.cm).status == .warning, "CM 2.9 warns")
    try expect(finding(.compatibility).status == .error, "Different-language AC-3 does not satisfy TrueHD compatibility")
    ac3.language = "en"; facts.asset?.tracks = [thd, ac3, sub]
    try expect(finding(.compatibility).status == .ok, "Canonicalized same-language AC-3 satisfies compatibility")
    facts.asset?.tracks = [ac3, thd, sub]
    try expect(finding(.audioOrder).status == .warning && finding(.trackNames).status == .warning, "Lossy-first audio and original managed-name mismatches warn")
    try expect(finding(.internalSubtitles).status == .warning && finding(.internalSubtitles).detail == "Missing: eng", "mov_text satisfies Polish; missing English is listed")
    try expect(finding(.externalSubtitles).detail == "Missing: eng", "External subtitle language requirements canonicalize pl/pol")
    for partial in ["Troy.en.forced.srt", "Troy.en.commentary.srt"] {
        facts.subtitles.append(CheckedSubtitle(track: Subtitles.track(at: URL(fileURLWithPath: "/" + partial)), data: Data(plain.utf8)))
        try expect(finding(.externalSubtitles).detail == "Missing: eng", "\(partial) does not provide full English subtitles")
        facts.subtitles.removeLast()
    }
    sub.forced = true; facts.asset?.tracks = [ac3, thd, sub]
    try expect(finding(.internalSubtitles).detail == "Missing: eng, pol", "Forced container subtitles do not provide a full language")
    sub.forced = false; facts.asset?.tracks = [ac3, thd, sub]
    try expect(finding(.italics).status == .review && finding(.topAlignment).status == .review, "Absent styling needs manual review")
    facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: file), data: Data(("\u{FEFF}" + plain.replacingOccurrences(of: "Żółć", with: "<i>{\\an8}Żółć</i>")).utf8))]
    try expect(finding(.subtitleEncoding).status == .ok && finding(.subtitleSyntax).status == .ok && finding(.italics).status == .ok && finding(.topAlignment).status == .ok,
               "UTF-8 BOM, italic and top-position tags pass")
    facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: file), data: Data([0xff, 0xfe, 0x31, 0]))]
    try expect(finding(.subtitleEncoding).status == .error && finding(.subtitleSyntax).status == .skipped, "UTF-16 fails encoding without inventing syntax failures")
    facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: file), data: plain.data(using: .utf16LittleEndian)!)]
    try expect(finding(.subtitleEncoding).status == .error, "BOM-less UTF-16 containing NUL is not accepted as UTF-8 SRT")
    facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: URL(fileURLWithPath: "/Troy.srt")), data: Data(plain.utf8))]
    try expect(finding(.languages).status == .warning && finding(.languages).detail.contains("Troy.srt"), "Undefined language in external subtitles is reported with the filename")
    try expect(CheckFacts.srtIssue(plain + " \n\n" + plain.replacingOccurrences(of: "1\n", with: "2\n")) == nil, "Whitespace-only separators and extra blank lines are valid")
    for invalid in ["", "not an SRT", "1\n00:00:02,000 --> 00:00:01,000\nText", "1\n00:62:00,000 --> 00:63:00,000\nText", "1\n00:00:00,000 --> 00:00:01,000\n"] {
        try expect(CheckFacts.srtIssue(invalid) != nil, "Empty/malformed SRT and invalid timing fail")
    }
    facts.asset?.title = nil
    try expect(finding(.containerTitle).status == .error, "Missing required title fails")
    facts.asset?.title = " Troy "
    try expect(finding(.containerTitle).status == .warning, "Whitespace in original container title is not silently normalized before checking")
    for (title, suggested) in [("Dune (2021)", "Dune"), ("Dune.2021.2160p.WEB", "Dune"), ("Dune 2021", nil), ("Blade Runner 2049", nil),
                               ("Face/Off", nil), ("Mr. Nobody", nil)] as [(String, String?)] {
        facts.asset?.title = title
        let result = finding(.containerTitle)
        try expect(suggested.map { result.status == .warning && result.detail.contains($0) && !result.detail.hasSuffix(title) } ?? (result.status == .ok),
                   "Container title \(title): \(result.status) \(result.detail)")
    }
    facts.asset?.title = nil
    options.requireEpisodeTitle = false
    try expect(finding(.containerTitle, URL(fileURLWithPath: "/Show.S01E01.mkv")).status == .skipped && finding(.containerTitle).status == .error,
               "Title requirements are independent for episodes and movies")
    try expect(finding(.filename, URL(fileURLWithPath: "/Troy.2004.mkv")).status == .warning
               && CheckFacts.cleanStem(URL(fileURLWithPath: "/Troy.Original.bin")) == "Troy.Original", "Naming uses exporter cleanup and preserves artifact suffixes")
    facts.subtitles = []; options.keepYear = true
    try expect(finding(.filename, URL(fileURLWithPath: "/Troy.2004.mkv")).detail.hasSuffix("→ Troy (2004).mkv")
               && ["Troy.mkv", "Troy (2004).mkv"].allSatisfy { finding(.filename, URL(fileURLWithPath: "/" + $0)).status == .ok },
               "A kept year is suggested, and both clean forms pass")
    options.keepYear = false
    for (name, suggested) in [("Troy.pt-BR.srt", nil), ("Troy.zh-Hant.sdh.srt", nil), ("Troy.pl.srt", nil), ("Troy.pl-PL.srt", "Troy.pl.srt")] as [(String, String?)] {
        facts.subtitles = [CheckedSubtitle(track: Subtitles.track(at: URL(fileURLWithPath: "/" + name)), data: Data(plain.utf8))]
        let result = finding(.filename, URL(fileURLWithPath: "/Troy.mkv"))
        try expect(suggested.map { result.detail.hasSuffix("→ " + $0) } ?? (result.status == .ok), "Subtitle name \(name): \(result.detail)")
    }
    facts.asset?.tracks = [ac3]
    try expect(finding(.lossless).status == .info, "Absence of lossless is informational")
    let raw = URL(fileURLWithPath: "/Movie.bin")
    try expect(finding(.lossless, raw).status == .skipped && finding(.internalSubtitles, raw).status == .skipped, "RPU skips audio and container subtitle checks")
    options.setEnabled(.firstCut, false)
    try expect(finding(.firstCut).status == .skipped, "Disabled checks do not contribute failures")
    var unread = CheckFacts(), video = Track(source: URL(fileURLWithPath: "/Troy.mkv"), index: 0, kind: .video, codec: "hevc")
    video.dvProfile = 7; video.enhancementLayer = "FEL"
    unread.asset = MediaAsset(url: video.source, tracks: [video], duration: nil)
    try expect(unread.evaluate(source: video.source, options: CheckOptions()).first { $0.rule == .dv }?.detail == "DV 7 FEL", "FEL is shown before the RPU is read")
    print("✓ Check rules: exact severities, cuts, L5/L6/CM, audio, original titles, languages, UTF-8/BOM, SRT and applicability.")
}

func checkMediaRead(_ root: URL) throws {
    try checkPrimaryVideo(root)
    let folder = root.appendingPathComponent("media-check")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let mixed = folder.appendingPathComponent("Mixed, director's cut.bin")
    try (Data(contentsOf: RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")) + Data(contentsOf: RPUFixtures.file("cmv40_full_rpu.bin"))).write(to: mixed)
    let service = RPUService(tools: tools, temp: root), inspector = Inspector(tools: tools, temp: root)
    let commands = Mutex<[String]>([])
    let findingsLog = Mutex<[LogEvent]>([])
    let capture: LogSink = { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
        if event.stage == "Check" { findingsLog.withLock { $0.append(event) } }
    }
    let inherited = try CheckReport.read(mixed, inspector: inspector, service: service, options: CheckOptions(), cachedRPUOnly: true, runner: runner, log: capture)
    try expect(inherited.rpuUnchecked && !inherited.noRPU && commands.withLock { $0.isEmpty },
               "An unanalysed existing RPU is pending on navigation; it never starts dovi_tool")
    _ = try service.summary(mixed, runner: runner)
    var l6Only = CheckOptions()
    l6Only.disabled = CheckRule.allCases.filter { ![.l6, .variableL6].contains($0) }
    let summaryOnly = try CheckReport.read(mixed, inspector: inspector, service: RPUService(tools: tools, temp: root),
        options: l6Only, cachedRPUOnly: true, runner: runner, log: capture)
    try expect(!summaryOnly.rpuUnchecked && service.cachedExportFiles(mixed).isEmpty && commands.withLock { $0.isEmpty }
               && summaryOnly.findings.filter { [.l6, .variableL6].contains($0.rule) }.allSatisfy { [.ok, .warning].contains($0.status) },
               "L6 checks reuse a persisted summary across services without any per-frame exports or tool calls")
    let report = try CheckReport.read(mixed, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    try expect(report.cm.contains("Mixed CM") && report.findings.contains { $0.rule == .cm && $0.status == .warning }, "Real dovi_tool summary detects mixed CM without full JSON export")
    try expect(report.duration == nil, "Standalone RPU does not invent a video duration")
    let exports = commands.withLock { $0.filter { $0.contains(" export ") } }
    try expect(exports.count == 1 && exports[0].contains("scenes=") && exports[0].contains("level5="),
               "Check exports Cuts and L5 together even when the source name contains a comma; L6 comes from the summary")
    try expect(findingsLog.withLock { $0.isEmpty }, "Check warnings remain in findings without duplicate result or tally logs; tool commands are retained")
    commands.withLock { $0.removeAll() }
    let cached = try CheckReport.read(mixed, inspector: inspector, service: RPUService(tools: tools, temp: root), options: CheckOptions(), cachedRPUOnly: true, runner: runner, log: capture)
    try expect(!cached.rpuUnchecked && cached.findings.map(\.detail) == report.findings.map(\.detail) && commands.withLock { $0.isEmpty },
               "Cache-only navigation reuses persisted summary and all RPU exports without tools")
    let summaryless = folder.appendingPathComponent("Cuts without summary.bin")
    try FileManager.default.copyItem(at: mixed, to: summaryless)
    _ = try service.exportMetadata(summaryless, types: [.cuts], runner: runner)
    commands.withLock { $0.removeAll() }
    let partialCache = try CheckReport.read(summaryless, inspector: inspector, service: service, options: CheckOptions(), cachedRPUOnly: true, runner: runner, log: capture)
    try expect(partialCache.rpuUnchecked && partialCache.findings.contains { $0.rule == .firstCut && $0.status != .skipped }
               && partialCache.findings.contains { $0.rule == .lastCut && $0.status == .skipped }
               && commands.withLock { $0.isEmpty }, "Partial cache evaluates available cuts while leaving summary-dependent checks pending")
    var noRPUChecks = CheckOptions()
    for rule in CheckRule.allCases where rule.group == .rpu { noRPUChecks.setEnabled(rule, false) }
    let disabled = try CheckReport.read(summaryless, inspector: inspector, service: service, options: noRPUChecks, cachedRPUOnly: true, runner: runner, log: capture)
    try expect(!disabled.rpuUnchecked, "Disabled RPU checks never leave an unchecked indicator")
    let partial = folder.appendingPathComponent("Partial.bin")
    try FileManager.default.copyItem(at: mixed, to: partial)
    var cutsOnly = CheckOptions(); cutsOnly.disabled = [.l5, .l6, .variableL6]
    commands.withLock { $0.removeAll() }
    _ = try CheckReport.read(partial, inspector: inspector, service: service, options: cutsOnly, runner: runner, log: capture)
    let cutExport = commands.withLock { $0.filter { $0.contains(" export ") } }
    try expect(cutExport.count == 1 && cutExport[0].contains("scenes=") && !cutExport[0].contains("level5="), "Disabled L5/L6 checks do not export unused levels")
    let cachedCuts = try service.exportMetadata(partial, types: [.cuts], runner: runner)[.cuts]!
    let originalCuts = try FileStamp(cachedCuts)
    commands.withLock { $0.removeAll() }
    _ = try CheckReport.read(partial, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    let missing = commands.withLock { $0.filter { $0.contains(" export ") } }
    try expect(missing.count == 1 && !missing[0].contains("scenes=") && missing[0].contains("level5=") && (try FileStamp(cachedCuts)) == originalCuts, "Only missing levels are exported together, preserving cached Cuts")
    let baseline = folder.appendingPathComponent("baseline"); try FileManager.default.createDirectory(at: baseline, withIntermediateDirectories: true)
    for (type, flag, key, name) in [(RPUExport.cuts, "-d", "scenes", "cuts.txt"), (.l5, "-d", "level5", "L5.json")] {
        let output = baseline.appendingPathComponent(name)
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["export", "-i", mixed.path, flag, key + "=" + output.path]), job: "baseline", stage: "fixture")
        let combined = try service.exportMetadata(mixed, types: [type], runner: runner)[type]!
        if type == .l5 {
            let first = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as! NSDictionary
            let second = try JSONSerialization.jsonObject(with: Data(contentsOf: combined)) as! NSDictionary
            try expect(first == second, "Combined L5 has the same presets/edits as the standalone export, regardless of JSON key order")
        } else {
            try expect(try Data(contentsOf: output) == Data(contentsOf: combined), "Combined \(type) matches the standalone dovi_tool export exactly")
        }
    }
    let damagedL5 = try service.exportMetadata(mixed, types: [.l5], runner: runner)[.l5]!
    try Data("damaged".utf8).write(to: damagedL5)
    let damaged = try CheckReport.read(mixed, inspector: inspector, service: service, options: CheckOptions(), runner: runner)
    try expect(damaged.findings.contains { $0.rule == .l5 && $0.status == .error }
               && damaged.findings.contains { $0.rule == .firstCut && $0.status == .ok }
               && !damaged.findings.contains { $0.rule == .l6 && $0.status == .error }, "A damaged L5 cache does not hide readable Cuts and L6 after the shared export fails")
    let empty = try CheckReport.read(RPUFixtures.file("empty_dmv1_blocks.bin"), inspector: inspector, service: service, options: CheckOptions(), runner: runner)
    try expect(empty.findings.contains { $0.rule == .l5 && $0.status == .error } && empty.findings.contains { $0.rule == .l6 && $0.status == .warning }, "Real RPU without L5/L6 gets Error/Warning respectively")
    let movie = folder.appendingPathComponent("Troy.mkv"), srt = folder.appendingPathComponent("Troy.pl.srt")
    try "1\n00:00:00,000 --> 00:00:00,300\n<i>{\\an8}Tekst</i>\n".write(to: srt, atomically: true, encoding: .utf8)
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-i", srt.path,
        "-t", "0.4", "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-c:a", "ac3", "-c:a:1", "aac", "-c:s", "srt", "-metadata", "title=Troy", "-metadata:s:a:0", "title=Wrong", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=pol", "-disposition:a:0", "0", "-disposition:a:1", "default", "-metadata:s:s:0", "language=pol", movie.path]), job: "Check fixture", stage: "fixture")
    var polish = CheckOptions(); polish.subtitleLanguages = ["pl"]
    let media = try CheckReport.read(movie, inspector: inspector, service: service, options: polish, runner: runner)
    try expect(media.video == "SDR" && media.audio == "AC-3 2.0", "Cards show SDR and the first audio format without language, regardless of default flag or original track title")
    try expect(media.duration.map { $0 > 0 && $0 < 1 } == true, "Cards retain duration from inspected container metadata")
    try expect(media.findings.filter { $0.rule.group == .rpu }.allSatisfy { $0.status == .skipped }, "Non-DV video skips all RPU rules")
    try expect(media.findings.contains { $0.rule == .trackNames && $0.status == .warning && $0.detail.contains("Wrong") && $0.detail.contains("AC-3 2.0") }
               && media.findings.contains { $0.rule == .containerTitle && $0.status == .ok }, "Real container checks preserved original audio titles and container title")
    let stream = folder.appendingPathComponent("Troy.ts")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:v", "-map", "0:a:0", "-c", "copy", stream.path]), job: "Check fixture", stage: "fixture")
    let transport = try CheckReport.read(stream, inspector: inspector, service: service, options: polish, runner: runner)
    try expect(transport.findings.contains { $0.rule == .trackNames && $0.status == .skipped }, "TS cannot store track names, so Check does not ask for them")
    try expect(media.findings.contains { $0.rule == .internalSubtitles && $0.status == .ok }
               && media.findings.contains { $0.rule == .externalSubtitles && $0.status == .ok }
               && media.findings.contains { $0.rule == .topAlignment && $0.status == .ok }, "Real internal/external SRT discovery and content checks")
    for (name, transfer, expected) in [("PQ", "smpte2084", "HDR"), ("HLG", "arib-std-b67", "HDR"), ("Wide SDR", "bt709", "SDR")] {
        let output = folder.appendingPathComponent(name + ".mkv")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:v",
            "-vf", "setparams=color_primaries=bt2020:color_trc=\(transfer):colorspace=bt2020nc", "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
            "-x265-params", "pools=1:frame-threads=1:log-level=error", output.path]), job: "Check fixture", stage: "fixture")
        let value = try CheckReport.read(output, inspector: inspector, service: service, options: CheckOptions(), runner: runner)
        try expect(value.video == expected, "\(name) expected \(expected), got \(value.video)")
        try expect(value.audio == "No audio", "Video without audio should say No audio, got \(value.audio)")
    }
    try checkPassiveMediaRead(root, movie: folder.appendingPathComponent("PQ.mkv"), rpu: RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin"), tools: tools, runner: runner)
    let cancelled = ToolRunner(); cancelled.cancel()
    do { _ = try CheckReport.read(mixed, inspector: inspector, service: service, options: CheckOptions(), runner: cancelled); throw DoviRemuxerError("Check ignored cancellation") }
    catch is CancellationError { }
    var config = Configuration(); config.remux.srtLanguages = ["jpn"]; config.check.disabled = [.italics, .topAlignment]; config.check.subtitleLanguages = ["pol"]
    config.check.requireEpisodeTitle = false
    let file = folder.appendingPathComponent("config.json"); try config.save(to: file)
    let restored = try Configuration.load(from: file)
    try expect(restored.check == config.check && restored.remux.srtLanguages == ["jpn"], "Independent Check and Remux languages survive JSON round trip")
    try #"{"remux":{"srt_languages":["jpn"]},"check":{"require_movie_title":false}}"#.write(to: file, atomically: true, encoding: .utf8)
    let partialOptions = try Configuration.load(from: file).check
    try expect(!partialOptions.requireMovieTitle && partialOptions.requireEpisodeTitle && partialOptions.disabled.isEmpty && partialOptions.subtitleLanguages.isEmpty, "Omitting Check languages leaves the requirement empty regardless of Remux languages")
    config.check.subtitleLanguages = []
    try config.save(to: file)
    try expect(try Configuration.load(from: file).check.subtitleLanguages.isEmpty, "An empty required language list stays empty after restart")
    print("✓ Real Check reader: mixed and missing RPU levels, deterministic reuse, original container metadata, SRT, cancellation and configuration.")
}

func checkPassiveMediaRead(_ root: URL, movie: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let inspector = Inspector(tools: tools, temp: root), service = RPUService(tools: tools, temp: root)
    let commands = Mutex<[String]>([])
    let capture: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event.message) } } }
    let asset = try inspector.inspect(movie, runner: runner)
    let header = try VideoDetails.read(movie, tools: tools, runner: runner)
    let coldTools = try Tools(configuration: Configuration())
    let shared = try CheckReport.read(movie, inspector: Inspector(tools: coldTools, temp: root), service: RPUService(tools: coldTools, temp: root),
                                      options: CheckOptions(), cachedRPUOnly: true, metadata: asset, metadataStamp: FileStamp(movie),
                                      videoDetails: header, runner: runner, log: capture)
    try expect(shared.video == "HDR" && commands.withLock { $0.isEmpty },
               "Shared metadata keeps HDR classification without any tool calls, even with an empty probe cache")
    let fast = try CheckReport.read(movie, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    try expect(fast.rpuUnchecked && fast.findings.filter { $0.rule.group == .rpu }.allSatisfy { $0.status == .skipped && $0.detail == "RPU unchecked" }
               && commands.withLock { !$0.contains { $0.contains("dovi_tool") } }, "Automatic skips unavailable RPU without extracting or sampling HEVC")
    commands.withLock { $0.removeAll() }
    _ = try inspector.inspect(movie, sampleDV: true, runner: runner, log: capture)
    try expect(commands.withLock { $0.contains { $0.contains("extract-rpu") } && !$0.contains { $0.contains("ffprobe") || $0.contains("mkvmerge") || $0.contains("mediainfo") } },
               "Explicit profile confirmation after passive inspection samples uncertain DV while reusing metadata")
    commands.withLock { $0.removeAll() }
    _ = try inspector.inspect(movie, runner: runner, log: capture)
    try expect(commands.withLock { $0.isEmpty }, "Enriched inspection stays cached")
    do { _ = try service.extract(movie, runner: runner, log: capture); throw DoviRemuxerError("Non-DV accepted") }
    catch is NoRPUMetadata { }
    let full = try CheckReport.read(movie, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    try expect(full.findings.filter { $0.rule.group == .rpu }.allSatisfy { $0.status == .skipped && !$0.detail.contains("Extract RPU") }
               && commands.withLock { $0.contains { $0.contains("extract-rpu") } }, "Explicit extraction confirms non-DV; automatic Check reuses that conclusion")

    let folder = movie.deletingLastPathComponent(), raw = folder.appendingPathComponent("Base.hevc")
    let injected = folder.appendingPathComponent("DV.hevc"), dv = folder.appendingPathComponent("DV.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:v", "-c", "copy", "-f", "hevc", raw.path]), job: "Automatic fixture", stage: "fixture")
    commands.withLock { $0.removeAll() }
    let rawFast = try CheckReport.read(raw, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    try expect(rawFast.video == "HDR" && rawFast.rpuUnchecked && rawFast.findings.contains { $0.rule == .cm && $0.status == .skipped && $0.detail == "RPU unchecked" }
               && commands.withLock { !$0.contains { $0.contains("dovi_tool") || $0.contains("mkvmerge") } }, "Automatic reads raw HEVC metadata without container identification, sampling or extraction")
    let p8 = try service.edit(rpu, json: Data(#"{"mode":2}"#.utf8), runner: runner)
    let shortened = try service.sync(p8, baseFrames: 2, shift: 0, runner: runner)
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-r", shortened.path, "-o", injected.path, raw.path]), job: "Automatic fixture", stage: "fixture")
    try checkProfileConfirmation(root, plain: raw, dolby: injected, tools: tools, runner: runner)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", dv.path, "--default-duration", "0:5fps", injected.path]), job: "Automatic fixture", stage: "fixture")
    commands.withLock { $0.removeAll() }
    let profile = try CheckReport.read(dv, inspector: inspector, service: service, options: CheckOptions(), runner: runner, log: capture)
    try expect(profile.video == "DV 8" && profile.findings.contains { $0.rule == .dv && $0.status == .info && $0.detail == "DV 8" }
               && profile.rpuUnchecked && profile.findings.contains { $0.rule == .cm && $0.status == .skipped && $0.detail == "RPU unchecked" }
               && commands.withLock { !$0.contains { $0.contains("dovi_tool") } }, "Automatic reads a real container DV profile without extracting RPU")
    _ = try service.extract(dv, runner: runner)
    commands.withLock { $0.removeAll() }
    let cached = try CheckReport.read(dv, inspector: inspector, service: RPUService(tools: tools, temp: root), options: CheckOptions(), runner: runner, log: capture)
    try expect(cached.findings.contains { $0.rule == .cm && $0.status != .skipped }
               && commands.withLock { !$0.contains { $0.contains("extract-rpu") } }, "Automatic reuses full RPU from disk across service instances")
    let metadata = try inspector.inspect(dv, runner: runner)
    let subtitles = folder.appendingPathComponent("DV.en.srt").standardizedFileURL.resolvingSymlinksInPath()
    try "Not SRT\n".write(to: subtitles, atomically: true, encoding: .utf8)
    let refreshed = try cached.refreshingSubtitles(metadata: metadata, runner: runner)
    try expect(refreshed.findings.contains { $0.rule == .subtitleSyntax && $0.status == .error && $0.file == subtitles }
               && refreshed.externalSubtitles?.map(\.source) == [subtitles], "Explicit refresh discovers and validates newly added external subtitles")
    let preserved = cached.findings.filter { [.rpu, .audio].contains($0.rule.group) || $0.rule == .internalSubtitles }
    let afterRefresh = refreshed.findings.filter { [.rpu, .audio].contains($0.rule.group) || $0.rule == .internalSubtitles }
    try expect(preserved.map(\.detail) == afterRefresh.map(\.detail) && preserved.map(\.status) == afterRefresh.map(\.status)
               && refreshed.rpuUnchecked == cached.rpuUnchecked, "Subtitle refresh preserves complete RPU, audio and embedded-subtitle findings")
    try "1\n00:00:00,000 --> 00:00:00,100\nText\n".write(to: subtitles, atomically: true, encoding: .utf8)
    let corrected = try refreshed.refreshingSubtitles(metadata: metadata, runner: runner)
    try expect(corrected.findings.contains { $0.rule == .subtitleSyntax && $0.status == .ok && $0.file == subtitles }, "Subtitle refresh rereads edited SRT contents")
    try FileManager.default.removeItem(at: subtitles)
    let removed = try corrected.refreshingSubtitles(metadata: metadata, runner: runner)
    try expect(removed.externalSubtitles?.isEmpty == true && !removed.findings.contains { $0.file == subtitles }, "Subtitle refresh retires findings for removed SRT files")
    var configuration = Configuration(); configuration.findRPUInOutput = true
    let destination = folder.appendingPathComponent("Originals")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: shortened, to: destination.appendingPathComponent(TemporaryStorage.originalName(raw)))
    commands.withLock { $0.removeAll() }
    let external = try CheckReport.read(raw, inspector: inspector, service: RPUService(tools: tools, temp: root, configuration: configuration), options: CheckOptions(), outputDirectory: destination, runner: runner, log: capture)
    try expect(external.findings.contains { $0.rule == .cm && $0.status != .skipped }
               && commands.withLock { !$0.contains { $0.contains("extract-rpu") } }, "Automatic honors configured Original RPU lookup in the output directory")
    try checkAvailableAnalysis(root, movie: dv, rpu: rpu, tools: tools, runner: runner)
    print("✓ Automatic Check: no implicit extraction or sampling, metadata profile, cache enrichment and existing RPU reuse.")
}

func checkAvailableAnalysis(_ root: URL, movie: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let service = RPUService(tools: tools, temp: root)
    let commands = Mutex<[String]>([])
    let capture: LogSink = { if $0.level == .command { let message = $0.message; commands.withLock { $0.append(message) } } }
    try expect(service.cachedExtraction(movie) != nil && service.cachedExtraction(movie, sampleSeconds: 2) == nil,
               "A full RPU cannot masquerade as an exact sample")
    do { _ = try service.extract(movie, sampleSeconds: 2, allowExtraction: false, runner: runner, log: capture); throw DoviRemuxerError("Implicit sample accepted") }
    catch is RPUExtractionRequired { }
    try expect(commands.withLock { !$0.contains { $0.contains("extract-rpu") || $0.contains("editor") } }, "Passive analysis never creates a missing sample")
    let sample = try service.extract(rpu, sampleSeconds: 2, fps: 24, runner: runner)
    let restarted = RPUService(tools: tools, temp: root)
    commands.withLock { $0.removeAll() }
    let reused = try restarted.extract(rpu, sampleSeconds: 2, fps: 24, allowExtraction: false, runner: runner, log: capture)
    try expect(reused == sample && commands.withLock { $0.isEmpty }, "An exact sample survives a service restart without tool calls")
    try expect(restarted.cachedExtraction(rpu, sampleSeconds: 1, fps: 24) == nil
               && restarted.cachedExtraction(rpu, sampleSeconds: 2, fps: 25) == nil, "Sample duration and raw-RPU FPS belong to its identity")
    let unknown = root.appendingPathComponent("Unknown.hevc")
    try Data("placeholder".utf8).write(to: unknown)
    commands.withLock { $0.removeAll() }
    do { _ = try service.compare([RPUComparisonInput(rpu), RPUComparisonInput(unknown)], trimStart: 0, trimEnd: 0,
                                allowExtraction: false, runner: runner, log: capture); throw DoviRemuxerError("Implicit extraction accepted") }
    catch is RPUExtractionRequired { }
    try expect(commands.withLock { !$0.contains { $0.contains("editor") || $0.contains("extract-rpu") } }, "Checksum analysis checks availability before producing normalized files")

    let parallel = Mutex<[Result<URL, Error>]>([])
    DispatchQueue.concurrentPerform(iterations: 2) { _ in
        let result = Result {
            let separate = RPUService(tools: tools, temp: root)
            let edited = try separate.normalized(rpu, trimStart: 2, trimEnd: 3, runner: ToolRunner())
            _ = try separate.exportMetadata(edited, types: [.cuts, .l5], runner: ToolRunner())
            return edited
        }
        parallel.withLock { $0.append(result) }
    }
    let normalized = try parallel.withLock { try $0.map { try $0.get() } }
    try expect(normalized.count == 2 && normalized[0] == normalized[1], "Concurrent automatic views reuse one edit/export workspace without lock errors")

    commands.withLock { $0.removeAll() }
    do { _ = try service.videoFrameCount(movie, runner: runner, log: capture) }
    catch is VideoScanRequired { }
    try expect(commands.withLock { !$0.contains { $0.contains("-count_packets") } }, "Passive frame counting never scans the full video")
}
