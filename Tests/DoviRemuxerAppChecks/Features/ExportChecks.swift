import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkExport(_ export: ExportModel, context: RemuxModel, queue: JobQueue, root: URL, a: URL, b: URL,
                                      window: NSWindow, navigation: CheckNavigation) async throws {
        try checkExportTrackFilters(a)
        try await checkExportWorkflow(export, context: context, queue: queue, root: root, a: a, b: b)
        try await select(.export, window: window, navigation: navigation)
        try await waitUntil { controlElement(window.contentView!, title: "Sources: 2") != nil }
        try await snapshot(window, name: "export-sources")
        export.items[0].tracksExpanded = true
        try await snapshot(window, name: "export-tracks")
        let options = export.options
        export.options.kinds = [.hevc]; export.options.layers = [.combined]
        try await snapshot(window, name: "export-hevc-default")
        try await pressControl("BL", in: window)
        try await waitUntil { export.options.layers == [.combined, .base] }
        try await pressControl("EL", in: window)
        try await waitUntil { export.options.layers == Set(HEVCLayer.allCases) }
        try await snapshot(window, name: "export-hevc")
        try await pressControl("Full HEVC", in: window)
        try await waitUntil { export.options.layers == [.base, .enhancement] }
        try await pressControl("BL", in: window)
        try await waitUntil { export.options.layers == [.enhancement] }
        try await pressControl("EL", in: window)
        try await waitUntil { export.options.kinds.isEmpty }
        try await pressControl("Full HEVC", in: window)
        try await waitUntil { export.options.kinds == [.hevc] && export.options.layers == [.combined] }
        try await pressControl("PGS", in: window, role: .checkBox)
        try await waitUntil { export.options.kinds == [.hevc, .topsubs] && export.options.topsubsOutput == .imagesAndSUP && controlElement(window.contentView!, title: "PGS Max Y") != nil }
        window.setContentSize(NSSize(width: 1050, height: 900))
        try await snapshot(window, name: "export-pgs")
        try await pressControl("Topsubs", in: window, role: .checkBox)
        try await waitUntil { export.options.topsubsOutput == .sup && controlElement(window.contentView!, title: "PGS Max Y") == nil }
        try await pressControl("PGS", in: window, role: .checkBox)
        try await waitUntil { export.options.kinds.contains(.topsubs) && export.options.topsubsOutput == .imagesAndSUP }
        try await pressControl("PGS", in: window, role: .checkBox)
        try await waitUntil { export.options.kinds == [.hevc] }
        try await pressControl("SUP", in: window, role: .checkBox)
        try await waitUntil { export.options.kinds == [.hevc, .topsubs] && export.options.topsubsOutput == .sup }
        window.setContentSize(NSSize(width: 1200, height: 900))
        export.options.kinds = [.edl]
        try await snapshot(window, name: "export-metadata-video")
        try expect(controlElement(window.contentView!, title: "Fallback FPS") == nil, "Known video frame rates do not show a manual fallback field")
        let cuts = root.appendingPathComponent("Cuts.txt")
        try "0\n25\n50\n".write(to: cuts, atomically: true, encoding: .utf8)
        try expect(export.add([cuts], context: context), "Export accepts a standalone cuts list")
        try await waitUntil { !export.busy && controlElement(window.contentView!, title: "Fallback FPS") != nil }
        try await snapshot(window, name: "export-metadata-fallback")
        export.remove(cuts)
        export.options.kinds = [.png, .edl]
        let automaticPictures = export.automaticPictures
        export.automaticPictures = true
        try await snapshot(window, name: "export-png-automatic")
        export.automaticPictures = false
        try await snapshot(window, name: "export-png-manual")
        export.automaticPictures = automaticPictures
        export.options = options
        let saved = export.items.map(\.trackIDs), selected = export.items.map(\.url)
        try await select(.info, window: window, navigation: navigation)
        context.session.add([b])
        try await select(.export, window: window, navigation: navigation)
        try expect(export.items.map(\.trackIDs) == saved && export.items.map(\.url) == selected, "Navigation preserves independent Export selections")
        context.remux.clear(); export.clear(); context.session.recursive = false
        try expect(export.add([root.appendingPathComponent("one")], context: context), "Export accepts folders")
        try await waitUntil { !export.busy && context.remux.items.count == 1 }
        try expect(export.items.count == 1, "A folder with one direct input uses the same source list without scanning children")
        try await pressControl("Subfolders", in: window)
        try await waitUntil { context.session.recursive }
        try expect(!export.busy && export.items.count == 1, "Subfolders only affects later drops")
        try expect(export.add([root.appendingPathComponent("one")], context: context), "Export accepts the folder again")
        try await waitUntil { !export.busy && export.items.count == 2 }
        try await select(.remux, window: window, navigation: navigation)
        try expect(context.session.recursive && context.remux.items.map(\.url) == export.items.map(\.url),
                   "Export's folder discoveries and subfolder preference reach inactive Remux through the shared list")
        try await pressControl("Subfolders", in: window)
        try await waitUntil { !context.busy }
        try await select(.info, window: window, navigation: navigation)
        try expect(!context.session.recursive && windowControl(window, title: "Subfolders").flatMap { controlAttribute($0, "accessibilityValue") } as? String == "Disabled",
                   "Info displays the subfolder choice changed in Remux")
        try await select(.export, window: window, navigation: navigation)
        try expect(export.items.count == 2 && !export.busy, "Changing Subfolders keeps the Export list")
        try expect(export.add([root.appendingPathComponent("one")], context: context), "Export accepts a shallow drop of the same folder")
        try await waitUntil { !export.busy }
        try expect(export.items.count == 2, "Dropping the folder again adds files without removing nested sources")
        print("PASS: global Subfolders across Export, Remux and Info without inactive-view scans")
    }

    @MainActor static func checkExportTrackFilters(_ source: URL) throws {
        let model = ExportModel(configuration: Configuration())
        var audioEN = Track(source: source, index: 1, kind: .audio, codec: "aac"); audioEN.language = "eng"
        var audioPL = Track(source: source, index: 2, kind: .audio, codec: "aac"); audioPL.language = "pol"
        var srtEN = Track(source: source, index: 3, kind: .subtitles, codec: "mov_text"); srtEN.language = "eng"
        var srtPL = Track(source: source, index: 4, kind: .subtitles, codec: "subrip"); srtPL.language = "pol"
        var pgs = Track(source: source, index: 5, kind: .subtitles, codec: "hdmv_pgs_subtitle"); pgs.language = "pol"
        var item = ExportSource(url: source)
        item.asset = MediaAsset(url: source, tracks: [audioEN, audioPL, srtEN, srtPL, pgs])
        model.items = [item]
        model.options.audioLanguages = ExportLanguages(["pl"])
        model.options.srtLanguages = ExportLanguages(["pl"])
        model.options.topsubsLanguages = ExportLanguages(["pl"])
        model.applyFilters(source: source)
        try expect(model.items[0].trackIDs == [audioPL.id, srtPL.id, pgs.id], "All three track groups follow their canonical language filters")
        model.options.srtLanguages.all = true
        try expect(model.items[0].trackIDs == [audioPL.id, srtEN.id, srtPL.id, pgs.id], "SRT filter edits preserve matching audio and PGS selections")
        model.items[0].trackIDs.remove(pgs.id)
        model.options.audioLanguages = ExportLanguages(["en"])
        try expect(model.items[0].trackIDs == [audioEN.id, srtEN.id, srtPL.id], "A manual PGS exception does not block automatic audio filter changes")
        model.applyFilters(source: source, kind: .srt)
        try expect(!model.items[0].trackIDs.contains(pgs.id), "Restoring SRT preserves manual PGS choices")
        model.items[0].selected = false
        model.applyFiltersToAll(.topsubs)
        try expect(model.items[0].trackIDs.contains(pgs.id), "Applying PGS to all restores that group even on an unchecked source")
        model.applyFilters(source: source)
        try expect(model.items[0].trackIDs == [audioEN.id, srtEN.id, srtPL.id, pgs.id], "Apply restores the latest filters for every group")

        model.items[0].trackIDs.remove(audioEN.id)
        for typed in [["e"], [], ["p"], ["pl"]] { model.options.audioLanguages = ExportLanguages(typed) }
        try expect(model.items[0].trackIDs.isDisjoint(with: [audioEN.id, audioPL.id]) && !model.items[0].followsFilters(model.options, kind: .mp3),
                   "Typing a language does not replace a manual choice of no audio")
        model.items[0].trackIDs.insert(audioPL.id)
        model.options.audioLanguages = ExportLanguages(["en"])
        try expect(model.items[0].trackIDs.isDisjoint(with: [audioPL.id]) && model.items[0].trackIDs.contains(audioEN.id),
                   "Selecting the filtered tracks by hand follows the filters again")

        audioEN.sourceTitle = "Commentary"
        model.items[0].asset?.tracks[0] = audioEN
        model.applyFilters(source: source, kind: .mp3)
        try expect(!model.items[0].trackIDs.contains(audioEN.id), "Export filters skip commentary audio")
        model.options.skipCommentary.audio = false
        try expect(model.items[0].trackIDs.contains(audioEN.id), "Turning the setting off updates sources that follow the filters")
    }

    @MainActor static func checkExportFilterAction(_ export: ExportModel, context: RemuxModel, window: NSWindow) async throws {
        let savedOptions = export.options, savedItems = export.items
        defer { export.options = savedOptions; export.items = savedItems }
        let source = export.items[0].url, audio = export.items[0].tracks(for: .mp3)
        let label = "Use filters for " + source.lastPathComponent
        let sectionLabel = "Restore Audio filters for " + source.lastPathComponent
        func trackLabel(_ track: Track) -> String {
            "Export \(track.displayName), track \(track.index) from \(source.lastPathComponent)"
        }
        let firstTrackLabel = trackLabel(audio[0]), secondTrackLabel = trackLabel(audio[1])
        export.options.kinds = [.mp3]; export.options.audioLanguages.all = true
        for item in export.items { export.applyFilters(source: item.url) }
        export.items[0].tracksExpanded = true
        try await waitUntil {
            [firstTrackLabel, secondTrackLabel].allSatisfy {
                controlElement(window.contentView!, title: $0, role: .checkBox) != nil
            }
        }
        window.makeKeyAndOrderFront(nil)
        try await snapshot(window, name: "export-filters-matching")
        let selection = controlElement(window.contentView!, title: "Export " + source.lastPathComponent)!
        let firstTrack = controlElement(window.contentView!, title: firstTrackLabel)!
        try expect(abs(controlFrame(selection).minX - controlFrame(firstTrack).minX) < 2,
                   "Expanded track rows stay at the card's left edge")
        try expect(controlElement(window.contentView!, title: sectionLabel) == nil,
                   "A matching section hides its reset")
        try expect(controlElement(window.contentView!, title: label) == nil,
                   "Matching filters do not show a source-wide reset")
        try await pressControl(secondTrackLabel, in: window)
        try await waitUntil { export.items[0].trackIDs == [audio[0].id] }
        var filter = ExportLanguages(["pl"])
        export.options.audioLanguages = filter
        try expect(export.items[0].trackIDs == [audio[0].id] && export.items[1].trackIDs.isEmpty,
                   "Filter edits preserve manual exceptions and update matching sources")
        try await pressControl(sectionLabel, in: window)
        try await waitUntil { export.items[0].trackIDs == [audio[1].id] }
        try await waitUntil {
            controlElement(window.contentView!, title: label) == nil && controlElement(window.contentView!, title: sectionLabel) == nil
        }
        try expect(export.items[0].tracksExpanded, "Applying current filters preserves disclosure")
        try await pressControl(firstTrackLabel, in: window)
        try await waitUntil { export.items[0].trackIDs.count == 2 }
        try await pressControl(firstTrackLabel, in: window)
        try await waitUntil { controlElement(window.contentView!, title: label) == nil }
        filter.all = true; export.options.audioLanguages = filter
        try expect(export.items[0].trackIDs == Set(audio.map(\.id)) && !export.items[1].trackIDs.isEmpty,
                   "Manually restoring matching tracks resumes following the filters without a stored mode")
        try await pressControl(secondTrackLabel, in: window)
        try await waitUntil { export.items[0].trackIDs == [audio[0].id] }
        filter.all = false; export.options.audioLanguages = filter
        let manual = export.items[0].trackIDs
        try expect(controlElement(window.contentView!, title: "Analyze") == nil,
                   "Metadata no longer needs a manual Analyze action")
        export.analyzeSelected(context: context)
        try expect(!export.busy && export.items[0].trackIDs == manual, "Refresh preserves manual tracks without rereading ready data")
        try await pressControl("Tracks for " + source.lastPathComponent, in: window)
        try await waitUntil { !export.items[0].tracksExpanded }
        try await snapshot(window, name: "export-filters-custom-collapsed")
        try expect(controlElement(window.contentView!, title: label) != nil && controlElement(window.contentView!, title: "Custom") == nil,
                   "Collapsed custom tracks show a source-wide reset without a redundant Custom badge")
        try await pressControl(label, in: window)
        try await waitUntil { export.items[0].trackIDs == [audio[1].id] }
        try await waitUntil { controlElement(window.contentView!, title: label) == nil }
        try expect(!export.items[0].tracksExpanded, "The header resets filters without opening the editor")
        print("PASS: native matching/custom filter actions, manual exceptions, unchanged refresh and stable header layout")
    }

    @MainActor static func checkExportWorkflow(_ export: ExportModel, context: RemuxModel, queue: JobQueue, root: URL, a: URL, b: URL) async throws {
        try await waitUntil { !export.busy }
        export.clear()
        context.session.remove(context.session.infoInputs)
        context.session.add([a, b])
        try expect(export.add([a], context: context), "Export accepts the main source alone")
        try await waitUntil { !export.busy }
        try expect(context.session.inputs == [a, b], "One Export source preserves the secondary source for other views")
        export.options.kinds = [.mp3, .png, .rpu]
        export.options.audioLanguages.all = true; export.applyFilters(source: a)
        let audio = export.items[0].tracks(for: .mp3)
        try expect(audio.count == 2, "Fixture has two audio tracks")
        export.items[0].trackIDs = [audio[1].id]
        try expect(export.add([b], context: context), "A second source appends to the list")
        try await waitUntil { !export.busy }
        try expect(export.items.count == 2 && export.items.allSatisfy { $0.status == .ready }, "All Export sources are inspected")
        try expect(export.items[0].trackIDs == [audio[1].id] && export.items[1].trackIDs.count == 1, "Appending preserves manual choices and applies filters only to the new source")
        let calls = commandCount(context)
        try expect(export.add([a, b], context: context), "Sources can be refreshed")
        try await waitUntil { !export.busy }
        try expect(export.items[0].trackIDs == [audio[1].id] && commandCount(context) == calls,
                   "Refreshing unchanged inputs preserves manual choices and reuses metadata without processes")
        export.options.audioLanguages.all = false; export.options.audioLanguages.languages = ["pl"]
        try expect(export.items[0].trackIDs == [audio[1].id] && export.items[1].trackIDs.isEmpty, "Language filters preserve manual sources and update automatic sources with canonicalized codes")
        let bAudio = export.items[1].tracks(for: .mp3)[0]
        export.items[1].trackIDs = [bAudio.id]
        export.options.srtLanguages.all.toggle()
        try expect(export.items[0].trackIDs == [audio[1].id] && export.items[1].trackIDs == [bAudio.id], "Subtitle filters preserve manual audio choices in all files")
        export.options.sampleSeconds = 0.2
        export.outputPath = root.appendingPathComponent("gui-export").path
        let count = queue.jobs.count
        export.submit(context: context, queue: queue)
        export.options.kinds = [.cuts]; export.items[0].trackIDs = []
        try await waitUntil { !export.submitting && !queue.hasWork }
        let jobs = Array(queue.jobs.dropFirst(count))
        try expect(jobs.count == 2 && jobs.allSatisfy { $0.status == .done && $0.task.kind == "Export" } && jobs[0].batchID == jobs[1].batchID && jobs[0].batchID != nil,
                   "Multiple sources create sequential successful jobs: \(jobs.map { $0.error ?? $0.status.rawValue })")
        try expect(jobs.allSatisfy { $0.results.filter { $0.pathExtension == "mp3" }.count == 1 && $0.results.contains { $0.pathExtension == "png" } },
                   "Queued snapshots preserve each source's manual selection after form edits")
        try expect(jobs.allSatisfy { !$0.results.contains { $0.pathExtension == "bin" } && $0.events.contains { $0.level == .warning && $0.message.contains("RPU") } }, "Non-DV AVC skips only unavailable RPU with a reason")
        export.options.kinds = [.mp3]; export.options.sampleSeconds = nil
        export.items[0].trackIDs = [audio[1].id]; export.items[1].selected = false
        export.outputPath = root.appendingPathComponent("gui-export-one").path
        try expect(export.plans.count == 1 && export.canRun(tools: context.tools), "A single selected source uses the same planning path")
        let blocker = try JobTask(kind: "Test", input: b, sources: [], outputs: [], temp: export.resolvedOptions().tempDirectory) { runner, _ in
            while true {
                try runner.checkCancellation()
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        let holding = try queue.enqueue([blocker], tools: context.tools!)[0]
        defer { queue.stop(holding) }
        let previous = queue.jobs.count
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.submitting && queue.waitingCount == 1 }
        let queuedPlan = try export.planningInput.read(estimates: false)
        try expect(export.outputJobStatuses(queuedPlan)[a] == .waiting && !export.canRun(tools: context.tools, planning: queuedPlan),
                   "The submitted Export shows its queue status and prevents duplicate submission while its output is reserved")
        let output = queue.jobs.last!.task.outputs[0]
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let withDirectory = try export.planningInput.read(estimates: false)
        try expect(export.outputJobStatuses(withDirectory)[a] == .waiting && !withDirectory.canSubmit,
                   "Creating the output directory keeps the Export associated with its queued job")
        do {
            let workspace = try TaskWorkspace(input: a, kind: "export", root: export.resolvedOptions().tempDirectory, runner: ToolRunner(), log: { _ in })
            var staged: URL?
            let publication = Result {
                try workspace.stage("Tracks", inputs: [a], settings: "full", outputs: [output]) { files in
                    staged = files[0]
                    try Data("exported track".utf8).write(to: files[0])
                    try FileManager.default.copyItem(at: files[0], to: output)
                }
            }
            guard case .failure = publication, let staged else { throw DoviRemuxerError("Expected the unrelated file to block publication") }
            let occupied = try export.planningInput.read(estimates: false)
            try expect(export.outputJobStatuses(occupied)[a] == nil && !occupied.canSubmit,
                       "A foreign file at a reserved path remains a conflict even when it contains identical bytes")
            try FileManager.default.removeItem(at: output)
            // Recreate the state after the rename and before the publication checkpoint is committed.
            try FileManager.default.moveItem(at: staged, to: output)
            let publishing = try export.planningInput.read(estimates: false)
            try expect(export.outputJobStatuses(publishing)[a] == .waiting && !publishing.canSubmit,
                       "The reservation still shows the job status while its verified output is being published")
            try FileManager.default.removeItem(at: output)
        }
        queue.stop(holding)
        try await waitUntil { !export.submitting && !queue.hasWork }
        try expect(queue.jobs.count == previous + 1 && queue.jobs.last?.status == .done && queue.jobs.last?.results.count == 1 && queue.jobs.last?.batchID == nil,
                   "One selected source exports exactly its chosen track without a batch group")
        queue.remove(holding)
        export.items[0].selected = false
        try expect(!export.canRun(tools: context.tools) && export.plans.isEmpty, "No selected sources cannot start")
        export.items[0].selected = true; export.items[1].selected = true
        let changed = root.appendingPathComponent("Changed.2024.mkv")
        try FileManager.default.copyItem(at: a, to: changed)
        try expect(export.add([changed], context: context), "Another source appends")
        try await waitUntil { !export.busy }
        let index = export.items.firstIndex { $0.url == changed }!
        export.items[index].trackIDs = []
        let date = try FileStamp(changed).modified.addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: changed.path)
        let resets = { context.logs.filter { $0.source == changed && $0.stage == "Export" && $0.level == .warning && $0.message.contains("Track selection was reset") }.count }
        try expect(resets() == 0, "The first metadata read resets nothing")
        try expect(export.add([changed], context: context), "A changed input can be refreshed")
        try await waitUntil { !export.busy }
        try expect(export.items.first { $0.url == changed }?.trackIDs == [] && resets() == 0, "Manual choices survive a new date on the same tracks")
        let intact = try Data(contentsOf: changed)
        try Data("Being rewritten".utf8).write(to: changed)
        _ = export.add([changed], context: context)
        try await waitUntil { !export.busy }
        try expect(export.items.first { $0.url == changed }?.status == .failed, "A file being rewritten cannot be read")
        try intact.write(to: changed)
        _ = export.add([changed], context: context)
        try await waitUntil { !export.busy }
        try expect(export.items.first { $0.url == changed }?.status == .ready
                   && export.items.first { $0.url == changed }?.trackIDs == [] && resets() == 0, "Manual choices survive a failed read of the same tracks")
        func dropAudio(_ file: URL) throws {
            let replacement = root.appendingPathComponent("replacement.mkv")
            _ = try ToolRunner(timeout: 20).run(ToolCommand(context.tools!["ffmpeg"], ["-v", "error", "-y", "-i", a.path, "-map", "0:v:0", "-map", "0:a:0",
                "-c", "copy", replacement.path]), job: "Export checks", stage: "Fixture")
            _ = try FileManager.default.replaceItemAt(file, withItemAt: replacement)
        }
        try dropAudio(changed)
        let selection = export.items.map(\.selected), queued = queue.jobs.count
        for index in export.items.indices { export.items[index].selected = export.items[index].url == changed }
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.submitting }
        try expect(export.error?.contains("Track selection was reset") == true && queue.jobs.count == queued, "Run stops when changed tracks discard manual choices")
        export.error = nil
        for (index, value) in selection.enumerated() { export.items[index].selected = value }
        try expect(export.items.first { $0.url == changed }?.followsFilters(export.options) == true && export.items.first { $0.url == a }?.trackIDs == [audio[1].id],
                   "Refreshing a changed input resets its rules and preserves another source's manual choices")
        try expect(resets() == 1, "Resetting manual choices leaves one Export warning in the log: \(resets())")
        export.remove(changed)
        try expect(export.items.count == 2 && export.status == "Sources: 2", "Removing a source immediately updates the footer count")
        print("PASS: unified Export selections, filters, metadata reuse, changed sources and real queued exports")
    }
}
