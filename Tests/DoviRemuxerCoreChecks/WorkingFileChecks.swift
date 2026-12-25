import Foundation
import DoviRemuxerCore

func checkWorkingFiles(_ root: URL) throws {
    try checkDiskSpace()
    let settings = root.appendingPathComponent("working-files.json")
    try #"{"working_files":{"prores":{"location":"Beside source"}}}"#.write(to: settings, atomically: true, encoding: .utf8)
    let decoded = try Configuration.load(from: settings).workingFiles
    try expect(decoded.prores.location == .source && decoded.baseHEVC.location == .temp, "partial working defaults preserve unspecified roles")
    let input = root.appendingPathComponent("Movie.mkv"), output = root.appendingPathComponent("outputs"), custom = root.appendingPathComponent("custom")
    try Data("source".utf8).write(to: input)
    try checkWorkingRecipes(source: input, root: root)
    try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
    var paths = WorkingFiles(); paths.baseHEVC = .init(location: .custom, customDirectory: custom.path)
    let store = try WorkingFileStore(source: input, output: output, temp: root, options: paths)
    let file = try store.path(.baseHEVC, recipe: FileStamp.hash("recipe"))
    try expect(file.deletingLastPathComponent().path == custom.path && file.lastPathComponent.hasPrefix("Movie.mkv.Base-"), "working directory overrides retain the entire input filename")
    try Data("video".utf8).write(to: file)
    let unknown = try store.candidates(.baseHEVC, recipe: FileStamp.hash("recipe"))
    try expect(unknown.count == 1 && !unknown[0].verified && !unknown[0].owned, "matching files without provenance are visible but borrowed and unverified")
    try expect((try? AppDataStorage.directory(source: input, kind: "working-files", recovery: true, create: false)) == nil,
               "looking for working files does not create unused recovery records")
    try store.remember(.baseHEVC, recipe: FileStamp.hash("recipe"), files: [file], owned: false)
    let records = try AppDataStorage.directory(source: input, kind: "working-files", recovery: true, create: false)
    let usage = records.deletingLastPathComponent().appendingPathComponent(".last-used")
    let oldUse = Date(timeIntervalSince1970: 1_600_000_000)
    try FileManager.default.setAttributes([.modificationDate: oldUse], ofItemAtPath: usage.path)
    let accepted = try store.candidates(.baseHEVC, recipe: FileStamp.hash("recipe"))
    try expect(accepted.count == 1 && accepted[0].verified && !accepted[0].owned, "Run acceptance records provenance without acquiring deletion rights")
    try expect(try usage.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == oldUse,
               "working-file lookup leaves unused recovery records eligible for expiry")
    try expect(try store.candidates(.baseHEVC, recipe: FileStamp.hash("different recipe")).isEmpty, "known incompatible settings never become an unverified candidate")
    try Data("changed video".utf8).write(to: file)
    do {
        try store.remember(.baseHEVC, recipe: FileStamp.hash("recipe"), files: accepted[0].files, owned: false)
        throw NSError(domain: "Replacement accepted with old metadata", code: 1)
    } catch is DoviRemuxerError { }
    try expect(try store.candidates(.baseHEVC, recipe: FileStamp.hash("recipe")).isEmpty, "changed recorded files are rejected")
    let layerRecipe = FileStamp.hash("layers")
    let layers = try ["BL", "EL"].map { try store.path(.felLayers, recipe: layerRecipe, component: $0) }
    try FileManager.default.createDirectory(at: layers[0].deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("BL".utf8).write(to: layers[0])
    try store.remember(.felLayers, recipe: layerRecipe, files: [layers[0]], owned: false)
    try expect(try store.candidates(.felLayers, recipe: layerRecipe).isEmpty, "FEL rendering requires a complete BL/EL pair")
    try Data("EL".utf8).write(to: layers[1])
    try expect(try store.candidates(.felLayers, recipe: layerRecipe).first?.files.count == 2, "BL/EL are discovered as a single paired destination")
    try store.remember(.baseHEVC, recipe: layerRecipe, files: [layers[0]], owned: false)
    try FileManager.default.removeItem(at: layers[1])
    var relocated = paths; relocated.felLayers.location = .source
    let moved = try WorkingFileStore(source: input, output: output, temp: root, options: relocated)
    try expect(try moved.candidates(.baseHEVC, recipe: layerRecipe).first?.url == layers[0], "the surviving BL remains discoverable after EL cleanup and a destination change")
    let edits = Dictionary(uniqueKeysWithValues: (0..<10_000).map { (String($0), 0) })
    let variableL5 = try L5Configuration(data: JSONSerialization.data(withJSONObject: [
        "presets": [["id": 0, "top": 0, "bottom": 0, "left": 0, "right": 0]], "edits": edits
    ]))
    let l5Recipe = FileStamp.hash("large L5")
    try store.remember(.generatedRPU, recipe: l5Recipe, files: [file], owned: false, metadata: .init(l5: variableL5))
    try store.remember(.finalRPU, recipe: l5Recipe, files: [file], owned: false, metadata: .init(l5: variableL5))
    let preview = try store.candidates(.generatedRPU, recipe: l5Recipe, loadL5: false).first
    try expect(preview?.verified == true && preview?.metadata.l5 == nil,
               "Working-file previews retain provenance without loading the variable L5 payload")
    try expect(try store.candidates(.generatedRPU, recipe: l5Recipe).first?.metadata.l5?.edits.count == edits.count,
               "Working-file recovery restores large variable L5 without embedding it in App data")
    let recordFiles = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: [.fileSizeKey])
    try expect(try recordFiles.allSatisfy { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 < 65_536 },
               "Large L5 payloads remain in Working directory while recovery records stay small")
    let payloads = try FileManager.default.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("L5-") }
    try expect(payloads.count == 1, "identical large L5 shared by two checkpoints is written once")
    for payload in payloads { try FileManager.default.removeItem(at: payload) }
    let withoutAnalysis = try store.candidates(.generatedRPU, recipe: l5Recipe).first
    try expect(withoutAnalysis?.verified == true && withoutAnalysis?.metadata.l5 == nil,
               "Removing Working analysis data preserves a valid generated RPU for metadata reconstruction")
    let runner = ToolRunner(), workspace = try TaskWorkspace(input: input, kind: "owned-working-files", root: root, runner: runner, log: { _ in })
    let owned = custom.appendingPathComponent("owned.hevc")
    try workspace.stage("owned", inputs: [input], outputs: [owned]) { try Data("owned video".utf8).write(to: $0[0]) }
    try workspace.removeTemporary(owned)
    try expect(!FileManager.default.fileExists(atPath: owned.path), "completed owned intermediates are removed even outside Temp")
    do { try workspace.removeTemporary(file); throw NSError(domain: "Borrowed working file removed", code: 1) } catch is DoviRemuxerError { }
    try expect(FileManager.default.fileExists(atPath: file.path), "borrowed files survive cleanup")
    let localBorrowed = workspace.folder.appendingPathComponent("borrowed.hevc")
    try Data("borrowed inside a job directory".utf8).write(to: localBorrowed)
    do { try workspace.removeTemporary(localBorrowed); throw NSError(domain: "Local borrowed file removed", code: 1) } catch is DoviRemuxerError { }
    let changed = custom.appendingPathComponent("changed.hevc")
    try workspace.stage("changed", inputs: [input], outputs: [changed]) { try Data("old".utf8).write(to: $0[0]) }
    try Data("replaced by user".utf8).write(to: changed)
    do { try workspace.removeTemporary(changed); throw NSError(domain: "Changed working file removed", code: 1) } catch is DoviRemuxerError { }
    for suffix in ["bin", "mov"] {
        let retained = custom.appendingPathComponent("retained." + suffix)
        try workspace.stage(suffix, inputs: [input], outputs: [retained]) { try Data("retained".utf8).write(to: $0[0]) }
        do { try workspace.removeTemporary(retained); throw NSError(domain: "Retained RPU/ProRes removed", code: 1) } catch is DoviRemuxerError { }
        try expect(FileManager.default.fileExists(atPath: retained.path), "RPU and ProRes are retained")
    }
    let results = try WorkingFileStore(source: input, output: output, temp: root, options: WorkingFiles())
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for (kind, name) in [(WorkingFileKind.generatedRPU, "Movie.mkv.Generated.bin"), (.hybridHEVC, "Movie.mkv.Hybrid.hevc")] {
        try Data("published result".utf8).write(to: output.appendingPathComponent(name))
        try expect(try results.candidates(kind, recipe: layerRecipe).isEmpty, "A published \(name) with unknown settings is not a working file")
    }
    let longInput = root.appendingPathComponent(String(repeating: "L", count: 246) + ".hevc")
    try Data("source".utf8).write(to: longInput)
    let longStore = try WorkingFileStore(source: longInput, output: output, temp: root, options: WorkingFiles())
    try FileManager.default.createDirectory(at: longStore.folder, withIntermediateDirectories: true)
    for kind in WorkingFileKind.allCases {
        let components: [String?] = kind == .felLayers ? ["BL", "EL"] : [nil]
        let files = try components.map { try longStore.path(kind, recipe: layerRecipe, component: $0) }
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("unverified working file".utf8).write(to: file)
        }
        let discovered = try longStore.candidates(kind, recipe: layerRecipe)
        try expect(discovered.count == 1 && discovered[0].files == files.map(FileStamp.init) && !discovered[0].owned && !discovered[0].verified,
                   "Long-name working files are discoverable without recovery records, including BL/EL pairs")
    }
    print("✓ Working file locations, provenance, Run acceptance and safe external cleanup passed.")
}
