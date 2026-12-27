import Foundation
import DoviRemuxerCore

func checkTopsubsSymlinks(_ root: URL, source: URL, asset: MediaAsset?, tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("topsubs-symlink-\(asset == nil)")
    let target = folder.appendingPathComponent("target"), alias = folder.appendingPathComponent("output")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
    var options = ExportOptions(configuration: config)
    options.outputDirectory = alias; options.kinds = [.topsubs]; options.maximumY = 600; options.topsubsLanguages.all = true; options.topsubsOutput = .imagesAndSUP
    let files = try ExportPlan(input: source, asset: asset, options: options)
        .task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, { _ in })
    let index = try TopsubsIndex.read(files.last!.deletingLastPathComponent())
    try expect(try index.images.map(\.milliseconds) == [1000] && FileStamp(files[0]).size > 0,
               "A symlinked output folder supports standalone and embedded SUP")
}
