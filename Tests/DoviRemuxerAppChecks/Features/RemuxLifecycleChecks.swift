import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxAuxiliaryCancellation(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("remux-auxiliary-cancellation")
        let (captureContext, captureGate) = try gatedAuditContext(configured, tool: "ffmpeg", root: directory.appendingPathComponent("capture"))
        defer { captureGate.release() }
        let video = directory.appendingPathComponent("Movie.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: video)
        let inspection = L5Inspection(video: video, temp: try captureContext.directories.info.workingDirectory, result: nil, detectionStamp: nil)
        inspection.start(context: captureContext)
        try await waitUntil { fm.fileExists(atPath: captureGate.entered.path) }
        try expect(!captureContext.lightRunners.isEmpty && captureContext.lightInputs.values.flatMap { $0 }.contains(video),
                   "L5 capture participates in shutdown cancellation and protects its input during cleanup")
        captureContext.cancelLightOperations()
        try await waitUntil { !inspection.busy }
        try expect(inspection.frame == nil && inspection.captureError != nil
                   && captureContext.lightRunners.isEmpty && captureContext.lightInputs.isEmpty,
                   "Cancelling auxiliary work stops capture, then releases its shutdown and cleanup registration")

        let (commandContext, commandGate) = try gatedAuditContext(configured, tool: "mkvmerge", root: directory.appendingPathComponent("commands"))
        defer { commandGate.release() }
        guard let tools = configured.tools else { throw DoviRemuxerError("Missing metadata tools") }
        let asset = try await Task.detached {
            try Inspector(tools: tools, temp: root).inspect(video, runner: ToolRunner(timeout: 30))
        }.value
        func commandRequest(_ asset: MediaAsset) -> RemuxRequest {
            var options = RemuxOptions(input: asset.url, configuration: configured.configuration)
            options.format = .mkv; options.outputDirectory = directory.appendingPathComponent("output")
            let tracks = asset.tracks.map { track in var selected = track; selected.selected = true; return selected }
            return RemuxRequest(asset: asset, tracks: tracks, options: options)
        }
        let request = commandRequest(asset)
        let second = directory.appendingPathComponent("Second.mkv")
        try fm.copyItem(at: video, to: second)
        let secondAsset = try await Task.detached {
            try Inspector(tools: tools, temp: root).inspect(second, runner: ToolRunner(timeout: 30))
        }.value
        let secondRequest = commandRequest(secondAsset)
        var results: [URL: Result<[String], Error>] = [:]
        let commands = Task {
            try await commandContext.readRemuxCommands([request, secondRequest], tools: commandContext.tools, log: { _ in }) { url, result in
                results[url] = result
            }
        }
        try await waitUntil { fm.fileExists(atPath: commandGate.entered.path) }
        try expect(!commandContext.lightRunners.isEmpty && commandContext.lightInputs.values.flatMap { $0 }.contains(video),
                   "Command metadata participates in shutdown cancellation and protects its input during cleanup")
        commandContext.cancelLightOperations()
        try await waitUntil { commandContext.lightRunners.isEmpty }
        switch await commands.result {
        case .failure(let error): try expect(error is CancellationError, "Cancelling command metadata reports cancellation")
        case .success: throw DoviRemuxerError("Command metadata ignored cancellation")
        }
        for source in [video, second] {
            guard case .failure(let error) = results[source] else { throw DoviRemuxerError("Cancelled batch produced commands") }
            try expect(error is CancellationError, "Cancelling a command batch does not start later sources")
        }
        try expect(commandContext.lightRunners.isEmpty && commandContext.lightInputs.isEmpty,
                   "Completed command metadata releases its shutdown and cleanup registration")
        let (timeoutContext, timeoutGate) = try gatedAuditContext(configured, tool: "mkvmerge", root: directory.appendingPathComponent("timeout"))
        defer { timeoutGate.release() }
        results = [:]
        let timedCommands = Task {
            try await timeoutContext.readRemuxCommands([request, secondRequest], tools: timeoutContext.tools, log: { _ in }) { url, result in
                results[url] = result
                if url == video { timeoutGate.release() }
            }
        }
        try await waitUntil { fm.fileExists(atPath: timeoutGate.entered.path) }
        // The batch registers its inputs. Each source has a separate runner with its own time limit.
        guard let runner = timeoutContext.lightRunners.first(where: { timeoutContext.lightInputs[$0.key] == nil })?.value else {
            throw DoviRemuxerError("Missing the active source's runner")
        }
        try runner.renewTimeout(0.5)
        try await timedCommands.value
        guard case .failure(let timeout) = results[video], case .success(let values) = results[second] else {
            throw DoviRemuxerError("A source timeout prevented later command metadata")
        }
        try expect(timeout.localizedDescription == localized("Analysis timed out.") && !values.isEmpty,
                   "A source timeout preserves later successful commands without cancelling the batch")
        try expect(timeoutContext.lightRunners.isEmpty && timeoutContext.lightInputs.isEmpty,
                   "A batch with a source timeout releases all operation registrations")
        let (addContext, addGate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory.appendingPathComponent("add"))
        defer { addGate.release() }
        let raw = directory.appendingPathComponent("Added.hevc")
        try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: raw)
        addContext.session.add([video]); addContext.synchronizeRemuxInputs()
        addContext.remux.items[0].asset = asset; addContext.remux.items[0].tracks = asset.tracks; addContext.remux.items[0].status = .ready
        try expect(addContext.dropInputs([raw], onto: video), "A ready source accepts an added video")
        try await waitUntil { fm.fileExists(atPath: addGate.entered.path) }
        addContext.remux.items[0].title = "Edited while reading"
        addContext.remux.items[0].keepChapters = false
        addGate.release()
        try await waitUntil { !addContext.busy }
        let edited = addContext.remux.items[0]
        try expect(addContext.error == nil && edited.title == "Edited while reading" && !edited.keepChapters
                   && edited.tracks.filter { $0.kind == .video && $0.selected }.map(\.source.lastPathComponent) == [raw.lastPathComponent],
                   "Reading an added video keeps edits made meanwhile: \(addContext.error ?? "")")
        print("✓ Auxiliary Remux capture and command metadata cancel without leaving registered work.")
    }
}
