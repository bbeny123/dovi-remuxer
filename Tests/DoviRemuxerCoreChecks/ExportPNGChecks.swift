import Foundation
import DoviRemuxerCore

func checkRawHEVCPictures(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    var options = ExportOptions(configuration: Configuration())
    options.tempDirectory = root; options.outputDirectory = root.appendingPathComponent("raw-pictures")
    options.kinds = [.png]; options.pictureTimes = [.seconds(0), .seconds(0.1)]; options.toneMap = .none
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    try expect(plan.items.compactMap(\.seconds) == [0] && plan.warnings.count == 1 && plan.commands(tools: tools).count == 1,
               "Raw HEVC previews only frame zero and warns about unsupported nonzero PNG times")
    let service = RPUService(tools: tools, temp: root)
    let files = try plan.task(tools: tools, service: service).run(runner) { _ in }
    let reference = root.appendingPathComponent("raw-reference.png")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", source.path,
        "-map", "0:v:0", "-map_metadata", "-1", "-map_chapters", "-1", "-frames:v", "1", "-compression_level", "3", "-update", "1", reference.path]), job: "PNG reference", stage: "fixture")
    try expect(files.count == 1 && Data(contentsOf: files[0]) == Data(contentsOf: reference),
               "Supported raw HEVC frame-zero PNG remains byte-identical to independent FFmpeg")

    options.pictureTimes = [.seconds(0.1)]
    let empty = try ExportPlan(input: source, asset: asset, options: options)
    try expect(empty.outputs.isEmpty && !empty.warnings.isEmpty,
               "Only unsupported raw HEVC PNG times produces an empty plan with an actionable warning")
    options.kinds = [.png, .hevc]
    let mixed = try ExportPlan(input: source, asset: asset, options: options)
    try expect(mixed.items.count == 1 && mixed.items[0].kind == .hevc && !mixed.warnings.isEmpty,
               "Unsupported PNG times do not suppress a valid HEVC export")
}

func checkHDRPNGCommands(_ root: URL, source: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    var options = ExportOptions(configuration: Configuration())
    options.tempDirectory = root; options.kinds = [.png]; options.pictureTimes = [.seconds(0)]; options.toneMap = .hable
    options.createSubfolder = false
    options.outputDirectory = root.appendingPathComponent("hdr-png-runtime")
    let service = RPUService(tools: tools, temp: root)
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let actual = try plan.task(tools: tools, service: service).run(runner, { _ in })[0]

    let directory = root.appendingPathComponent("hdr-png-preview")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    options.outputDirectory = directory
    let preview = try ExportPlan(input: source, asset: asset, options: options)
    let commands = try preview.resolvedCommands(tools: tools, runner: runner)
    try expect(commands.count == 1 && commands[0].contains("tonemap=hable"), "Copied HDR PNG commands include the selected tone mapping")
    _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c", commands[0]]), job: "PNG preview", stage: "Copy command")
    try expect(try Data(contentsOf: preview.outputs[0]) == Data(contentsOf: actual), "The copied PNG command renders the same pixels as Run")
}
