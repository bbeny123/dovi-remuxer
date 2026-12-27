import Foundation
import DoviRemuxerCore

func checkExportDefaults() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-defaults-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("config.json")
    var config = Configuration()
    config.export.kinds = Set(ExportKind.allCases); config.export.layers = Set(HEVCLayer.allCases)
    config.export.audioAllLanguages = true; config.export.srtAllLanguages = true; config.export.pgsAllLanguages = true
    config.export.audioLanguages = ["jpn"]; config.export.srtLanguages = ["deu"]; config.export.pgsLanguages = ["fra"]
    config.export.topsubsOutput = .sup; config.export.maximumY = 250; config.export.automaticPictures = false; config.export.pictureTimes = "1, 33%, 00:00:02.5"
    config.export.toneMap = .hable; config.export.fps = "25"; config.storage.outputDirectory = root.appendingPathComponent("output").path
    config.createSubfolder = true
    try config.save(to: file)
    let loaded = try Configuration.load(from: file), options = ExportOptions(configuration: loaded)
    try expect(loaded.export == config.export, "Every Export startup default survives JSON save/load")
    try expect(options.kinds == Set(ExportKind.allCases) && options.layers == Set(HEVCLayer.allCases)
               && options.audioLanguages.all && options.srtLanguages.all && options.topsubsLanguages.all
               && options.audioLanguages.languages == ["jpn"] && options.srtLanguages.languages == ["deu"] && options.topsubsLanguages.languages == ["fra"]
               && options.topsubsOutput == .sup && options.maximumY == 250 && options.toneMap == .hable && options.fps == "25"
               && options.outputDirectory?.path == config.storage.outputDirectory && options.createSubfolder && options.sampleSeconds == nil,
               "Export initializes configured types, layers, filters, PNG, FPS and output without Sample")
    try #"{"export":{"kinds":[],"srt_all_languages":true}}"#.write(to: file, atomically: true, encoding: .utf8)
    let partial = try Configuration.load(from: file)
    try expect(partial.export.kinds.isEmpty && partial.export.srtAllLanguages && !partial.export.pgsAllLanguages
               && partial.export.layers == [.combined] && partial.export.automaticPictures && partial.export.maximumY == 600 && partial.export.topsubsOutput == .images,
               "Omitted Export fields use their defaults and an explicitly empty type selection stays empty")
    try #"{"export":{"kinds":["HEVC"],"layers":[]}}"#.write(to: file, atomically: true, encoding: .utf8)
    try expect(try Configuration.load(from: file).export.layers.isEmpty, "An empty HEVC variant selection is a valid saved default")
    for fields in [#""maximum_y":-1"#, #""kinds":["invalid"]"#, #""fps":"0""#,
                   #""automatic_pictures":false,"picture_times":"""#, #""automatic_pictures":false,"picture_times":"-1""#] {
        try #"{"export":{\#(fields)}}"#.write(to: file, atomically: true, encoding: .utf8)
        do { _ = try Configuration.load(from: file); throw NSError(domain: "Invalid Export defaults accepted", code: 1) }
        catch is DoviRemuxerError { }
        catch is DecodingError { }
    }
    try config.save(to: file)
    let saved = try Data(contentsOf: file)
    config.export.maximumY = -1; config.export.topsubsOutput = .images
    do { try config.save(to: file); throw NSError(domain: "Invalid Export defaults saved", code: 1) }
    catch is DoviRemuxerError { }
    try expect(try Data(contentsOf: file) == saved, "Invalid Export defaults cannot replace the saved configuration")
    let parsed = try PictureTime.parse("12, 33%, 00:00:40")
    try expect(parsed == [.seconds(12), .percent(33), .seconds(40)], "PNG times accept mixed timestamps and whole percentages")
    for invalid in ["33.5%", "100%", "-1%", "%", "NaN", ""] {
        do { _ = try PictureTime.parse(invalid); throw NSError(domain: "Invalid PNG time accepted", code: 1) }
        catch is DoviRemuxerError { }
    }
    let input = root.appendingPathComponent("Movie.mkv")
    var video = Track(source: input, index: 0, kind: .video, codec: "hevc")
    video.frameRate = "24000/1001"
    var asset = MediaAsset(url: input, tracks: [video]); asset.duration = 300
    var pictureOptions = ExportOptions(configuration: Configuration())
    pictureOptions.kinds = [.png]; pictureOptions.pictureTimes = parsed
    let first = try ExportPlan(input: input, asset: asset, options: pictureOptions)
    try expect(first.items.compactMap(\.seconds) == [12, 40, 99], "Percentages use each source's full duration")
    asset.duration = 600
    try expect(try ExportPlan(input: input, asset: asset, options: pictureOptions).items.compactMap(\.seconds) == [12, 40, 198], "The same percentage resolves independently for another duration")
    asset.duration = nil
    let unknown = try ExportPlan(input: input, asset: asset, options: pictureOptions)
    try expect(unknown.items.compactMap(\.seconds) == [12, 40] && unknown.warnings.count == 1, "Missing duration skips percentages with one warning while preserving absolute PNG times")
    pictureOptions.kinds = [.png, .hevc]; pictureOptions.layers = []
    try expect(try ExportPlan(input: input, asset: asset, options: pictureOptions).items.count == 2, "No HEVC variants leaves PNG exports intact")
    pictureOptions.kinds = [.rpu]
    for invalid in [-1.0, 0, .nan, .infinity, 10_000_000_000] {
        pictureOptions.sampleSeconds = invalid
        do { try pictureOptions.validate(); throw NSError(domain: "Invalid Export Sample accepted", code: 1) }
        catch let error as DoviRemuxerError {
            try expect(error.localizedDescription == "Sample duration must be a positive number of seconds.",
                       "Invalid Export Sample identifies the field using the same message as Remux")
        }
    }
    pictureOptions.sampleSeconds = 23
    try pictureOptions.validate()
    print("✓ Export defaults: types, layers, filters, PNG, FPS, output, JSON and validation without Sample.")
}
