import Foundation
import Synchronization
import DoviRemuxerCore

func checkDeletedRemuxOutput(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.appendingPathComponent("deleted-remux-work").path
    var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
    request.options.outputDirectory = root.appendingPathComponent("deleted-remux-output"); request.options.format = .mkv
    request = try request.identifyForMKV(tools: tools, runner: runner)
    let plan = try request.plan()
    let version = try runner.media(tools["mkvmerge"], ["--version"])
    let muxer = String(decoding: version, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let expected = ApplicationIdentity.writingApplication + " + " + muxer
    func writer() throws -> String {
        let data = try runner.media(tools["mediainfo"], ["--Inform=General;%Encoded_Application%", plan.output.path])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func videoHash() throws -> Data {
        try runner.media(tools["ffmpeg"], ["-v", "error", "-i", plan.output.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hash", "-hash", "sha256", "-"])
    }
    let job = RemuxJob(tools: tools, runner: runner)
    _ = try job.run(request)
    let hash = try videoHash()
    try expect(try writer() == expected, "Initial MKV has the application and muxer writing label")
    try FileManager.default.removeItem(at: plan.output)
    _ = try job.run(request)
    try expect(try writer() == expected && videoHash() == hash,
               "Recreating a deleted completed MKV reapplies writing metadata without changing video packets")
    // The user can edit a finished movie, for example its tags.
    let file = try FileHandle(forWritingTo: plan.output)
    try file.seekToEnd(); try file.write(contentsOf: Data([0])); try file.close()
    let edited = try FileStamp(plan.output)
    do { try plan.checkExistingOutput(); throw NSError(domain: "Edited movie accepted as the job's output", code: 1) }
    catch is RemuxConflict { }
    do { _ = try job.run(request); throw NSError(domain: "Edited movie reused or replaced", code: 1) }
    catch is DoviRemuxerError { }
    try expect(try FileStamp(plan.output) == edited, "A repeated remux leaves a movie edited by the user untouched")
}

func checkPreparedRemuxRecovery(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    for phase in ["discarded", "before", "after", "missing", "replaced-output"] {
        let folder = root.appendingPathComponent("prepared-recovery-" + phase)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("working").path
        var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
        let plan = try request.plan(), execution = try RemuxExecution(plan: plan, tools: tools, runner: runner)
        guard let preparation = execution.preparation else { throw DoviRemuxerError("Recovery fixture requires raw HEVC") }
        let interrupted = ToolRunner()
        do {
            _ = try RemuxJob(tools: tools, runner: interrupted).run(request) { event in
                if event.stage == LogStage.mux && event.level == .command { interrupted.cancel() }
            }
            throw DoviRemuxerError("Expected interruption before MP4 mux")
        } catch is CancellationError {}
        try expect(try request.cachedWorkingFiles(tools: tools)[.muxMKV] != nil,
                   "Interrupted MP4 preparation exposes its verified reusable MKV")
        var changed = request; changed.options.filename += "-changed"
        try expect(try changed.cachedWorkingFiles(tools: tools).isEmpty,
                   "Working-file previews reject different job settings")
        if phase == "discarded" {
            try plan.discardVideoWorkingFiles(tools: tools)
            try expect(!manager.fileExists(atPath: preparation.output.path) && manager.fileExists(atPath: asset.url.path),
                       "Removing a stopped MP4 job deletes its prepared MKV and keeps the source")
            _ = try RemuxJob(tools: tools, runner: runner).run(request)
            try expect(manager.fileExists(atPath: plan.output.path), "A job added again after removal prepares its video from scratch")
            continue
        }
        if phase == "before" {
            var otherTools = configuration; otherTools.tools["ffmpeg"] = tools["ffprobe"].path
            try expect(try request.cachedWorkingFiles(tools: Tools(configuration: otherTools)).isEmpty,
                       "Changing the tool executable invalidates its working-file reuse hint")
        }
        let checkpoint = try AppDataStorage.directory(source: asset.url, kind: "remux|" + execution.folder.path, recovery: true).appendingPathComponent("state.json")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpoint)) as! [String: Any]
        var receipt = state["prepared"] as! [String: Any]
        receipt["path"] = preparation.staging.resolvingSymlinksInPath().path
        state["prepared"] = receipt
        try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]).write(to: checkpoint, options: .atomic)
        var protected: URL?
        if phase == "before" { try manager.moveItem(at: preparation.output, to: preparation.staging) }
        if phase == "missing" { try manager.removeItem(at: preparation.output) }
        if phase == "replaced-output" {
            try Data(contentsOf: preparation.output).write(to: preparation.output, options: .atomic); protected = preparation.output
        }
        let protectedStamp = try protected.map(FileStamp.init)
        let muxes = Mutex(0)
        var failure: Error?
        do {
            _ = try RemuxJob(tools: tools, runner: runner).run(request) { event in
                if event.level == .command && event.tool == "mkvmerge" { muxes.withLock { $0 += 1 } }
            }
        } catch { failure = error }
        if let protected, let protectedStamp {
            try expect(failure != nil && !manager.fileExists(atPath: plan.output.path) && (try FileStamp(protected)) == protectedStamp,
                       "A pending prepared-video receipt rejects and preserves \(phase)")
        } else {
            try expect(failure == nil && manager.fileExists(atPath: plan.output.path), "Prepared video resumes \(phase): \(failure?.localizedDescription ?? "")")
            try expect(muxes.withLock { $0 } == (phase == "missing" ? 1 : 0), "Recovery rewraps HEVC only when both prepared files are missing")
            try expect(try request.cachedWorkingFiles(tools: tools).isEmpty,
                       "Completed MP4 cleanup removes its working-file reuse hint")
        }
    }
    print("✓ Prepared-video receipts recover both sides of rename and preserve conflicting files.")
}

func checkPreparedStagingOwnership(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let folder = root.appendingPathComponent("prepared-staging"), manager = FileManager.default
    var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("working").path
    try TemporaryStorage.prepare(configuration.tempURL)
    var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
    request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
    let plan = try request.plan()
    let preview = try RemuxExecution(plan: plan, tools: tools, runner: runner)
    guard let prepared = preview.preparation else { throw DoviRemuxerError("Staging fixture requires raw HEVC") }
    let staging = prepared.staging
    try expect(preview.commands.count == 2 && preview.commands[0].arguments.contains(prepared.output.path)
               && preview.commands[1].arguments.contains(prepared.output.path) && preview.commands[1].arguments.contains(plan.output.path)
               && !preview.commands.contains { $0.shellDescription.contains(".partial.") }, "Previewed commands use final paths")
    try manager.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Interrupted private partial".utf8).write(to: staging)
    _ = try RemuxJob(tools: tools, runner: runner).run(request)
    try expect(manager.fileExists(atPath: plan.output.path), "An interrupted private partial is regenerated without manual cleanup")

    // App data cleanup after a crash leaves these files without their checkpoint.
    request.options.filename += "-cleaned"
    let cleaned = try request.plan(), execution = try RemuxExecution(plan: cleaned, tools: tools, runner: runner)
    try Data("Unfinished output".utf8).write(to: execution.partial)
    try manager.createDirectory(at: execution.preparation!.output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Prepared video".utf8).write(to: execution.preparation!.output)
    _ = try RemuxJob(tools: tools, runner: runner).run(request)
    try expect(manager.fileExists(atPath: cleaned.output.path) && !manager.fileExists(atPath: execution.partial.path),
               "Remux replaces its unfinished files after App data cleanup")
}
