import Foundation
import Synchronization
import DoviRemuxerCore

private final class DirectoryRetarget: Sendable {
    let link: URL, target: URL
    let stage: String, level: LogLevel
    private let state = Mutex((attempted: false, error: String?.none))
    init(_ link: URL, target: URL, stage: String, level: LogLevel = .success) {
        self.link = link; self.target = target; self.stage = stage; self.level = level
    }
    var succeeded: Bool { state.withLock { $0.attempted && $0.error == nil } }
    func observe(_ event: LogEvent) {
        guard event.stage == stage, event.level == level,
              state.withLock({ value in if value.attempted { return false }; value.attempted = true; return true }) else { return }
        do {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        } catch { state.withLock { $0.error = error.localizedDescription } }
    }
}

func checkTopsubsSymlinks(_ root: URL, source: URL, asset: MediaAsset?, tools: Tools, runner: ToolRunner) throws {
    for retargetFolder in [false, true] {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("topsubs-symlink-\(asset == nil)-\(retargetFolder)")
        let target = folder.appendingPathComponent("target"), alias = folder.appendingPathComponent("output")
        let redirected = folder.appendingPathComponent("redirected")
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        try manager.createDirectory(at: redirected, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: target)
        var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
        var options = ExportOptions(configuration: config)
        options.outputDirectory = alias; options.kinds = [.topsubs]; options.maximumY = 600; options.topsubsLanguages.all = true
        let plan = try ExportPlan(input: source, asset: asset, options: options)
        // A valid empty SUP at the redirected path must not replace the selected subtitle data.
        try Data().write(to: redirected.appendingPathComponent(plan.items[0].output.lastPathComponent))
        let retarget = DirectoryRetarget(alias, target: redirected, stage: asset == nil ? "SUP" : "Tracks")
        var files: [URL] = [], rejected = false
        let log: LogSink = { if retargetFolder { retarget.observe($0) } }
        do { files = try plan.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL)).run(runner, log) }
        catch { rejected = true }
        if retargetFolder {
            let index = plan.items[0].output.deletingPathExtension().appendingPathComponent("Y-600").appendingPathComponent(TopsubsIndex.filename)
            try expect(retarget.succeeded && rejected && !manager.fileExists(atPath: index.path), "Retargeting a SUP destination cannot produce an unrelated SUP/index pair")
        } else {
            try expect(!rejected && !files.isEmpty, "Stable symlinked SUP export succeeds")
            let index = try TopsubsIndex.read(files.last!.deletingLastPathComponent())
            let savedSUP = try FileStamp(files[0])
            try expect(index.images.count == 1 && index.images[0].milliseconds == 1000 && savedSUP.size > 0,
                       "A stable symlinked output folder supports standalone and embedded SUP")
        }
    }
}

func checkPreparedRemuxSymlink(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default, folder = root.appendingPathComponent("prepared-remux-symlink")
    let target = folder.appendingPathComponent("target"), alias = folder.appendingPathComponent("working")
    let redirected = folder.appendingPathComponent("redirected")
    try manager.createDirectory(at: target, withIntermediateDirectories: true)
    try manager.createDirectory(at: redirected, withIntermediateDirectories: true)
    try manager.createSymbolicLink(at: alias, withDestinationURL: target)
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path
    var request = BatchRules(configuration: config).request(for: asset, subtitles: [])
    request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
    request.options.workingFiles.muxMKV = WorkingFileDestination(location: .custom, customDirectory: alias.path)
    let execution = try RemuxExecution(plan: request.plan(), tools: tools, runner: runner)
    try Data("unrelated MKV".utf8).write(to: redirected.appendingPathComponent(execution.preparation!.output.lastPathComponent))
    let retarget = DirectoryRetarget(alias, target: redirected, stage: LogStage.mux, level: .command)
    let result = try RemuxJob(tools: tools, runner: runner).run(request, log: retarget.observe)
    let movie = try Inspector(tools: tools, temp: config.tempURL).inspect(result.output, runner: runner)
    try expect(retarget.succeeded && movie.tracks.contains { $0.kind == .video && $0.codec == "hevc" },
               "A mux consumes its selected prepared MKV after the custom folder symlink is retargeted")
    try expect(!manager.fileExists(atPath: target.appendingPathComponent(execution.preparation!.output.lastPathComponent).path)
               && manager.fileExists(atPath: redirected.appendingPathComponent(execution.preparation!.output.lastPathComponent).path),
               "Mux cleanup removes its owned canonical MKV and preserves the unrelated redirected file")
}
