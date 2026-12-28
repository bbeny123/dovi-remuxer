import Foundation
import DoviRemuxerCore

func checkDerivedNames(_ root: URL) throws {
    let folder = root.appendingPathComponent("naming")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var config = Configuration(); config.tempDirectory = root.path
    let mkv = folder.appendingPathComponent("Film.2024.Release.mkv"), mp4 = folder.appendingPathComponent("Film.2024.Release.mp4")
    for file in [mkv, mp4] { try Data("fixture".utf8).write(to: file) }
    var options = ExportOptions(configuration: config)
    options.outputDirectory = folder.appendingPathComponent("export")
    options.kinds = [.hevc, .rpu, .cuts, .l5, .srt, .topsubs, .mp3, .png]; options.pictureTimes = [.seconds(0)]
    options.srtLanguages.all = true; options.topsubsLanguages.all = true; options.audioLanguages.all = true
    func asset(_ source: URL) -> MediaAsset {
        var pgs = Track(source: source, index: 3, kind: .subtitles, codec: "hdmv_pgs_subtitle")
        pgs.forced = true; pgs.language = "eng"
        return MediaAsset(url: source, tracks: [Track(source: source, index: 0, kind: .video, codec: "hevc"),
                                        Track(source: source, index: 1, kind: .audio, codec: "aac"),
                                        Track(source: source, index: 2, kind: .subtitles, codec: "subrip"), pgs])
    }
    var request = BatchRules(configuration: config).request(for: asset(mkv), subtitles: [])
    request.options.createSubfolder = true
    request.options.title = "Film: Part / Two"
    let titled = try request.plan()
    try expect(titled.output.deletingLastPathComponent().lastPathComponent == "Film Part Two"
               && titled.request.options.title == "Film: Part / Two", "Folder sanitization preserves the metadata title")
    request.options.title = "../:"
    try expect(try request.plan().output.deletingLastPathComponent().lastPathComponent == "Film",
               "An unusable folder title falls back to the source name")
    var yearConfig = config; yearConfig.keepYear = true; yearConfig.createSubfolder = true
    for (input, title, name) in [("Film.2024.Release.mkv", "Film", "Film (2024)"), ("Film (2024).mkv", "Film", "Film (2024)"),
                                 ("Blade Runner 2049.mkv", "Blade Runner 2049", "Blade Runner 2049"), ("Show.2020.S01E02.mkv", "Show S01E02", "Show S01E02")] {
        let file = folder.appendingPathComponent(input), plan = try BatchRules(configuration: yearConfig).request(for: asset(file), subtitles: []).plan()
        var export = ExportOptions(configuration: yearConfig); export.kinds = [.rpu]
        let exportFolder = try ExportPlan(input: file, asset: asset(file), options: export).outputs[0].deletingLastPathComponent().lastPathComponent
        let expected = input.hasPrefix("Show") ? "S01E02" : name
        try expect(plan.request.options.title == title && plan.output.deletingPathExtension().lastPathComponent == name
                   && plan.output.deletingLastPathComponent().lastPathComponent == expected && exportFolder == expected,
                   "A kept year names the file and folder of \(input), not its title")
    }
    let first = try ExportPlan(input: mkv, asset: asset(mkv), options: options)
    let second = try ExportPlan(input: mp4, asset: asset(mp4), options: options)
    try expect(first.items.first { $0.kind == .rpu }?.output.lastPathComponent == "Film.2024.Release.mkv.Original.bin", "RPU export keeps the complete original input name")
    try expect(first.items.first { $0.kind == .srt }?.output.lastPathComponent == "Film.2024.Release.mkv.track-2.und.srt", "SRT keeps the complete source name and ends with the language")
    try expect(first.items.first { $0.kind == .topsubs }?.output.lastPathComponent == "Film.2024.Release.mkv.track-3.forced.en.topsubs.sup",
               "Topsubs keeps flags and language after the track number")
    for item in first.items {
        try expect(item.output.lastPathComponent.hasPrefix("Film.2024.Release.mkv."), "All exports preserve the source filename")
    }
    let outputs = Set(first.outputs)
    try expect(outputs.isDisjoint(with: second.outputs), "different input containers cannot collide in derived exports")
    var hybrid = HybridOptions(input: mkv, configuration: config); hybrid.output = .rpu
    try expect(try HybridPlan(base: mkv, options: hybrid).outputURL().lastPathComponent == "Film.2024.Release.mkv.Hybrid.bin", "Hybrid RPU retains input filename")
    hybrid.output = .hevc
    try expect(try HybridPlan(base: mkv, options: hybrid).outputURL().lastPathComponent == "Film.2024.Release.mkv.Hybrid.hevc", "Hybrid HEVC retains input filename")
    hybrid.output = .mkv
    try expect(try HybridPlan(base: mkv, asset: asset(mkv), options: hybrid).outputURL().lastPathComponent == "Film.Hybrid.mkv", "final Hybrid container retains clean naming")
    var generate = GenerateOptions(input: mkv, configuration: config); generate.output = .rpu
    try expect(try GeneratePlan(source: mkv, options: generate).outputURL().lastPathComponent == "Film.2024.Release.mkv.Generated.bin", "Generate RPU retains input filename")
    let series = folder.appendingPathComponent("Show.2020.S01E02.UHD.mkv")
    let subtitles = ["Show.S01E02.pl.srt", "Show.2020.S01E02.UHD.eng.srt", "Show.2020.S01E02.UHD.mkv.de.srt", "Show.2020.S01E02.fr.srt",
                     "Show.S01E03.pl.srt", "Show.2020.S01E03E04.pl.srt", "Other.pl.srt"]
    for file in subtitles { try Data().write(to: folder.appendingPathComponent(file)) }
    try expect(Set(try Subtitles.discover(beside: series).map { $0.source.lastPathComponent }) == Set(subtitles.prefix(4)), "adjacent SRT discovery accepts clean title with or without the year, input stem and complete input filename without duplicates")
    let sequels = root.appendingPathComponent("naming-years")
    try FileManager.default.createDirectory(at: sequels, withIntermediateDirectories: true)
    for file in ["Avatar.2009.pl.srt", "Avatar.en.srt", "Avatar.The.Way.of.Water.2022.pl.srt"] { try Data().write(to: sequels.appendingPathComponent(file)) }
    try expect(Set(try Subtitles.discover(beside: sequels.appendingPathComponent("Avatar.2009.2160p.mkv")).map { $0.source.lastPathComponent })
               == ["Avatar.2009.pl.srt", "Avatar.en.srt"], "A film does not take a sequel's subtitles from the same folder")
    let yearless = root.appendingPathComponent("naming-yearless")
    try FileManager.default.createDirectory(at: yearless, withIntermediateDirectories: true)
    let names = ["Dune.mkv", "Dune.Remastered.2021.2160p.mkv", "Dune.en.srt", "Dune Part Two.en.srt"]
    for file in names { try Data().write(to: yearless.appendingPathComponent(file)) }
    func found(_ film: String) throws -> Set<String> { Set(try Subtitles.discover(beside: yearless.appendingPathComponent(film)).map { $0.source.lastPathComponent }) }
    try expect(try found("Dune.mkv") == ["Dune.en.srt", "Dune Part Two.en.srt"], "Without the other film, its subtitles remain available")
    for file in ["Dune Part Two.mkv", "Dune.2021.mkv"] { try Data().write(to: yearless.appendingPathComponent(file)) }
    try expect(try found("Dune.mkv") == ["Dune.en.srt"] && found("Dune.2021.mkv") == ["Dune.en.srt"] && found("Dune Part Two.mkv") == ["Dune Part Two.en.srt"],
               "Subtitles belong to the film with the longest matching title, while versions of one film share them")
    let alias = root.appendingPathComponent("naming-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
    let originalSubtitle = folder.appendingPathComponent(subtitles[0])
    let aliasedSubtitle = alias.appendingPathComponent(subtitles[0])
    try expect(Subtitles.track(at: originalSubtitle).id == Subtitles.track(at: aliasedSubtitle).id,
               "The same external subtitle has one track identity through directory aliases")
    let discovered = Subtitles.discover(beside: series, among: [aliasedSubtitle, originalSubtitle])
    try expect(discovered.count == 1 && discovered[0].id == Subtitles.track(at: originalSubtitle).id && discovered[0].language == "pol",
               "Subtitle discovery deduplicates canonical identities and preserves filename language")
    let namedLink = folder.appendingPathComponent("Show.S01E02.eng.forced.srt")
    try FileManager.default.createSymbolicLink(at: namedLink, withDestinationURL: originalSubtitle)
    let namedTrack = Subtitles.track(at: namedLink)
    try expect(namedTrack.source == originalSubtitle.standardizedFileURL.resolvingSymlinksInPath()
               && namedTrack.language == "eng" && namedTrack.forced,
               "Explicit subtitle names still supply language and flags before resolving the source")
    let runner = ToolRunner()
    let intermediate: URL
    do {
        let workspace = try TaskWorkspace(input: mkv, kind: "naming", root: root, runner: runner, log: { _ in })
        intermediate = workspace.artifact("RPU", settings: "first", extension: "bin")
        try workspace.stage("first", inputs: [mkv], outputs: [intermediate]) { try Data("RPU".utf8).write(to: $0[0]) }
    }
    let edited = try TaskWorkspace(input: intermediate, kind: "edit", root: root, runner: runner, log: { _ in }).artifact("RPU", settings: "second", extension: "bin")
    try expect(edited.lastPathComponent.hasPrefix("Film.2024.Release.mkv.RPU-") && !edited.lastPathComponent.contains(intermediate.lastPathComponent), "repeated edits preserve the original source prefix without accumulating suffixes")
    try expect(CheckFacts().evaluate(source: intermediate, options: CheckOptions()).first { $0.rule == .filename }?.status == .skipped, "Check does not demand clean names from derived RPU")
    print("✓ Source filenames in derived outputs, clean final containers, subtitle discovery and nested temporary artifacts passed.")
}

func checkAudioNames() throws {
    for (format, channels, layout, expected) in [
        ("DTS-UHD", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X IMAX 7.1"),
        ("DTS XLL X IMAX", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X IMAX 7.1"),
        ("DTS XLL X", 8, "L R C LFE Ls Rs Lb Rb", "DTS:X 7.1"),
        ("DTS XLL", 6, "L R C LFE Ls Rs", "DTS-HD MA 5.1"),
        ("DTS ES XLL", 7, "L R C LFE Ls Rs Cb", "DTS-HD MA 6.1"),
        ("DTS ES", 7, "L R C LFE Ls Rs Cb", "DTS-ES 6.1"),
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
}

func checkMovieNames() throws {
    for (source, title) in [("Blade.Runner.2049.2017.2160p.mkv", "Blade Runner 2049"), ("1917.2019.2160p.mkv", "1917"), ("Series.S01E02.2160p.mkv", "Series S01E02"), ("The.100.2014.S01E02.2160p.mkv", "The 100 S01E02")] {
        try expect(MediaName(URL(fileURLWithPath: "/" + source)).title == title, "clean title for \(source)")
    }
    try expect(MediaName(URL(fileURLWithPath: "/Series.S01E02.2160p.mkv")).episode == "S01E02", "episode folder token")
    for (source, episode) in [("Show.2019.s01e01e02.1080p.mkv", "S01E01E02"), ("Show.2019.S01E03-E04.1080p.mkv", "S01E03-E04")] {
        let name = MediaName(URL(fileURLWithPath: "/" + source))
        try expect(name.episode == episode && name.title == "Show " + episode, "Joined episodes keep every number: \(name.title)")
    }
    for (file, title) in [("Blade.Runner.2049.2160p", "Blade Runner"), ("Dune.2021.2160p", "Dune"),
                          ("Blade Runner 2049", "Blade Runner 2049"), ("Wonder Woman 1984", "Wonder Woman 1984")] {
        try expect(MediaName(URL(fileURLWithPath: "/\(file).mkv")).title == title, "title of \(file)")
    }
}

func checkSubtitleNames() throws {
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
    for name in ["Film.pol.forced.srt", "Film.pol.forced.default.srt", "Film-FORCED.pl.srt", "Film.FORCED.pol.srt"] {
        let track = Subtitles.track(at: URL(fileURLWithPath: "/" + name))
        try expect(track.language == "pol" && track.forced, "language and forced are independent: \(name)")
    }
    for (name, language, sdh) in [("Film.en.hi.srt", "eng", true), ("Film.en.sdh.srt", "eng", true), ("Film.en.cc.srt", "eng", true), ("Film.en.srt", "eng", false), ("Film.hi.srt", "hin", false)] {
        let track = Subtitles.track(at: URL(fileURLWithPath: "/" + name))
        try expect(track.language == language && track.hearingImpaired == sdh, "HI beside a language means hearing impaired: \(name) \(track.language)")
    }
    try expect(!Subtitles.track(at: URL(fileURLWithPath: "/Forced.Notice.pol.srt")).forced, "forced in the movie title is not a suffix flag")
    // The language, flags and release name must survive the "Edited" copy.
    for (source, stem, language) in [
        ("The Devil Wears Prada 2.pl.srt", "The Devil Wears Prada 2.Edited.pl", "pol"),
        ("Film.srt", "Film.Edited", "und"), ("Film.DV.srt", "Film.DV.Edited", "und"), ("Film.1080p.srt", "Film.1080p.Edited", "und"),
        ("Film.POL.forced.srt", "Film.Edited.POL.forced", "pol"), ("Film.forced.pl.srt", "Film.Edited.forced.pl", "pol"),
        ("Film.pt-BR.sdh.srt", "Film.Edited.pt-BR.sdh", "por"), ("Film.en.sdh.track-2.srt", "Film.Edited.en.sdh.track-2", "eng"),
        ("Film.hi.srt", "Film.Edited.hi", "hin"), ("Film.en.hi.srt", "Film.Edited.en.hi", "eng"), ("Film.vi.forced.srt", "Film.Edited.vi.forced", "vie"),
        ("Film-pl.srt", "Film.Edited-pl", "pol"), ("Film_pl.srt", "Film.Edited_pl", "pol"), ("Film forced-pl.srt", "Film.Edited forced-pl", "pol"),
        ("Film.DV-pl.srt", "Film.DV.Edited-pl", "pol"), ("Film.HI-pl.srt", "Film.Edited.HI-pl", "pol"), ("Film.pl-en.srt", "Film.pl.Edited-en", "eng"),
        ("Film.SD-pl.srt", "Film.SD.Edited-pl", "pol"), ("Film.sd-PL.srt", "Film.Edited.sd-PL", "snd"), ("Film.SD-Latn-PL.srt", "Film.Edited.SD-Latn-PL", "snd"),
        ("Film.es-419.srt", "Film.Edited.es-419", "spa"), ("Film.zh-Hant-TW.srt", "Film.Edited.zh-Hant-TW", "zho")
    ] {
        let input = URL(fileURLWithPath: "/" + source), edited = Subtitles.editedFilenameStem(for: input)
        let before = Subtitles.track(at: input), after = Subtitles.track(at: URL(fileURLWithPath: "/" + edited + ".srt"))
        try expect(edited == stem, "Edited subtitle save stem for \(source): \(edited)")
        try expect(before.language == language && after.language == language && before.forced == after.forced && before.hearingImpaired == after.hearingImpaired,
                   "Subtitle language and flags survive an Edited save for \(source): \(before.language)")
    }
    try expect(Language.filenameCode("../../outside") == "und", "invalid language metadata cannot become an output path")

    for (code, expected) in [("pol", "pl"), ("eng", "en"), ("ger", "de"), ("fre", "fr"), ("cze", "cs"), ("dut", "nl"), ("chi", "zh"), ("ukr", "uk"), ("pl", "pl"), ("und", "und"), ("fil", "fil"), ("no", "no"), ("nob", "nb"), ("jp", "ja"), ("esp", "es")] {
        try expect(Language.filenameCode(code) == expected, "sidecar language code: \(code)")
    }
}
