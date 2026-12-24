import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxWorkingKinds(context: RemuxModel, asset: MediaAsset, root: URL) async throws {
        let workspace = RemuxWorkspace(configuration: context.configuration)
        guard let tools = context.tools else { throw DoviRemuxerError("Missing tools") }
        var plans: [URL: RemuxPlan] { workspace.displayPlanning.result?.plans ?? [:] }
        let raw = root.appendingPathComponent("replacement2.hevc")
        let external = try await Task.detached {
            try Inspector(tools: tools, temp: root).inspect(raw, runner: ToolRunner(timeout: 30))
        }.value
        var source = RemuxSource(url: asset.url)
        source.asset = asset; source.status = .ready
        source.tracks = asset.tracks.map { track in var value = track; value.selected = false; return value }
        var video = external.tracks.first { $0.kind == .video }!
        video.selected = true; video.dvProfile = 8
        source.tracks.append(video)
        workspace.items = [source]; workspace.rpu.enabled = false; workspace.format = .auto; workspace.keepAttachments = false
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.muxMKV], "Auto MP4 with added raw video exposes the large Mux MKV destination")
        workspace.outputPath = root.appendingPathComponent("Working outputs").path
        workspace.createSubfolder = true
        workspace.items[0].title = "Selected title"
        let excluded = RemuxSource(url: root.appendingPathComponent("Unchecked.mkv")); excluded.selected = false
        workspace.items.insert(excluded, at: 0)
        await workspace.refreshPreviews()
        let locations = workspace.workingLocations(plans)
        try expect(locations.count == 1 && locations[0].source == raw
                   && locations[0].output.path == root.appendingPathComponent("Working outputs/Selected title").path,
                   "Working-file display follows selected external video and the actual title subfolder, ignoring unchecked sources")
        workspace.items.removeFirst()
        workspace.format = .mkv
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules).isEmpty, "MKV with unchanged raw video needs no Mux MKV destination")
        workspace.items[0].customRules.insert(.container); workspace.items[0].format = .mp4
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.muxMKV], "A source MP4 override exposes Mux MKV despite shared MKV")
        workspace.items[0].asset = nil
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.muxMKV], "Explicit source MP4 keeps its destination before metadata is ready")
        workspace.items[0].customRules.insert(.rpu); workspace.items[0].rpu.enabled = true
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.baseHEVC, .hybridHEVC, .muxMKV] && workspace.diskAllocations.count == 4,
                   "A source Fix RPU override exposes and budgets all video intermediates before analysis")
        workspace.items[0].customRules.remove(.rpu)
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.muxMKV] && workspace.diskAllocations.count == 1,
                   "Resetting to disabled shared Fix RPU ignores the retained inactive source value")
        workspace.rpu.enabled = true; workspace.items[0].rpu.enabled = false; workspace.items[0].customRules.insert(.rpu)
        await workspace.refreshPreviews()
        try expect(workspace.workingKinds(plans, rules: workspace.rules) == [.muxMKV] && workspace.diskAllocations.count == 1,
                   "Sources overriding shared Fix RPU off do not expose or budget its intermediates")
        workspace.items[0].selected = false
        try expect(workspace.workingKinds(plans, rules: workspace.rules).isEmpty && workspace.diskAllocations.isEmpty, "Unselected sources have no working destinations or disk estimates")

        workspace.items[0].selected = true; workspace.items[0].asset = asset
        workspace.items[0].customRules.remove(.rpu); workspace.rpu.enabled = false
        let request = try workspace.items[0].request(rules: workspace.rules)
        try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            do {
                _ = try RemuxJob(tools: tools, runner: runner).run(request) { event in
                    if event.stage == LogStage.mux && event.level == .command { runner.cancel() }
                }
                throw DoviRemuxerError("Expected interruption before MP4 mux")
            } catch is CancellationError {}
        }.value
        var reads = 0
        func read(_ plan: RemuxPlan) throws -> [WorkingFileKind: FileStamp] {
            reads += 1
            return try plan.request.cachedWorkingFiles(tools: tools)
        }
        let first = RemuxWorkingFileStatus([try request.plan()], pendingSources: 0, read: read)
        let ready = first.statuses
        try expect(ready[.muxMKV]?.state == .verified && ready[.muxMKV]?.help.contains("1/1") == true,
                   "A reusable Remux working file has a verified label")
        var other = request; other.options.filename += "-other"
        let partial = RemuxWorkingFileStatus([try request.plan(), try other.plan()], pendingSources: 0, previous: first, read: read).statuses
        try expect(reads == 2, "Adding a second plan only reads its own checkpoints")
        try expect(partial[.muxMKV]?.state == .review && partial[.muxMKV]?.help.contains("1/2") == true,
                   "Partial batch reuse is marked for review and reports its source count")
        let pending = RemuxWorkingFileStatus([try request.plan()], pendingSources: 1, read: read).statuses
        try expect(pending[.muxMKV]?.state == .review && pending[.baseHEVC] == nil,
                   "Unread selected sources prevent both all-ready and not-needed labels")
        try expect(RemuxWorkingFileStatus([try other.plan()], pendingSources: 0, read: read).statuses[.muxMKV] == nil,
                   "Unmatched job settings do not advertise reusable media")
        var mkv = other; mkv.options.format = .mkv
        let unnecessary = RemuxWorkingFileStatus([try mkv.plan()], pendingSources: 0, read: read).statuses
        try expect([WorkingFileKind.baseHEVC, .hybridHEVC, .muxMKV].allSatisfy { unnecessary[$0]?.state == .notNeeded },
                   "A normal MKV remux needs none of the configurable video intermediates")
        let mixed = RemuxWorkingFileStatus([try mkv.plan(), try other.plan()], pendingSources: 0, read: read).statuses
        try expect(mixed[.muxMKV] == nil && mixed[.baseHEVC]?.state == .notNeeded,
                   "A working destination stays enabled while any selected source needs it")
    }
}
