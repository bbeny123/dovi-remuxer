import Foundation
import Synchronization
import DoviRemuxerCore

func checkDeletedRemuxOutput(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.appendingPathComponent("deleted-remux-work").path
    var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
    request.options.outputDirectory = root.appendingPathComponent("deleted-remux-output"); request.options.format = .mkv
    request = try request.identifyForMKV(tools: tools, runner: runner)
    let plan = try request.plan()
    let version = try runner.run(ToolCommand(tools["mkvmerge"], ["--version"]), job: "Remux recovery", stage: "Fixture", capture: true)
    let muxer = String(decoding: version, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let expected = ApplicationIdentity.writingApplication + " + " + muxer
    func writer() throws -> String {
        let data = try runner.run(ToolCommand(tools["mediainfo"], ["--Inform=General;%Encoded_Application%", plan.output.path]),
                                  job: "Remux recovery", stage: "Metadata", capture: true)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func videoHash() throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", plan.output.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hash", "-hash", "sha256", "-"]),
                       job: "Remux recovery", stage: "Video hash", capture: true)
    }
    let job = RemuxJob(tools: tools, runner: runner)
    _ = try job.run(request)
    let hash = try videoHash()
    try expect(try writer() == expected, "Initial MKV has the application and muxer writing label")
    try FileManager.default.removeItem(at: plan.output)
    _ = try job.run(request)
    try expect(try writer() == expected && videoHash() == hash,
               "Recreating a deleted completed MKV reapplies writing metadata without changing video packets")
}

func checkPreparedRemuxRecovery(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    let manager = FileManager.default
    for phase in ["discarded", "before", "after", "missing", "replaced-output", "replaced-stage", "symlink-output"] {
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
        if phase == "before" || phase == "replaced-stage" {
            try manager.moveItem(at: preparation.output, to: preparation.staging)
        }
        if phase == "missing" { try manager.removeItem(at: preparation.output) }
        if phase == "replaced-output" || phase == "replaced-stage" {
            let file = phase == "replaced-stage" ? preparation.staging : preparation.output
            try Data(contentsOf: file).write(to: file, options: .atomic); protected = file
        }
        if phase == "symlink-output" {
            let file = folder.appendingPathComponent("Borrowed.mkv")
            try manager.moveItem(at: preparation.output, to: file)
            try manager.createSymbolicLink(at: preparation.output, withDestinationURL: file); protected = file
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
    for mode in ["stale", "replacement", "alias"] {
        let folder = root.appendingPathComponent("prepared-staging-" + mode), manager = FileManager.default
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("working").path
        try TemporaryStorage.prepare(configuration.tempURL)
        var request = BatchRules(configuration: configuration).request(for: asset, subtitles: [])
        request.options.outputDirectory = folder.appendingPathComponent("output"); request.options.format = .mp4
        let plan = try request.plan(), execution = try RemuxExecution(plan: plan, tools: tools, runner: runner)
        guard let preparation = execution.preparation else { throw DoviRemuxerError("Staging fixture requires raw HEVC") }
        let staging = preparation.staging, borrowed = folder.appendingPathComponent("Borrowed.mkv")
        if mode == "stale" {
            try manager.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("Interrupted private partial".utf8).write(to: staging)
        }
        let change = Mutex((attempted: false, stamp: FileStamp?.none, error: String?.none))
        var failure: Error?
        do {
            _ = try RemuxJob(tools: tools, runner: runner).run(request) { event in
                guard mode != "stale", event.stage == "HEVC", event.level == .command, event.tool == "ffprobe",
                      change.withLock({ value in if value.attempted { return false }; value.attempted = true; return true }) else { return }
                let manager = FileManager.default
                do {
                    if mode == "alias" {
                        try manager.moveItem(at: staging, to: borrowed)
                        try manager.createSymbolicLink(at: staging, withDestinationURL: borrowed)
                    } else { try Data(contentsOf: staging).write(to: staging, options: .atomic) }
                    let stamp = try FileStamp(mode == "alias" ? borrowed : staging)
                    change.withLock { $0.stamp = stamp }
                } catch { change.withLock { $0.error = error.localizedDescription } }
            }
        } catch { failure = error }
        if mode == "stale" {
            try expect(failure == nil && manager.fileExists(atPath: plan.output.path), "An interrupted private partial is regenerated without manual cleanup")
        } else {
            let result = change.withLock { $0 }
            try expect(result.attempted && result.error == nil && result.stamp != nil, "Staging replacement reaches real validation: \(result.error ?? "")")
            try expect(failure != nil && !manager.fileExists(atPath: plan.output.path)
                       && (try FileStamp(mode == "alias" ? borrowed : staging)) == result.stamp
                       && manager.fileExists(atPath: staging.path), "Validation rejects and preserves a \(mode) of the produced staging file")
        }
    }
}
