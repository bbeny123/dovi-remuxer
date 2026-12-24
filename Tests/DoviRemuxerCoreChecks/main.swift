import Foundation
import DoviRemuxerCore
import Synchronization

if CommandLine.arguments.dropFirst().first == "--application-identity" {
    print(ApplicationIdentity.name); print(ApplicationIdentity.executable); print(ApplicationIdentity.writingApplication)
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "--localization-probe" {
    let frames = 3, filename = "Zażółć.mkv"
    print(localized("Ready"))
    print(localized("Frames: \(frames)"))
    print(ArtifactLocation.source.title)
    print(ArtifactLocation.source.rawValue)
    print(localized("Missing input: \(filename)"))
    print(localized("50% complete"))
    exit(0)
}

let inheritedCheckData = ProcessInfo.processInfo.environment["DOVI_REMUXER_CHECK_DATA"]
let checkDataPath = inheritedCheckData ?? FileManager.default.temporaryDirectory.appendingPathComponent("dovi-remuxer-check-data-" + UUID().uuidString).path
if inheritedCheckData == nil {
    atexit { try? FileManager.default.removeItem(atPath: checkDataPath) }
}
try AppDataStorage.configure([checkDataPath])
setenv("DOVI_REMUXER_CHECK_DATA", checkDataPath, 1)

// Usage: DoviRemuxerCoreChecks [root [sample [group]]]
if CommandLine.arguments.count == 4, !CommandLine.arguments[1].hasPrefix("--") {
    let sample = CommandLine.arguments[2]
    try runCheckGroup(CommandLine.arguments[3], path: CommandLine.arguments[1], sample: sample.isEmpty ? nil : URL(fileURLWithPath: sample))
    exit(0)
}

func fixtureDirectory(in path: String, prefix: String) throws -> URL {
    let parent = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    let directory = parent.appendingPathComponent(prefix + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

if CommandLine.arguments.dropFirst().first == "--interrupt-stage" {
    try interruptStage(input: URL(fileURLWithPath: CommandLine.arguments[2]), root: URL(fileURLWithPath: CommandLine.arguments[3]),
                       output: URL(fileURLWithPath: CommandLine.arguments[4]), grouped: CommandLine.arguments[5] == "true")
}

if try runFocusedChecks(CommandLine.arguments) { exit(0) }

let timeoutStart = Date()
do {
    _ = try ToolRunner(timeout: 0.15).pipeline([
        ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 10 & wait"]),
        ToolCommand(URL(fileURLWithPath: "/bin/cat"), [])
    ], job: "timeout", stage: "timeout", capture: true)
    throw DoviRemuxerError("Pipeline should time out")
} catch let error as DoviRemuxerError {
    guard error.message.contains("timed out"), Date().timeIntervalSince(timeoutStart) < 3 else { throw error }
}

func expect(_ value: @autoclosure () throws -> Bool, _ message: String, line: Int = #line) throws {
    guard try value() else { throw DoviRemuxerError("Check failed (line \(line)): \(message)") }
}

try checkAppDataStorage(FileManager.default.temporaryDirectory)
try checkCaches()
try checkToolDeadlines()
try checkAnalysis()
try checkSubtitleWorkshop()
try checkMediaRules()
try checkRemuxDefaults()
try checkExportDefaults()
do {
    let folder = try fixtureDirectory(in: FileManager.default.temporaryDirectory.path, prefix: "derived-names-")
    defer { try? FileManager.default.removeItem(at: folder) }
    try checkDerivedNames(folder)
}
try checkLogs()
try checkSubtitleFilenameTags()
try checkCommentaryRules()
try expect(Language.filenameCode("../../outside") == "und", "invalid language metadata cannot become an output path")

let url = URL(fileURLWithPath: "/input.mkv")
let shellArguments = ["", "path with spaces", "O'Brien", "$HOME", "$(echo expanded)", "`echo expanded`", "a;b|c&<>", "line\nnext", "Zażółć"]
let shellCommand = ToolCommand(URL(fileURLWithPath: "/usr/bin/printf"), ["%s\\0"] + shellArguments)
let shell = Process(), shellOutput = Pipe(), shellInput = Pipe()
shell.executableURL = URL(fileURLWithPath: "/bin/sh")
shell.arguments = ["-s"]
shell.standardInput = shellInput
shell.standardOutput = shellOutput
try shell.run()
// Process normalizes Unicode arguments on macOS; stdin preserves the copied command's bytes.
shellInput.fileHandleForWriting.write(Data((shellCommand.shellDescription + "\n").utf8))
shellInput.fileHandleForWriting.closeFile()
let printedArguments = shellOutput.fileHandleForReading.readDataToEndOfFile()
shell.waitUntilExit()
try expect(shell.terminationStatus == 0 && printedArguments == Data((shellArguments.joined(separator: "\0") + "\0").utf8), "copied command preserves literal arguments without shell expansion")
let spacedTool = ToolCommand(URL(fileURLWithPath: "/Tools Dir/my tool"), ["/Volumes/Media Drive/Film.mkv", "/Tools Dir/my tool"])
try expect(spacedTool.shellDescription == "'/Tools Dir/my tool' '/Volumes/Media Drive/Film.mkv' '/Tools Dir/my tool'", "full command quotes executable and file paths")
try expect(spacedTool.shortShellDescription == "'my tool' '/Volumes/Media Drive/Film.mkv' '/Tools Dir/my tool'", "short command changes only the executable, preserving identical paths in arguments")
let commandLogs = Mutex<[LogEvent]>([])
let pipelineOutput = try ToolRunner().pipeline([
    ToolCommand(URL(fileURLWithPath: "/usr/bin/printf"), ["%s", "/Volumes/Media Drive/Film.mkv"]),
    ToolCommand(URL(fileURLWithPath: "/bin/cat"), [])
], job: "test", stage: "pipeline", capture: true) { event in
    commandLogs.withLock { $0.append(event) }
}
let commands = commandLogs.withLock { $0.filter { $0.level == .command } }
try expect(commands.count == 1, "pipeline emits one command event")
try expect(commands[0].displayMessage == "$ printf %s '/Volumes/Media Drive/Film.mkv' | cat", "GUI command shortens both executables in a pipeline")
try expect(commands[0].message == "$ /usr/bin/printf %s '/Volumes/Media Drive/Film.mkv' | /bin/cat", "command log retains full executable paths")
try expect(commands[0].text.hasSuffix(commands[0].message), "CLI and file log retain the full command")
try expect(pipelineOutput == Data("/Volumes/Media Drive/Film.mkv".utf8), "command formatting does not change executed arguments")
try expect(LogEvent(job: "test", stage: "test", level: .tool, message: "/Tools Dir/my tool").displayMessage == "/Tools Dir/my tool", "ordinary tool output remains unchanged")
for (format, channels, layout, expected) in [
    ("DTS-UHD", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X IMAX 7.1"),
    ("DTS XLL X IMAX", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X IMAX 7.1"),
    ("DTS XLL X", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X 7.1"),
    ("DTS XLL", 6, "L R C LFE Ls Rs", "DTS-HD MA 5.1"),
    ("DTS-ES", 7, "L R C LFE Ls Rs Cb", "DTS-ES 6.1"),
    ("DTS", 6, "L R C LFE Ls Rs", "DTS 5.1"),
    ("MLP FBA 16-ch", 8, "L R C LFE Ls Rs Lb Rb", "TrueHD Atmos 7.1"),
    ("MLP FBA", 6, "L R C LFE Ls Rs", "TrueHD 5.1"),
    ("TrueHD", 2, "L R", "TrueHD 2.0"),
    ("E-AC-3 JOC", 6, "L R C LFE Ls Rs", "EAC-3 Atmos 5.1"),
    ("E-AC-3", 6, "L R C LFE Ls Rs", "EAC-3 5.1"),
    ("E-AC-3 Dep", 8, "L R C LFE Ls Rs Lb Rb", "EAC-3 7.1"),
    ("E-AC-3 Dep JOC", 8, "L R C LFE Ls Rs Lb Rb", "EAC-3 Atmos 7.1"),
    ("AC-3", 2, "L R", "AC-3 2.0"),
    ("AC-3", 6, "L R C Ls Rs Cb", "AC-3 6.0")
] {
    try expect(AudioTrackName.make(format: format, channels: channels, layout: layout) == expected, "Bash audio naming: \(format)")
}
for (format, title) in [("AC-3", "AC-3 5.1-EX"), ("E-AC-3", "EAC-3 5.1-EX")] {
    try expect(AudioTrackName.make(format: format, channels: 6, layout: "L R C LFE Ls Rs", mode: "Dolby Surround EX") == title, "EX title for \(format)")
}
try expect(AudioTrackName.make(format: "AAC LC", channels: 2, layout: "L R") == nil, "unrecognized audio keeps its source title")
try expect(AudioTrackName.make(format: "AC-3", channels: nil, layout: "") == "AC-3", "missing channel count is not invented")
var audio = [Track(source: url, index: 0, kind: .audio, codec: "truehd"),
             Track(source: url, index: 1, kind: .audio, codec: "ac3"),
             Track(source: url, index: 2, kind: .audio, codec: "dts"),
             Track(source: url, index: 3, kind: .audio, codec: "ac3")]
for i in audio.indices { audio[i].language = i < 2 ? "eng" : "pol" }
audio[2].isDefault = true
try expect(TrackSelection.apply(to: audio, audioLanguages: [], srtLanguages: []).filter(\.selected).map(\.index) == [0, 1], "file order wins over default flag; TrueHD keeps AC3")
try expect(TrackSelection.apply(to: audio, audioLanguages: ["pl"], srtLanguages: []).allSatisfy(\.selected), "all tracks of extra languages are retained")
var ddPlus = Track(source: url, index: 4, kind: .audio, codec: "eac3")
ddPlus.language = "en"
for pair in [[ddPlus, audio[1]], [audio[1], ddPlus]] {
    let tracks = [audio[0], audio[3]] + pair
    let selected = TrackSelection.apply(to: tracks, audioLanguages: [], srtLanguages: []).filter(\.selected)
    try expect(selected.map(\.id) == [audio[0].id, pair[0].id], "TrueHD uses the first same-language AC-3 or E-AC-3 in file order")
}
let dtsAudio = [Track(source: url, index: 0, kind: .audio, codec: "dts"), Track(source: url, index: 1, kind: .audio, codec: "ac3")]
try expect(TrackSelection.apply(to: dtsAudio, audioLanguages: [], srtLanguages: []).filter(\.selected).map(\.index) == [0], "DTS does not add separate compatibility track")

var subs = [Track(source: url, index: 0, kind: .subtitles, codec: "subrip"),
            Track(source: url, index: 1, kind: .subtitles, codec: "ass"),
            Track(source: url, index: 2, kind: .subtitles, codec: "mov_text"),
            Track(source: url, index: 3, kind: .subtitles, codec: "hdmv_pgs_subtitle"),
            Track(source: URL(fileURLWithPath: "/input.eng.srt"), index: 0, kind: .subtitles, codec: "subrip")]
for i in subs.indices { subs[i].language = "pol" }
subs[4].language = "eng"; subs[4].isExternal = true
try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: ["pl"]).filter(\.selected).map(\.id) == [subs[0].id, subs[2].id, subs[4].id], "text languages select SRT and mov_text; external SRT ignores language filter")
try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], pgsLanguages: ["pl"]).filter(\.selected).map(\.id) == [subs[3].id, subs[4].id], "PGS has independent languages and does not select embedded text or ASS")
try expect(TrackSelection.apply(to: audio, audioLanguages: [], srtLanguages: [], audioAllLanguages: true).allSatisfy(\.selected),
           "All audio includes every source language without changing the saved language list")
try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], srtAllLanguages: true).filter(\.selected).map(\.id) == [subs[0].id, subs[2].id, subs[4].id],
           "All SRT includes SRT and mov_text while leaving PGS and ASS untouched")
try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], pgsAllLanguages: true).filter(\.selected).map(\.id) == [subs[3].id, subs[4].id],
           "All PGS includes embedded PGS independently of text languages and nearby SRT")

for (source, title) in [("Blade.Runner.2049.2017.2160p.mkv", "Blade Runner 2049"), ("1917.2019.2160p.mkv", "1917"), ("Series.S01E02.2160p.mkv", "Series S01E02"), ("The.100.2014.S01E02.2160p.mkv", "The 100 S01E02")] {
    try expect(MediaName(URL(fileURLWithPath: "/" + source)).title == title, "clean title for \(source)")
}
try expect(MediaName(URL(fileURLWithPath: "/Series.S01E02.2160p.mkv")).episode == "S01E02", "episode folder token")
for (file, title) in [("Blade.Runner.2049.2017.2160p", "Blade Runner 2049"), ("Blade.Runner.2049.2160p", "Blade Runner"), ("Dune.2021.2160p", "Dune"),
                      ("Blade Runner 2049", "Blade Runner 2049"), ("Wonder Woman 1984", "Wonder Woman 1984")] {
    try expect(MediaName(URL(fileURLWithPath: "/\(file).mkv")).title == title, "title of \(file)")
}
func matchesSubtitle(_ file: String, _ title: String, year: String? = nil) -> Bool {
    SubtitleName(URL(fileURLWithPath: "/\(file).srt")).matches(SubtitleName.normalized(title), year: year)
}
try expect(matchesSubtitle("Example.Film.pol", "Example Film"), "matching subtitle")
try expect(!matchesSubtitle("ExampleXFilm.pol", "Example Film"), "dots are literal")
for (subtitle, title, year, expected) in [("Avatar.The.Way.of.Water.2022.pl", "Avatar", "2009", false), ("Rocky.II.1979.en", "Rocky", "1976", false),
                                          ("Avatar.2009.pl", "Avatar", "2009", true), ("Avatar.pl", "Avatar", "2009", true),
                                          ("Avatar.2022.pl", "Avatar", nil, true), ("Blade.Runner.2049.2017.pl", "Blade Runner 2049", "2017", true),
                                          ("1917.2019.pl", "1917", "2019", true), ("Film.2010.Remastered.2015.pl", "Film", "2010", true)] {
    try expect(matchesSubtitle(subtitle, title, year: year) == expected,
               "subtitle \(subtitle) for \(title) \(year ?? "without a year")")
}
try expect(!matchesSubtitle("Example.Film2.pol", "Example Film"), "title boundary")
try expect(matchesSubtitle("Film.[Cut].eng", "Film [Cut]"), "regex metacharacters are literal")
for name in ["Film.pol.forced.srt", "Film-FORCED.pl.srt", "Film.FORCED.pol.srt"] {
    let track = Subtitles.track(at: URL(fileURLWithPath: "/" + name))
    try expect(track.language == "pol" && track.forced, "language and forced are independent: \(name)")
}
for (name, language, sdh) in [("Film.en.hi.srt", "eng", true), ("Film.en.sdh.srt", "eng", true), ("Film.hi.srt", "hin", false)] {
    let track = Subtitles.track(at: URL(fileURLWithPath: "/" + name))
    try expect(track.language == language && track.hearingImpaired == sdh, "HI beside a language means hearing impaired: \(name) \(track.language)")
}
try expect(!Subtitles.track(at: URL(fileURLWithPath: "/Forced.Notice.pol.srt")).forced, "forced in the movie title is not a suffix flag")
for (source, expected) in [
    ("The Devil Wears Prada 2.pl.srt", "The Devil Wears Prada 2.Edited.pl"),
    ("Film.pl.srt", "Film.Edited.pl"), ("Film.POL.forced.srt", "Film.Edited.POL.forced"),
    ("Film.pt-BR.sdh.srt", "Film.Edited.pt-BR.sdh"), ("Film.1080p.srt", "Film.1080p.Edited"),
    ("Film.en.sdh.track-2.srt", "Film.Edited.en.sdh.track-2"), ("Film.forced.pl.srt", "Film.Edited.forced.pl"),
    ("Film.hi.srt", "Film.Edited.hi"), ("Film.vi.forced.srt", "Film.Edited.vi.forced"),
    ("Film.en.hi.srt", "Film.Edited.en.hi"),
    ("Film-pl.srt", "Film.Edited-pl"), ("Film_pl.srt", "Film.Edited_pl"),
    ("Film.DV-pl.srt", "Film.DV.Edited-pl"),
    ("Film.SD-pl.srt", "Film.SD.Edited-pl"), ("Film.sd-PL.srt", "Film.Edited.sd-PL"),
    ("Film.HI-pl.srt", "Film.Edited.HI-pl"),
    ("Film.pl-en.srt", "Film.pl.Edited-en"),
    ("Film forced-pl.srt", "Film.Edited forced-pl"),
    ("Film.zh-Hant-TW.srt", "Film.Edited.zh-Hant-TW"),
    ("Film.srt", "Film.Edited")
] {
    try expect(Subtitles.editedFilenameStem(for: URL(fileURLWithPath: "/" + source)) == expected, "Edited subtitle save stem for \(source)")
}
for (source, language) in [("Film-pl.srt", "pol"), ("Film_pl.srt", "pol"), ("Film forced-pl.srt", "pol"),
                           ("Film.DV-pl.srt", "pol"), ("Film.HI-pl.srt", "pol"), ("Film.vi-pl.srt", "pol"),
                           ("Film.SD-pl.srt", "pol"), ("Film.SD-PL.srt", "pol"),
                           ("Film.sd-PL.srt", "snd"), ("Film.SD-PK.srt", "snd"), ("Film.SD-Latn-PL.srt", "snd"),
                           ("Film.pl-en.srt", "eng"), ("Film.en-GB.srt", "eng"), ("Film.es-419.srt", "spa"),
                           ("Film.hi-IN.srt", "hin"), ("Film.vi-VN.srt", "vie"),
                           ("Film.hi.srt", "hin"), ("Film.en.hi.srt", "eng"), ("Film.pt-BR.sdh.srt", "por"),
                           ("Film.en.sdh.track-2.srt", "eng")] {
    let input = URL(fileURLWithPath: "/" + source)
    let edited = URL(fileURLWithPath: "/" + Subtitles.editedFilenameStem(for: input)).appendingPathExtension("srt")
    let before = Subtitles.track(at: input), after = Subtitles.track(at: edited)
    try expect(before.language == language && after.language == language && before.forced == after.forced,
               "Subtitle language and flags survive an Edited save for \(source)")
}
for (code, expected) in [("pol", "pl"), ("eng", "en"), ("ger", "de"), ("fre", "fr"), ("cze", "cs"), ("dut", "nl"), ("chi", "zh"), ("ukr", "uk"), ("pl", "pl"), ("und", "und"), ("fil", "fil")] {
    try expect(Language.filenameCode(code) == expected, "sidecar language code: \(code)")
}
var video = Track(source: url, index: 0, kind: .video, codec: "hevc")
video.selected = true; video.dvProfile = 8
var lossy = Track(source: url, index: 1, kind: .audio, codec: "ac3"); lossy.selected = true
var options = RemuxOptions(input: url, configuration: Configuration())
options.outputDirectory = URL(fileURLWithPath: "/output")
var request = RemuxRequest(asset: MediaAsset(url: url, tracks: [video, lossy]), tracks: [video, lossy], options: options)
try expect(request.resolvedFormat == .mp4, "DV8 and lossy defaults to MP4")
request.tracks[0].dvProfile = 7
try expect(request.resolvedFormat == .mkv && !request.mp4Problems.isEmpty, "DV7 blocks MP4")
request.tracks[0].dvProfile = nil
try expect(request.resolvedFormat == .mkv && request.mp4Problems.isEmpty, "no DV defaults to MKV but allows explicit MP4")
request.tracks[0].dvProfile = 8
var truehd = Track(source: url, index: 2, kind: .audio, codec: "truehd"); truehd.selected = true
request.tracks.append(truehd)
try expect(request.resolvedFormat == .mkv, "selected lossless requires MKV")
try expect(request.warnings.contains("Lossy audio precedes lossless audio."), "lossy audio before lossless is reported")
request.tracks[2].selected = false
try expect(request.resolvedFormat == .mp4, "unselected lossless does not block MP4")
var pgs = Track(source: url, index: 3, kind: .subtitles, codec: "hdmv_pgs_subtitle"); pgs.selected = true
request.tracks.append(pgs)
try expect(request.resolvedFormat == .mkv, "selected bitmap subtitle requires MKV")
request.tracks[3].selected = false
request.tracks += [Subtitles.track(at: URL(fileURLWithPath: "/Film.pol.forced.srt")), Subtitles.track(at: URL(fileURLWithPath: "/Film.pl.forced.srt"))]
let sidecars = try request.plan().subtitles.map { $0.destination.lastPathComponent }
try expect(sidecars == ["input.pl.forced.srt", "input.pl.forced.2.srt"], "duplicate sidecars receive distinct short-code names")
request.tracks[4].language = "../../outside"
do { _ = try request.plan(); throw DoviRemuxerError("unsafe language should fail") }
catch let error as DoviRemuxerError { try expect(error.message.contains("language code"), "language cannot escape output directory") }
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
print("✓ Audio, subtitles, naming, containers, sidecars and batch rules passed.")
if let path = CommandLine.arguments.dropFirst().first {
    let sample = CommandLine.arguments.dropFirst(2).first.map { URL(fileURLWithPath: $0) }
    let folder = try fixtureDirectory(in: path, prefix: "remuxer-config-check-")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("config.json")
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
    print("✓ Batch folder scanning, deduplication and cancellation passed.")
    let movie = inputs.appendingPathComponent("Video2.MKV")
    let subtitle = inputs.appendingPathComponent("ignored.srt")
    let hevc = inputs.appendingPathComponent("replacement.HEVC")
    try Data().write(to: hevc)
    let mixed = try RemuxDrop([movie, alias, subtitle, hevc, subtitle])
    try expect(mixed.inputs == [movie] && mixed.auxiliary == [subtitle, hevc], "drop deduplicates main inputs and keeps SRT/HEVC as auxiliary files")
    try expect(try RemuxDrop([subtitle, hevc]).inputs.isEmpty, "auxiliary-only drop has no main input")
    try expect(try RemuxDrop([inputs, movie]).inputs == top, "folder and overlapping explicit inputs are deduplicated")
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
    print("✓ Drop classification, shallow folder scanning, auxiliary files and cancellation passed.")
    print("✓ JSON round trip and partial config defaults passed.")
    try runCheckGroups(path: path, sample: sample)
}
