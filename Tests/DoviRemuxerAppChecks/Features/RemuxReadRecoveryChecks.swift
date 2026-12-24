import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkClearedVideoTitle(context configured: RemuxModel, root: URL) async throws {
        guard let tools = configured.tools else { throw DoviRemuxerError("Missing Remux tools") }
        let input = root.appendingPathComponent("Titled video.mkv")
        _ = try ToolRunner(timeout: 10).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", root.appendingPathComponent("A.2024.mkv").path,
            "-map", "0:v", "-map", "0:a", "-c", "copy", "-metadata:s:v:0", "title=Source video", "-metadata:s:a:0", "title=Source audio", input.path]),
            job: "fixture", stage: "fixture")
        for clear in [false, true] {
            let context = auditContext(configured)
            context.configuration.clearVideoTitle = clear
            context.session.add([input]); context.synchronizeRemuxInputs()
            try await context.readRemuxMetadata(tools: tools, runner: ToolRunner())
            let hybrid = HybridModel(configuration: context.configuration)
            hybrid.load(base: input, donor: nil, context: context)
            try await waitUntil { !hybrid.busy && hybrid.asset != nil }
            for tracks in [context.remux.items[0].tracks, hybrid.asset!.tracks] {
                try expect(tracks.first { $0.kind == .video }?.title == (clear ? "" : "Source video")
                           && tracks.first { $0.kind == .audio }?.title == "Source audio",
                           "The setting clears only the video title in Remux and Hybrid")
            }
        }
    }

    @MainActor static func checkRemuxReadRecovery(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured)
        guard let tools = context.tools else { throw DoviRemuxerError("Missing Remux tools") }
        let input = root.appendingPathComponent("Read recovery.mkv")
        let moved = root.appendingPathComponent("Read recovery.offline")
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: input)
        let subtitle = input.deletingPathExtension().appendingPathExtension("srt")
        try "1\n00:00:00,000 --> 00:00:00,300\nNearby subtitle\n\n".write(to: subtitle, atomically: true, encoding: .utf8)
        defer { if FileManager.default.fileExists(atPath: moved.path) { try? FileManager.default.moveItem(at: moved, to: input) } }
        context.session.add([input]); context.synchronizeRemuxInputs()
        context.remux.outputPath = root.appendingPathComponent("read-recovery-output").path
        try await context.readRemuxMetadata(tools: tools, runner: ToolRunner())
        guard let asset = context.remux.items[0].asset else { throw DoviRemuxerError("Missing recovery metadata") }
        try expect(!asset.attachments.isEmpty, "The recovery fixture has an attachment")
        context.remux.items[0].tracks.reverse()
        for i in context.remux.items[0].tracks.indices {
            context.remux.items[0].tracks[i].title = "Manual track \(i)"
            context.remux.items[0].tracks[i].languageOverride = "pol"
            if context.remux.items[0].tracks[i].kind == .audio { context.remux.items[0].tracks[i].selected = false }
        }
        context.remux.items[0].customRules.formUnion([.audio, .subtitles, .attachments])
        context.remux.items[0].attachmentIDs = []
        let tracks = context.remux.items[0].tracks
        let rules = context.remux.items[0].customRules
        let stamp = try FileStamp(input)
        context.remux.createSubfolder = false
        await context.remux.refreshPreviews()
        try await waitUntil { context.remux.currentPlanning != nil }
        try expect(context.canRun, "The edited source is initially ready")
        let originalPlan = context.remux.currentPlanning?.plans[input]
        context.remux.items[0].title = "Title only"
        let edited = context.remux.displayPlanning
        try expect(edited.currentResult?.plans[input]?.request.options.title == "Title only" && context.canRun(using: edited) && !edited.commandsReady,
                   "A metadata-only edit leaves the current plan usable during the preview debounce")
        await context.remux.refreshPreviews()
        let renamed = context.remux.currentPlanning?.plans[input]
        try expect(renamed?.output == originalPlan?.output && renamed?.request.options.title == "Title only",
                   "A metadata-only edit updates the command request without changing output paths")
        let filename = context.remux.items[0].filename
        let allocations = context.remux.diskAllocations
        context.remux.items[0].filename += "-new"
        try expect(context.remux.currentPlanning == nil && context.remux.displayPlanning.result?.plans[input]?.output == originalPlan?.output && !context.canRun,
                   "A filename change cannot reuse a plan for execution")
        try expect(!context.remux.displayPlanning.canCopy(input) && !allocations.isEmpty && context.remux.diskAllocations == allocations,
                   "Editing the filename preserves disk estimates while blocking the old commands")
        context.remux.items[0].filename = ""
        await context.remux.refreshPreviews()
        context.remux.items[0].filename = filename
        guard case .failure = context.remux.displayPlanning.result?.previews[input], context.remux.currentPlanning == nil else {
            throw DoviRemuxerError("An edited source lost its validation message before the new preview arrived")
        }
        await context.remux.refreshPreviews()
        let alias = root.appendingPathComponent("read-recovery-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        try expect(context.dropInputs([alias.appendingPathComponent(subtitle.lastPathComponent)], onto: input),
                   "An already discovered SRT can be added manually through a directory alias")
        try await waitUntil { !context.busy }
        try expect(context.remux.items[0].tracks == tracks,
                   "Adding the same nearby SRT keeps one track and retains its manual title and language")

        let addedBesideSource = root.appendingPathComponent("Read recovery.en.srt")
        try FileManager.default.copyItem(at: subtitle, to: addedBesideSource)
        let prepared = try await context.prepareSubmissions()
        try expect(prepared.count == 1 && context.remux.items[0].tracks == tracks,
                   "Run uses the reviewed track list and does not discover subtitles for an unchanged input")
        try FileManager.default.removeItem(at: addedBesideSource)

        try FileManager.default.moveItem(at: input, to: moved)
        try await context.readRemuxMetadata(tools: tools, runner: ToolRunner())
        try expect(context.remux.items[0].status == .failed && context.remux.items[0].error != nil && !context.canRun,
                   "A transient read failure blocks submission despite the retained metadata")
        try expect((try? context.remux.previews[input]?.get()) == nil,
                   "Failed metadata cannot produce a submission or command plan")
        try FileManager.default.moveItem(at: moved, to: input)
        try expect(try FileStamp(input) == stamp, "Restoring the source preserves its identity")
        try await context.readRemuxMetadata(tools: tools, runner: ToolRunner())
        await context.remux.refreshPreviews()
        try await waitUntil { context.remux.currentPlanning != nil }
        let recovered = context.remux.items[0]
        try expect(recovered.status == .ready && recovered.error == nil && context.canRun,
                   "Analysis recovers after the source becomes readable again")
        try expect(recovered.tracks == tracks && recovered.customRules == rules && recovered.attachmentIDs.isEmpty,
                   "Retrying an unchanged source retains track order, selection, metadata and attachment overrides")
        let request = try recovered.request(rules: context.remux.rules)
        try expect(request.asset.attachments.allSatisfy { !$0.selected } && !request.chosen.contains { $0.kind == .audio },
                   "Recovered plans keep the manual audio and attachment exclusions")

        try FileManager.default.moveItem(at: input, to: moved)
        try await context.readRemuxMetadata(tools: tools, runner: ToolRunner())
        try FileManager.default.moveItem(at: moved, to: input)
        // A genuine source timestamp change requires a new probe, which the gate pauses.
        try FileManager.default.setAttributes([.modificationDate: stamp.modified.addingTimeInterval(2)], ofItemAtPath: input.path)
        let gate = try AuditToolGate(tool: tools["ffprobe"], root: root.appendingPathComponent("read-recovery-gate"))
        defer { gate.release() }
        var configuration = context.configuration
        configuration.tools["ffprobe"] = gate.wrapper.path
        let retryTools = try Tools(configuration: configuration)
        context.tools = retryTools
        let runner = ToolRunner(timeout: 10)
        let retry = Task { try await context.readRemuxMetadata(tools: retryTools, runner: runner) }
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.analysis.cancel(); runner.cancel(); gate.release()
        do { try await retry.value; throw DoviRemuxerError("Cancelled metadata retry completed") }
        catch is CancellationError { }
        try expect(context.remux.items[0].status == .failed && context.remux.items[0].error != nil
                   && context.remux.items[0].tracks == tracks && !context.canRun,
                   "Cancelling a failed-source retry restores its failure and preserves the draft")
        print("✓ Remux metadata retry preserves drafts and blocks failed-source plans.")
    }
}
