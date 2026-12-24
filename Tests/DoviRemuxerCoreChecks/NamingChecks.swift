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
    let subtitles = ["Show.S01E02.pl.srt", "Show.2020.S01E02.UHD.eng.srt", "Show.2020.S01E02.UHD.mkv.de.srt", "Show.S01E03.pl.srt", "Other.pl.srt"]
    for file in subtitles { try Data().write(to: folder.appendingPathComponent(file)) }
    try expect(Set(try Subtitles.discover(beside: series).map { $0.source.lastPathComponent }) == Set(subtitles.prefix(3)), "adjacent SRT discovery accepts clean title, input stem and complete input filename without duplicates")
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
