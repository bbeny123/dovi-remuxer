import Foundation
@testable import DoviRemuxerCore

func checkDiskSpace() throws {
    let local = FileManager.default.temporaryDirectory
    let missingSubdirectory = local.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let offline = URL(fileURLWithPath: "/Volumes", isDirectory: true).appendingPathComponent(UUID().uuidString + "/Exports")
    try expect(try DiskCapacity.read(missingSubdirectory).volume == DiskCapacity.read(local).volume,
               "A new output subdirectory uses the capacity of its existing parent")
    try expect((try? DiskCapacity.read(offline)) == nil, "An offline volume never borrows the system disk capacity")

    let temp = URL(fileURLWithPath: "/disk/temp"), output = URL(fileURLWithPath: "/disk/output")
    let gb: Int64 = 1_000_000_000
    let capacity = DiskCapacity(volume: "shared", available: 140 * gb)
    let files = [DiskAllocation("Raw", directory: temp, bytes: Double(55 * gb), start: 0, end: 2),
                 DiskAllocation("Hybrid", directory: temp, bytes: Double(55 * gb), start: 1, end: 3),
                 DiskAllocation("Final", directory: output, bytes: Double(60 * gb), start: 2)]
    let shared = DiskSpace.reports(files, capacities: [temp: capacity, output: capacity])
    try expect(shared[temp]?.demand == Double(115 * gb), "disk peak releases raw before final, instead of summing every write")
    try expect(shared[output]?.demand == Double(115 * gb), "destinations on one volume share the peak")
    let restricted = DiskSpace.reports(files, capacities: [temp: capacity, output: DiskCapacity(volume: capacity.volume, available: 80 * gb)])
    try expect(restricted[temp]?.severity == DiskSpaceReport.Severity.none && restricted[output]?.severity == .error,
               "a shared peak still uses the available space reported for each destination")
    let distinct = DiskSpace.reports(files, capacities: [temp: capacity, output: DiskCapacity(volume: "other", available: 80 * gb)])
    try expect(distinct[temp]?.demand == Double(110 * gb) && distinct[output]?.demand == Double(60 * gb), "separate volumes have separate peaks")
    let next = DiskAllocation("Final 2", directory: output, bytes: Double(60 * gb), start: 10)
    let batch = DiskSpace.reports(files + [next], capacities: [temp: capacity, output: capacity])
    try expect(batch[output]?.demand == Double(120 * gb), "batch retains outputs of earlier jobs")
    let reused = DiskSpace.reports([files[2]], capacities: [output: DiskCapacity(volume: "shared", available: 59 * gb)])
    try expect(reused[output]?.demand == Double(60 * gb) && reused[output]?.severity == .error, "existing checkpoints add no allocation; a new copy can exceed the free space")
    let nearlyFull = DiskSpace.reports([files[2]], capacities: [output: DiskCapacity(volume: "shared", available: 74 * gb)])
    let roomy = DiskSpace.reports([files[2]], capacities: [output: DiskCapacity(volume: "shared", available: 75 * gb)])
    try expect(nearlyFull[output]?.severity == .warning && roomy[output]?.severity == DiskSpaceReport.Severity.none, "less than 15 GB left is a warning")
    let outputFull = DiskCapacity(volume: "output", available: 59 * gb)
    let outputOnly = DiskSpace.reports([files[2]], capacities: [temp: capacity, output: outputFull])
    try expect(outputOnly[temp] == nil && outputOnly[output]?.severity == .error, "a volume without additional allocations has no report, even when another volume is full")
    let sharedFull = DiskSpace.reports([files[2]], capacities: [temp: outputFull, output: outputFull])
    try expect(sharedFull[temp]?.severity == .error && sharedFull[output]?.severity == .error, "paths on the same full volume share its warning, even without Temp allocations")
    let source = URL(fileURLWithPath: "/disk/Input.hevc")
    var configuration = Configuration(); configuration.tempDirectory = temp.path
    var hybridOptions = HybridOptions(input: source, configuration: configuration)
    hybridOptions.output = .hevc; hybridOptions.remux.outputDirectory = output
    var video = Track(source: source, index: 0, kind: .video, codec: "hevc")
    video.dvProfile = 7
    let raw = try HybridPlan(base: source, asset: MediaAsset(url: source, tracks: [video]), options: hybridOptions)
    try expect(try raw.diskAllocations().contains { $0.name == "Base HEVC" },
               "Raw Profile 7 reserves a separate Base HEVC while EL removal is unresolved")
    try expect(try raw.diskAllocations(losesEL: true).contains { $0.name == "Base HEVC" },
               "Confirmed EL removal allocates Base HEVC even for a raw input")
    try expect(try !raw.diskAllocations(losesEL: false).contains { $0.name == "Base HEVC" },
               "A prepared result that preserves EL reuses the raw input directly")
    for kind in [WorkingFileKind.baseHEVC, .hybridHEVC, .muxMKV] {
        try expect(try !raw.diskAllocations(reused: [kind], losesEL: true).contains { $0.name == "Base HEVC" },
                   "Reusable downstream video avoids another Base HEVC allocation")
    }
    video.dvProfile = 8
    let singleLayer = try HybridPlan(base: source, asset: MediaAsset(url: source, tracks: [video]), options: hybridOptions)
    try expect(try !singleLayer.diskAllocations().contains { $0.name == "Base HEVC" },
               "Known single-layer raw HEVC requires no Base HEVC copy")
    var options = GenerateOptions(input: source, configuration: configuration)
    options.remux.outputDirectory = output; options.remux.createSubfolder = false
    for kind in [WorkingFileKind.hybridHEVC, .muxMKV] {
        options.output = .rpu
        let rpu = try GeneratePlan(source: source, options: options).diskAllocations(reused: [kind])
        try expect(rpu.contains { $0.name == "ProRes" }, "RPU output cannot reuse a video checkpoint instead of analysis")
        options.output = .hevc
        let video = try GeneratePlan(source: source, options: options).diskAllocations(reused: [kind])
        try expect(!video.contains { $0.name == "ProRes" }, "Video output can resume downstream without rendering ProRes")
    }
    options.output = .rpu
    try expect(try GeneratePlan(source: source, options: options).diskAllocations(reused: [.prores]).isEmpty,
               "confirmed automatic ProRes reuse needs no new MOV allocation")
    options.newProResID = UUID()
    try expect(try GeneratePlan(source: source, options: options).diskAllocations(reused: [.prores]).contains { $0.name == "ProRes" },
               "an explicit new render retains its allocation despite an existing ProRes")
    options.newProResID = nil
    let unknown = try GeneratePlan(source: source, options: options)
    let fel = try unknown.diskAllocations(renderingFEL: true)
    try expect(fel.contains { $0.name == "BL + EL" },
               "confirmed FEL reconstruction allocates both layers even without a lightweight video profile")
    try expect(try !unknown.diskAllocations(reused: [.felLayers], renderingFEL: true).contains { $0.name == "BL + EL" },
               "an existing FEL pair needs no new layer allocation")
    video.dvProfile = 7
    func names(_ layer: String?, reused: Set<WorkingFileKind> = [], prores: Bool = true) throws -> Set<String> {
        video.enhancementLayer = layer
        var options = options; options.output = .hevc; options.reconstructFEL = prores
        return try Set(GeneratePlan(source: source, asset: MediaAsset(url: source, tracks: [video]), options: options).diskAllocations(reused: reused).map(\.name))
    }
    try expect(try names("FEL").isSuperset(of: ["BL + EL"]) && !names("FEL").contains("Base HEVC"), "Extracted FEL layers already provide the BL")
    try expect(try names("MEL").contains("Base HEVC") && !names("MEL").contains("BL + EL"), "Known MEL needs no layers for reconstruction")
    for (reused, reconstructs) in [(Set([WorkingFileKind.felLayers, .generatedRPU]), true), ([.felLayers, .prores], true), ([.felLayers], false)] {
        try expect(try !names("FEL", reused: reused, prores: reconstructs).contains("Base HEVC"), "Saved layers replace Base HEVC with \(reused)")
    }
    try expect(try names("FEL", reused: [.felLayers, .finalRPU]).contains("Base HEVC"), "Resuming from the final RPU copies Base again")
    options.reconstructFEL = false
    try expect(try !GeneratePlan(source: source, options: options).diskAllocations(renderingFEL: true).contains { $0.name == "BL + EL" },
               "BL-only rendering never allocates an FEL pair")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remux-disk-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = folder.appendingPathComponent("container/Input.mkv"), replacement = folder.appendingPathComponent("video/Replacement.hevc")
    for file in [original, replacement] { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
    try Data(repeating: 0, count: 500).write(to: original)
    try Data(repeating: 0, count: 1000).write(to: replacement)
    var exportOptions = ExportOptions(configuration: configuration)
    exportOptions.kinds = [.hevc]; exportOptions.layers = Set(HEVCLayer.allCases)
    exportOptions.outputDirectory = output; exportOptions.createSubfolder = false
    var layered = Track(source: original, index: 0, kind: .video, codec: "hevc")
    layered.dvProfile = 7
    let export = try ExportPlan(input: original, asset: MediaAsset(url: original, tracks: [layered]), options: exportOptions)
    func exportBytes(reusing reused: Set<URL>) -> Double {
        export.diskAllocations(reusing: reused).map(\.bytes).reduce(0, +)
    }
    let fullHEVC = export.items.first { $0.layer == .combined }!.output
    let baseHEVC = export.items.first { $0.layer == .base }!.output
    try expect(exportBytes(reusing: []) == 1000 && exportBytes(reusing: [fullHEVC]) == 500,
               "Export estimates a BL and EL pair once, separately from Full HEVC")
    try expect(exportBytes(reusing: [fullHEVC, baseHEVC]) == 500 && exportBytes(reusing: Set(export.outputs)) == 0,
               "Export still budgets for an individual missing layer and excludes completed files")

    let dualTrackSource = folder.appendingPathComponent("Dual track.mp4")
    try Data(repeating: 0, count: 1000).write(to: dualTrackSource)
    var baseLayer = Track(source: dualTrackSource, index: 2, kind: .video, codec: "hevc")
    baseLayer.dvProfile = 7; baseLayer.dualTrackDV7 = DualTrackDV7(base: 2, enhancement: 0)
    var dualTrackAsset = MediaAsset(url: dualTrackSource, tracks: [baseLayer])
    for (layerSizes, videoBytes) in [([2: 500.0, 0: 200.0], 700.0), ([2: 500.0], 1000.0)] {
        dualTrackAsset.dualTrackLayerSizes = layerSizes
        let dualTrackRequest = BatchRules(configuration: configuration).request(for: dualTrackAsset, subtitles: [])
        let allocations = try dualTrackRequest.plan().diskAllocations()
        try expect(allocations.dropLast().map(\.bytes) == [videoBytes, videoBytes]
                   && allocations.last?.bytes == 1010,
                   "Dual-track Remux uses the sum of both layer sizes for each intermediate, or the container size if one layer size is unknown")
    }

    var cachedOptions = hybridOptions
    cachedOptions.remux.outputDirectory = folder; cachedOptions.remux.createSubfolder = false
    let cachedPlan = try HybridPlan(base: source, options: cachedOptions)
    let copied = try cachedPlan.diskAllocations(reused: [.hybridHEVC], cachedVideo: FileStamp(replacement))
    try expect(copied.count == 1 && copied[0].bytes == 1000,
               "A reusable video candidate reserves an estimated copy until readability is checked")
    let finalHEVC = try cachedPlan.outputURL()
    try Data(repeating: 0, count: 2000).write(to: finalHEVC)
    let finalStamp = try FileStamp(finalHEVC)
    try expect(try cachedPlan.diskAllocations(reused: [.hybridHEVC], cachedVideo: finalStamp).isEmpty,
               "Raw HEVC already at the destination needs no additional allocation")
    let mux = folder.appendingPathComponent("ready.mkv")
    try Data(repeating: 0, count: 3000).write(to: mux)
    let demuxed = try cachedPlan.diskAllocations(reused: [.muxMKV, .hybridHEVC], cachedVideo: FileStamp(mux))
    try expect(demuxed.count == 1 && demuxed[0].bytes == 3000,
               "Mux-first recovery estimates a demux even when raw HEVC is already at the destination")
    var cachedGenerate = GenerateOptions(input: source, configuration: configuration)
    cachedGenerate.output = .hevc; cachedGenerate.remux = cachedOptions.remux
    let generatedPlan = try GeneratePlan(source: source, options: cachedGenerate)
    let generatedHEVC = try generatedPlan.outputURL()
    try Data(repeating: 0, count: 4000).write(to: generatedHEVC)
    try expect(try generatedPlan.diskAllocations(reused: [.hybridHEVC], cachedVideo: FileStamp(generatedHEVC)).isEmpty,
               "Generate shares same-destination video recovery without reserving ProRes or an HEVC copy")
    var selected = Track(source: replacement, index: 0, kind: .video, codec: "hevc")
    selected.dvProfile = 8; selected.selected = true
    let container = MediaAsset(url: original, tracks: [], duration: 3600)
    let added = MediaAsset(url: replacement, tracks: [selected], duration: 120)
    var remux = RemuxOptions(input: original, configuration: configuration)
    remux.format = .mp4; remux.outputDirectory = output; remux.createSubfolder = false; remux.sampleSeconds = 20
    remux.workingFiles.muxMKV.location = .source
    remux.workingFiles.baseHEVC.location = .source
    remux.workingFiles.hybridHEVC.location = .source
    for known in [false, true] {
        for fix in [false, true] {
            remux.rpu.enabled = fix; remux.rpu.firstCut = true
            let plan = try RemuxRequest(asset: container, tracks: [selected], options: remux, additionalAssets: known ? [added] : []).plan()
            let intermediate = try plan.diskAllocations().filter { $0.name != "Final output" }
            try expect(intermediate.count == (fix ? 3 : 1) && intermediate.allSatisfy {
                $0.directory.path == replacement.deletingLastPathComponent().path && $0.bytes == (known ? 250 : 1000)
            }, "Remux sizes and places every intermediate from the selected external video, without borrowing container duration")
        }
    }
    print("✓ Shared-volume disk peaks, stage cleanup, retained batch outputs and severity passed.")
}
