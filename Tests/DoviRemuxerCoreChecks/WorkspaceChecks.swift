import Foundation
import DoviRemuxerCore
import Darwin

/// Copies inherit the Locked flag from Finder.
private func checkLockedInput(_ root: URL) throws {
    let manager = FileManager.default
    let input = root.appendingPathComponent("locked.txt"), output = root.appendingPathComponent("locked-copy.txt"), exported = root.appendingPathComponent("locked-export.txt")
    try Data("input".utf8).write(to: input)
    try manager.setAttributes([.immutable: true], ofItemAtPath: input.path)
    defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: input.path) }
    let workspace = try TaskWorkspace(input: input, kind: "locked", root: root, runner: ToolRunner(), log: { _ in })
    try workspace.stage("copy", inputs: [input], outputs: [output]) { try manager.copyItem(at: input, to: $0[0]) }
    try workspace.stageFiles("export", inputs: [input], outputs: [exported]) { try manager.copyItem(at: input, to: $1[0]) }
    for file in [output, exported] {
        try expect(try Data(contentsOf: file) == Data("input".utf8), "A copy of a locked source is published")
        try manager.removeItem(at: file)
    }
    try expect(try manager.attributesOfItem(atPath: input.path)[.immutable] as? Bool == true, "The source stays locked")
}

func checkWorkspace(_ root: URL) throws {
    try checkLockedInput(root)
    let input = root.appendingPathComponent("stage-input.txt"), output = root.appendingPathComponent("stage-output.txt")
    try Data("input".utf8).write(to: input)
    let original = try FileStamp(input)
    var count = 0
    do {
        let workspace = try TaskWorkspace(input: input, kind: "check", root: root, runner: ToolRunner(), log: { _ in })
        for _ in 0..<2 {
            try workspace.stage("copy", inputs: [input], outputs: [output]) { files in
                count += 1
                try FileManager.default.copyItem(at: input, to: files[0])
            }
        }
        let contents = try Data(contentsOf: output)
        try expect(count == 1 && contents == Data("input".utf8), "an unchanged completed stage is reused")
        do {
            _ = try TaskWorkspace(input: input, kind: "check", root: root, runner: ToolRunner(), log: { _ in })
            throw DoviRemuxerError("Concurrent stage writer should fail")
        } catch let error as DoviRemuxerError { try expect(error.message.contains("already running"), "workspace lock excludes a concurrent writer") }
    }
    do {
        let events = Recorder<LogEvent>()
        let workspace = try TaskWorkspace(input: input, kind: "check", root: root, runner: ToolRunner(), log: events.fullLog)
        try expect(try workspace.completed("copy", inputs: [input], outputs: [output]), "manifest survives process lifetime")
        try workspace.stage("copy", logStage: LogStage.metadata, inputs: [input], outputs: [output]) { _ in
            throw DoviRemuxerError("A display label must not invalidate an existing checkpoint")
        }
        try expect(events.values.count == 1 && events.values[0].level == .reused && events.values[0].stage == LogStage.metadata && events.values[0].source == input,
                   "changing the displayed operation reuses the same checkpoint and preserves its source identity")
        try FileManager.default.removeItem(at: output)
        try workspace.stage("copy", inputs: [input], outputs: [output]) { files in
            count += 1; try FileManager.default.copyItem(at: input, to: files[0])
        }
        try expect(count == 2, "a missing output is regenerated")
        try Data("modified".utf8).write(to: output)
        do {
            _ = try workspace.completed("copy", inputs: [input], outputs: [output])
            throw DoviRemuxerError("Modified checkpoint should fail")
        } catch let error as DoviRemuxerError { try expect(error.message.contains("changed"), "modified results are not silently reused or overwritten") }
    }
    try Data("input".utf8).write(to: input, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: original.modified], ofItemAtPath: input.path)
    let replaced = try FileStamp(input)
    try expect(replaced.size == original.size && replaced.identity != original.identity && replaced.key != original.key,
               "replacement invalidates caches even with unchanged path, size and timestamp")
    let first = root.appendingPathComponent("group-a.txt"), second = root.appendingPathComponent("group-b.txt")
    do {
        let workspace = try TaskWorkspace(input: input, kind: "group", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.stageFiles("files", inputs: [input], outputs: [first]) { _, files in try Data("A".utf8).write(to: files[0]) }
        let retained = try FileStamp(first)
        try workspace.stageFiles("files", inputs: [input], outputs: [first, second]) { indices, files in
            try expect(indices == [1], "an expanded export selection only produces missing files")
            try Data("B".utf8).write(to: files[0])
        }
        try expect(try FileStamp(first) == retained && Data(contentsOf: second) == Data("B".utf8), "grouped exports retain independent checkpoints")
        try Data("changed".utf8).write(to: second)
        do {
            try workspace.stageFiles("files", inputs: [input], outputs: [first, second]) { _, _ in throw DoviRemuxerError("Unexpected work") }
            throw DoviRemuxerError("Changed grouped output accepted")
        } catch let error as DoviRemuxerError { try expect(error.message.contains("changed"), "grouped exports protect changed output before doing work") }
    }
    let optional = root.appendingPathComponent("optional.bin"), required = root.appendingPathComponent("required.txt")
    do {
        let workspace = try TaskWorkspace(input: input, kind: "optional", root: root, runner: ToolRunner(), log: { _ in })
        let files = try workspace.stageFiles("files", inputs: [input], outputs: [required, optional], optional: [1]) { _, staging in
            try Data("valid".utf8).write(to: staging[0])
        }
        try expect(files == [FileStamp(required)] && !FileManager.default.fileExists(atPath: optional.path), "an absent optional output retains the successful required export")
        try expect(try workspace.completed("files", inputs: [input], outputs: [required]), "retained exports have independent durable checkpoints")
        try FileManager.default.removeItem(at: required)
        do {
            try workspace.stageFiles("files", inputs: [input], outputs: [required, optional], optional: [1]) { _, staging in
                try Data("incomplete".utf8).write(to: staging[0])
                throw DoviRemuxerError("producer failed")
            }
            throw DoviRemuxerError("Producer error accepted")
        } catch let error as DoviRemuxerError { try expect(error.message == "producer failed", "producer errors still propagate") }
        try expect(!FileManager.default.fileExists(atPath: required.path), "a genuine producer failure never publishes partial output")
    }
    print("✓ Checkpoint reuse, regeneration, replacement identity, locking and changed-output protection passed.")
    try checkIndependentStaging(root, input: input)
    try checkInterruptedStaging(root, input: input)
    try checkUnpublishedStaging(root, input: input)
    try checkGroupedPublication(root, input: input)
    try checkDelegatedCheckpoint(root)
}

private func checkIndependentStaging(_ root: URL, input: URL) throws {
    for grouped in [false, true] {
        let output = root.appendingPathComponent("independent-\(grouped).txt")
        let first = try TaskWorkspace(input: input, kind: "staging", root: root.appendingPathComponent("first-\(grouped)"), runner: ToolRunner(), log: { _ in })
        let second = try TaskWorkspace(input: input, kind: "staging", root: root.appendingPathComponent("second-\(grouped)"), runner: ToolRunner(), log: { _ in })
        func publish(_ workspace: TaskWorkspace, work: ([URL]) throws -> Void) throws {
            if grouped {
                try workspace.stageFiles("copy", inputs: [input], outputs: [output]) { _, files in try work(files) }
            } else { try workspace.stage("copy", inputs: [input], outputs: [output], work: work) }
        }
        try publish(first) { files in
            try Data("first".utf8).write(to: files[0])
            do {
                try publish(second) { other in
                    try Data("second".utf8).write(to: other[0])
                    try expect(try Data(contentsOf: files[0]) == Data("first".utf8),
                               "Another working root cannot replace an active stage's file")
                    throw CancellationError()
                }
                throw DoviRemuxerError("A cancelled stage published an output")
            } catch is CancellationError { }
            try expect(try Data(contentsOf: files[0]) == Data("first".utf8),
                       "Cancelling another working root preserves the first stage's file")
        }
        try expect(try Data(contentsOf: output) == Data("first".utf8), "The surviving stage publishes its own bytes")
        try expect(try first.completed("copy", inputs: [input], outputs: [output]), "Independent staging preserves checkpoint reuse")
    }
}

func interruptStage(input: URL, root: URL, output: URL, grouped: Bool) throws -> Never {
    let workspace = try TaskWorkspace(input: input, kind: "interrupted", root: root, runner: ToolRunner(), log: { _ in })
    let work: ([URL]) throws -> Void = { files in
        try Data("partial".utf8).write(to: files[0])
        _exit(91)
    }
    if grouped { try workspace.stageFiles("copy", inputs: [input], outputs: [output]) { _, files in try work(files) } }
    else { try workspace.stage("copy", inputs: [input], outputs: [output], work: work) }
    throw DoviRemuxerError("Interrupted stage unexpectedly returned")
}

private func checkInterruptedStaging(_ root: URL, input: URL) throws {
    for grouped in [false, true] {
        let working = root.appendingPathComponent("interrupted-working-\(grouped)")
        let directory = root.appendingPathComponent("interrupted-output-\(grouped)"), output = directory.appendingPathComponent("result.txt")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--interrupt-stage", input.path, working.path, output.path, String(grouped)]
        try child.run(); child.waitUntilExit()
        try expect(child.terminationStatus == 91, "A real interrupted process leaves no opportunity for defer cleanup")
        try expect(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).count == 1,
                   "The interrupted producer left one partial file")
        let workspace = try TaskWorkspace(input: input, kind: "interrupted", root: working, runner: ToolRunner(), log: { _ in })
        if grouped {
            try workspace.stageFiles("copy", inputs: [input], outputs: [output]) { _, files in try Data("finished".utf8).write(to: files[0]) }
        } else {
            try workspace.stage("copy", inputs: [input], outputs: [output]) { try Data("finished".utf8).write(to: $0[0]) }
        }
        try expect(try Data(contentsOf: output) == Data("finished".utf8), "Retry publishes the completed output")
        try expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [output.lastPathComponent],
                   "Retry removes the interrupted partial without leaving orphan files")
    }
}

private func checkUnpublishedStaging(_ root: URL, input: URL) throws {
    let output = root.appendingPathComponent("unpublished.txt")
    let workspace = try TaskWorkspace(input: input, kind: "unpublished", root: root, runner: ToolRunner(), log: { _ in })
    let interrupted = Result {
        try workspace.stage("render", inputs: [input], settings: "original encoder", outputs: [output]) { files in
            try Data("recoverable render".utf8).write(to: files[0])
            try Data("publication conflict".utf8).write(to: output)
        }
    }
    if case .success = interrupted { throw DoviRemuxerError("Publication conflict was not detected") }
    try FileManager.default.removeItem(at: output)
    do {
        try workspace.stage("render", inputs: [input], settings: "different encoder", outputs: [output]) { _ in throw CancellationError() }
        throw DoviRemuxerError("Cancelled render unexpectedly finished")
    } catch is CancellationError { }
    try workspace.stage("render", inputs: [input], settings: "original encoder", outputs: [output]) { _ in
        throw DoviRemuxerError("Another recipe destroyed the recoverable completed render")
    }
    try expect(try Data(contentsOf: output) == Data("recoverable render".utf8), "Changing settings preserves unpublished checkpoints from the previous recipe")
}

private func checkGroupedPublication(_ root: URL, input: URL) throws {
    let manager = FileManager.default
    let outputs = ["grouped-bl.hevc", "grouped-el.hevc"].map { root.appendingPathComponent($0) }
    let payloads = [Data("base layer".utf8), Data("enhancement layer".utf8)]
    func render(_ destinations: [URL]) throws {
        for (file, data) in zip(destinations, payloads) { try data.write(to: file) }
    }
    func open() throws -> TaskWorkspace {
        try TaskWorkspace(input: input, kind: "grouped-publication", root: root, runner: ToolRunner(), log: { _ in })
    }
    let stage = "FEL layers"
    do {
        let workspace = try open()
        var staging: [URL] = []
        let interrupted = Result {
            try workspace.stage(stage, inputs: [input], outputs: outputs) { files in
                staging = files
                try render(files)
                try Data("conflict".utf8).write(to: outputs[1])
            }
        }
        if case .success = interrupted { throw DoviRemuxerError("Publication conflict was not detected") }
        try expect(!manager.fileExists(atPath: outputs[0].path), "A later conflict is detected before publishing the first file")
        try manager.removeItem(at: outputs[1])
        // Recreate a stop after the first rename with both original file identities intact.
        try manager.moveItem(at: staging[0], to: outputs[0])
    }

    let workspace = try open()
    let first = try FileStamp(outputs[0])
    try workspace.stage(stage, inputs: [input], outputs: outputs) { _ in
        throw DoviRemuxerError("Retry should publish the still-present staged layer")
    }
    try expect(try FileStamp(outputs[0]) == first && outputs.map { try Data(contentsOf: $0) } == payloads,
               "An interrupted publication resumes with the original files")

    try manager.removeItem(at: outputs[1])
    try workspace.stage(stage, inputs: [input], outputs: outputs, work: render)
    try expect(try outputs.map { try Data(contentsOf: $0) } == payloads,
               "A missing working layer regenerates the pair without blocking on the surviving layer")

    try manager.removeItem(at: outputs[0])
    let replacement = Data("user replacement".utf8)
    try replacement.write(to: outputs[1], options: .atomic)
    let conflicting = Result { try workspace.stage(stage, inputs: [input], outputs: outputs, work: render) }
    if case .success = conflicting { throw DoviRemuxerError("Regeneration overwrote a replaced output") }
    try expect(try Data(contentsOf: outputs[1]) == replacement && !manager.fileExists(atPath: outputs[0].path),
               "An incomplete pair preserves a user's replacement")
}

func checkRPUService(_ root: URL, source: URL, service: RPUService, runner: ToolRunner) throws -> URL {
    let stamp = try FileStamp(source)
    let rpu = try service.extract(source, sampleSeconds: 2, runner: runner)
    let summary = try service.summary(rpu, runner: runner)
    try expect(summary.profile == 7 && (47...51).contains(summary.frames), "real DV7 sample produces a bounded RPU")
    if source.pathExtension.lowercased() == "mkv", try service.videoDetails(source, runner: runner).dvProfile == 7 {
        var configuration = Configuration(); configuration.tempDirectory = root.path
        configuration.findRPUAtSource = false; configuration.findRPUInOutput = false
        let fullService = RPUService(tools: service.tools, temp: root.appendingPathComponent("full-dv7"), configuration: configuration)
        let commands = Recorder<String>()
        let actual = try fullService.extract(source, persistIntermediate: false, runner: runner) { event in
            if event.level == .command { commands.append(event.message) }
        }
        let expected = root.appendingPathComponent("reference-dv7.bin")
        try runner.media(service.tools["dovi_tool"], ["extract-rpu", "-o", expected.path, source.path])
        let frames = try fullService.summary(actual, runner: runner).frames
        try expect(try FileChecksum.sha256(actual) == FileChecksum.sha256(expected)
            && fullService.videoFrameCount(source, runner: runner) == frames
            && commands.values.contains { $0.contains("dovi_split=mode=el_rpu") },
            "Full DV7 MKV extraction skips BL in the pipe and preserves the exact RPU and source frame count")
    }
    let cached = try service.extract(source, sampleSeconds: 2, runner: runner)
    let cachedStamp = try FileStamp(cached), rpuStamp = try FileStamp(rpu)
    try expect(cached == rpu && cachedStamp == rpuStamp, "RPU range cache reuses the same artifact")
    try expect(service.cachedExtraction(source, sampleSeconds: 2, fps: 23.976) == rpu, "container time samples reuse the cache regardless of nominal RPU FPS")
    try expect(try service.extract(rpu, runner: runner) == rpu, "existing full RPU is not copied")
    let shorter = try service.extract(rpu, sampleSeconds: 0.5, runner: runner)
    try expect(try service.summary(shorter, runner: runner).frames == 12, "raw RPU sample uses frame range at 24000/1001 fps")
    let alias = root.appendingPathComponent("No RPU was found.mkv")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
    let namedRPU = try service.extract(alias, sampleSeconds: 0.25, runner: runner)
    try expect(try service.summary(namedRPU, runner: runner).profile == 7, "diagnostic phrases in filenames are not treated as tool errors")
    let frame = try service.frame(rpu, index: 0, runner: runner)
    let json = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
    let metadata = json?["vdr_dm_data"] as? [String: Any]
    try expect(json?["dovi_profile"] as? Int == 7 && metadata?["scene_refresh_flag"] as? Int == 1, "frame report preserves RPU data as valid JSON")
    try expect(try FileStamp(source) == stamp, "RPU extraction preserves source")
    let invalid = root.appendingPathComponent("invalid-video.mkv")
    try Data("invalid video".utf8).write(to: invalid)
    do {
        _ = try service.extract(invalid, sampleSeconds: 0.25, runner: runner)
        throw DoviRemuxerError("Invalid video should fail")
    } catch let error as ToolFailure {
        try expect(error.command.executable == service.tools["ffprobe"], "failed input probing is not hidden as missing DV")
    }
    print("✓ Real RPU pipeline, range cache, raw-RPU trim and frame metadata passed.")
    return rpu
}

private func checkDelegatedCheckpoint(_ root: URL) throws {
    let input = root.appendingPathComponent("delegated-input.txt"), output = root.appendingPathComponent("delegated-output.txt")
    try Data("complete child".utf8).write(to: input)
    var writes = 0
    func run(_ runner: ToolRunner, interrupt: Bool) throws {
        let parent = try TaskWorkspace(input: input, kind: "parent", root: root, runner: runner, log: { _ in })
        try parent.delegatedStage("result", inputs: [input], outputs: [output]) { files in
            let child = try TaskWorkspace(input: input, kind: "child", root: root, runner: runner, log: { _ in })
            let published = try child.stage("copy", inputs: [input], outputs: files) { staging in
                writes += 1; try FileManager.default.copyItem(at: input, to: staging[0])
            }
            if interrupt { runner.cancel(); throw CancellationError() }
            return published
        }
    }
    do { try run(ToolRunner(), interrupt: true); throw DoviRemuxerError("Expected cancellation") }
    catch is CancellationError { }
    let retained = try FileStamp(output)
    try run(ToolRunner(), interrupt: false)
    try expect(writes == 1 && (try FileStamp(output)) == retained, "parent cancellation retains and recovers the completed child without a new copy")
    try FileManager.default.removeItem(at: output)
    do { try run(ToolRunner(), interrupt: true); throw DoviRemuxerError("Expected cancellation") }
    catch is CancellationError { }
    try run(ToolRunner(), interrupt: false)
    try expect(writes == 2 && FileManager.default.fileExists(atPath: output.path), "repeating a job after its output was deleted can be interrupted and resumed too")
    try Data("user changed this".utf8).write(to: output)
    do { try run(ToolRunner(), interrupt: false); throw DoviRemuxerError("Changed delegated output accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("changed"), "delegated checkpoints protect a changed final output") }
    let foreign = root.appendingPathComponent("delegated-foreign.txt")
    try Data("existing".utf8).write(to: foreign)
    let parent = try TaskWorkspace(input: input, kind: "foreign-parent", root: root, runner: ToolRunner(), log: { _ in })
    do {
        try parent.delegatedStage("result", inputs: [input], outputs: [foreign]) { _ in throw DoviRemuxerError("Unexpected work") }
        throw DoviRemuxerError("Foreign file accepted")
    } catch let error as DoviRemuxerError { try expect(error.message.contains("would overwrite"), "a fresh delegated job rejects an existing output before work") }
    try checkDelegatedCleanup(root, input: input)
    try checkPendingFinalRetention(root, input: input)
    try checkDelegatedPublication(root, input: input)
    print("✓ Delegated child publication, cancellation recovery and existing-output protection passed.")
}

private func checkPendingFinalRetention(_ root: URL, input: URL) throws {
    let output = root.appendingPathComponent("interrupted-final.hevc")
    do {
        let workspace = try TaskWorkspace(input: input, kind: "pending-final", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.delegatedStage("final", inputs: [input], outputs: [output]) { files in
            try workspace.stage("child", inputs: [input], outputs: files) { try Data("completed HEVC".utf8).write(to: $0[0]) }
            throw CancellationError()
        }
    } catch is CancellationError { }
    let stamp = try FileStamp(output)
    let resumed = try TaskWorkspace(input: input, kind: "pending-final", root: root, runner: ToolRunner(), log: { _ in })
    try expect(!resumed.owns(output), "A completed child remains retained after parent publication is interrupted")
    do {
        try resumed.removeTemporary(output)
        throw DoviRemuxerError("Deleted a pending final result")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("Refusing to delete"), "Cleanup refuses the pending final result")
    }
    try expect(try FileStamp(output) == stamp, "Interrupted publication does not turn a final HEVC into a disposable file")
}

private func checkDelegatedCleanup(_ root: URL, input: URL) throws {
    let output = root.appendingPathComponent("cleanup-output.txt"), saved = root.appendingPathComponent("cleanup-preserved-link.txt")
    var intermediate: URL!, unrelated: URL!
    do {
        let workspace = try TaskWorkspace(input: input, kind: "cleanup", root: root, runner: ToolRunner(), log: { _ in })
        intermediate = workspace.folder.appendingPathComponent("video.hevc"); unrelated = workspace.folder.appendingPathComponent("another-job.hevc")
        try workspace.stage("intermediate", inputs: [input], outputs: [intermediate]) { try Data("intermediate".utf8).write(to: $0[0]) }
        try Data("unrelated".utf8).write(to: unrelated)
        try FileManager.default.linkItem(at: intermediate, to: saved)
        try workspace.delegatedStage("result", inputs: [input], outputs: [output], removing: { [intermediate] }) { files in
            try FileManager.default.copyItem(at: input, to: files[0])
            return try files.map(FileStamp.init)
        }
        try expect(!FileManager.default.fileExists(atPath: intermediate.path) && FileManager.default.fileExists(atPath: unrelated.path),
                   "only this completed parent's temporary input is removed")
    }
    let stamp = try FileStamp(output)
    // Restore the same inode to reproduce interruption after publication but before cleanup.
    try FileManager.default.linkItem(at: saved, to: intermediate)
    do {
        let workspace = try TaskWorkspace(input: input, kind: "cleanup", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.delegatedStage("result", inputs: [input], outputs: [output]) { _ in throw DoviRemuxerError("Unexpected repeat") }
        try expect(try FileStamp(output) == stamp && !FileManager.default.fileExists(atPath: intermediate.path),
                   "a fresh workspace repeats interrupted cleanup without rebuilding the completed result")
        try FileManager.default.linkItem(at: saved, to: intermediate)
        try Data("user replacement".utf8).write(to: intermediate)
        try workspace.delegatedStage("result", inputs: [input], outputs: [output]) { _ in throw DoviRemuxerError("Unexpected repeat") }
        try expect(FileManager.default.fileExists(atPath: intermediate.path), "cleanup never deletes an intermediate changed since publication")
    }
}
