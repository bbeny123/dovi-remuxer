import Foundation
import DoviRemuxerCore

func checkRemuxDefaults() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("remux-defaults-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var config = Configuration()
    try expect(config.remux.srtLanguages.isEmpty && config.remux.pgsLanguages.isEmpty && config.subfolders && config.searchSubfoldersIfEmpty && config.copyExternalSRT,
               "Built-in language and scanning defaults are independent")
    config.tempDirectory = root.path
    config.remux.srtLanguages = ["eng"]; config.remux.pgsLanguages = ["pol"]
    config.export.audioLanguages = ["deu"]; config.export.srtLanguages = ["pol"]; config.export.pgsLanguages = ["jpn"]
    config.copyExternalSRT = false
    config.subfolders = true; config.searchSubfoldersIfEmpty = false; config.createSubfolder = true
    config.remux.format = .mp4; config.remux.autoSubtitles = false
    config.storage.outputDirectory = root.appendingPathComponent("output").path
    config.remux.keepChapters = false; config.remux.keepAttachments = false
    config.remux.audioAllLanguages = true; config.remux.srtAllLanguages = true; config.remux.pgsAllLanguages = true
    config.remux.rpu.enabled = true; config.remux.useDetectedL5 = true
    config.remux.rpu.fixL6 = false; config.remux.rpu.firstCut = false
    config.remux.rpu.edgeCuts = false; config.remux.rpu.saveRPU = false
    let file = root.appendingPathComponent("config.json")
    try config.save(to: file)
    let loaded = try Configuration.load(from: file), rules = BatchRules(configuration: loaded), export = ExportOptions(configuration: loaded)
    try expect(loaded.remux == config.remux && loaded.subfolders && !loaded.searchSubfoldersIfEmpty && loaded.createSubfolder && !loaded.copyExternalSRT && !rules.copyExternalSRT,
               "All Shared rule defaults and scan preferences survive JSON")
    try expect(rules.format == .mp4 && !rules.autoSubtitles && !rules.keepChapters && !rules.keepAttachments
               && rules.audioAllLanguages && rules.srtAllLanguages && rules.pgsAllLanguages
               && rules.rpu == config.remux.rpu && rules.useDetectedL5 && rules.sampleSeconds == nil
               && rules.outputDirectory?.path == config.storage.outputDirectory,
               "Batch rules initialize from saved defaults without Sample")
    try expect(export.audioLanguages.languages == ["deu"] && export.srtLanguages.languages == ["pol"] && export.topsubsLanguages.languages == ["jpn"]
               && !export.srtLanguages.all && !export.topsubsLanguages.all && export.createSubfolder,
               "Export uses its own language defaults independently of Remux lists and All switches")
    try expect(loaded.check.subtitleLanguages.isEmpty, "Check starts without a required subtitle language independently of Remux and Export")
    let input = root.appendingPathComponent("Movie.mkv")
    var video = Track(source: input, index: 0, kind: .video, codec: "hevc"); video.dvProfile = 8
    var text = Track(source: input, index: 1, kind: .subtitles, codec: "mov_text"); text.language = "eng"
    var pgs = Track(source: input, index: 2, kind: .subtitles, codec: "hdmv_pgs_subtitle"); pgs.language = "pol"
    var automatic = rules; automatic.format = .auto
    let asset = MediaAsset(url: input, tracks: [video, text, pgs])
    let request = automatic.request(for: asset, subtitles: [])
    try expect(request.chosen.map(\.index) == [0,1,2] && request.resolvedFormat == .mkv && request.options.rpu == config.remux.rpu,
               "Matching text and PGS tracks are both retained; PGS makes Auto use MKV")
    automatic.pgsLanguages = []; automatic.pgsAllLanguages = false
    try expect(automatic.request(for: asset, subtitles: []).resolvedFormat == .mp4, "Without selected PGS, DV8 text-only may use MP4")
    config.remux.useDetectedL5 = false; config.remux.rpu.l5 = .constant
    config.remux.rpu.area = ActiveArea(top: 100, bottom: 101, left: 2, right: 3)
    try config.save(to: file)
    try expect(try Configuration.load(from: file).remux == config.remux, "Constant L5 and its margins persist")
    try #"{"remux":{"keep_chapters":false,"rpu":{"enabled":true}}}"#.write(to: file, atomically: true, encoding: .utf8)
    let partial = try Configuration.load(from: file)
    try expect(!partial.remux.keepChapters && partial.remux.keepAttachments && partial.remux.rpu.enabled && partial.remux.rpu.fixL6
               && partial.remux.rpu.firstCut && partial.remux.rpu.edgeCuts && partial.remux.rpu.saveRPU,
               "Partial current configuration keeps defaults for omitted rule fields")
    for contents in [#"{"remux":{"format":"invalid"}}"#, #"{"remux":{"rpu":{"l5":"file"}}}"#,
                     #"{"remux":{"l5_detection":true,"rpu":{"l5":"constant"}}}"#] {
        try contents.write(to: file, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: file); throw NSError(domain: "Invalid Remux defaults accepted", code: 1) }
        catch is DoviRemuxerError { }
        catch is DecodingError { }
    }
    try checkPartialRPUDefaults(file)
    print("✓ Remux defaults: independent text/PGS rules, Auto container, JSON, partial defaults and per-source JSON boundary.")
}

private func checkPartialRPUDefaults(_ file: URL) throws {
    try """
    {
      "remux": {"rpu": {"area": {"top": 276}}},
      "hybrid": {"fix": {"area": {"left": 8}, "l6": {"max_content_light_level": 1500}}}
    }
    """.write(to: file, atomically: true, encoding: .utf8)
    let partial = try Configuration.load(from: file)
    try expect(partial.remux.rpu.area == ActiveArea(top: 276) && partial.hybrid.fix.area == ActiveArea(left: 8) && partial.hybrid.fix.l5Mode == .detection,
               "Partial Remux and Hybrid margin tables retain zero for omitted sides")
    let l6 = partial.hybrid.fix.l6
    try expect(l6.min_display_mastering_luminance == 1 && l6.max_display_mastering_luminance == 1000
               && l6.max_content_light_level == 1500 && l6.max_frame_average_light_level == 400,
               "A partial Hybrid L6 table overlays current field defaults")
    for contents in [#"{"remux":{"rpu":{"area":{"top":"bad"}}}}"#, #"{"hybrid":{"fix":{"area":{"left":false}}}}"#,
                     #"{"hybrid":{"fix":{"l6":{"max_content_light_level":"bad"}}}}"#,
                     #"{"remux":{"rpu":{"enabled":true,"l5":"constant","area":{"top":-1}}}}"#,
                     #"{"hybrid":{"fix":{"l6_mode":"Constant","l6":{"max_content_light_level":65536}}}}"#] {
        try contents.write(to: file, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: file); throw NSError(domain: "Malformed RPU defaults accepted", code: 1) }
        catch is DoviRemuxerError { }
        catch is DecodingError { }
    }
    let decoder = JSONDecoder()
    let nullParents = try decoder.decode(RPUFixOptions.self, from: Data(#"{"area":null,"l6":null}"#.utf8))
    try expect(nullParents.area == ActiveArea() && nullParents.l6.max_content_light_level == 1000,
               "Absent optional RPU tables keep defaults")
    for data in [Data(#"{"area":{"top":null}}"#.utf8), Data(#"{"l6":{"max_content_light_level":null}}"#.utf8)] {
        do { _ = try decoder.decode(RPUFixOptions.self, from: data); throw NSError(domain: "Null RPU field accepted", code: 1) }
        catch is DecodingError { }
    }
    do { _ = try decoder.decode(ActiveArea.self, from: Data(#"{"top":1}"#.utf8)); throw NSError(domain: "Incomplete external L5 accepted", code: 1) }
    catch is DecodingError { }
    do { _ = try decoder.decode(L6Metadata.self, from: Data(#"{"max_content_light_level":1000}"#.utf8)); throw NSError(domain: "Incomplete external L6 accepted", code: 1) }
    catch is DecodingError { }
}
