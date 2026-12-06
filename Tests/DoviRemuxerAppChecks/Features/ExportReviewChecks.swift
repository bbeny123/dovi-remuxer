import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkExportReview(context: RemuxModel, root: URL, sources: [URL]) async throws {
        context.configuration.logCollapsed = true
        let export = ExportModel(configuration: context.configuration)
        export.options.kinds = [.srt, .mp3, .topsubs]
        export.outputPath = root.appendingPathComponent("export-review").path
        let queue = JobQueue(), navigation = CheckNavigation()
        navigation.section = .export
        context.session.add(sources)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AppView(model: context, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), export: export))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await waitUntil { NSApp.isActive && window.isKeyWindow && export.items.count == 2 && !export.busy }
        try await waitUntil { export.items.allSatisfy { $0.status == .ready } && !context.analysis.busy }
        try expect(controlElement(window.contentView!, title: "Analyze", role: .button) == nil,
                   "Shared metadata loads automatically without a manual Analyze action")
        let count = context.logs.filter { $0.level == .command }.count
        export.items[1].selected = false
        export.inherit(context)
        try expect(!export.busy && export.items[1].status == .ready,
                   "Unchecking a source retains its shared metadata")
        try expect(context.logs.filter { $0.level == .command }.count == count,
                   "Completed metadata is reused when inclusion changes")
        export.items[1].selected = true
        try await pressControl("Tracks for " + sources[1].lastPathComponent, in: window)
        try expect(export.items[1].tracksExpanded && !export.needsDetection,
                   "Expanding ready tracks preserves the shared result")

        export.options.kinds = [.png]
        export.items[0].status = .failed; export.items[0].error = "Earlier metadata analysis failed."
        try expect(!export.canRun(tools: context.tools), "A known analysis error requires retry before Run")
        try await waitUntil { controlElement(window.contentView!, title: "Retry analysis for " + sources[0].lastPathComponent) != nil }
        try await pressControl("Retry analysis for " + sources[0].lastPathComponent, in: window)
        try await waitUntil { !export.busy && export.items[0].status == .ready && export.items[0].error == nil }
        try expect(export.items[1].status == .ready && queue.jobs.isEmpty,
                   "The failed-source Retry action retries metadata without requiring track export or starting jobs")

        try await pressControl("Commands", in: window)
        try await waitUntil { controlElement(window.contentView!, title: "Copy commands for " + sources[0].lastPathComponent) != nil }
        let pasteboard = NSPasteboard.general
        let previousCopy = pasteboard.changeCount
        try await pressControl("Copy all Export commands", in: window)
        try await waitUntil { pasteboard.changeCount != previousCopy }
        let copied = pasteboard.string(forType: .string) ?? ""
        try expect(copied.contains("# " + sources[0].lastPathComponent) && copied.contains("# " + sources[1].lastPathComponent) && copied.contains("ffmpeg"),
                   "Copy all Export commands includes commands grouped by selected file: \(copied)")
        let savedTools = context.tools
        context.tools = nil
        try expect(!export.canRun(tools: context.tools), "Export blocks submission without tools even with ready metadata")
        try await waitUntil { controlElement(window.contentView!, title: "Check the tool paths in Settings", role: .button) != nil }
        guard let run = controlElement(window.contentView!, title: "Run / resume") else { throw DoviRemuxerError("Missing Run button") }
        try expect(controlAttribute(run, "isAccessibilityEnabled") as? Bool == false, "Missing tools disable the native Export Run button")
        context.tools = savedTools
        export.options.kinds = [.srt, .mp3, .topsubs]

        try await checkExportFilterAction(export, context: context, window: window)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 2)], ofItemAtPath: sources[0].path)
        try expect(export.needsDetection, "Changing the source invalidates previously ready metadata")
        export.inherit(context)
        try await waitUntil { !export.busy }
        try expect(!export.needsDetection && export.items[0].stamp == (try? FileStamp(sources[0])), "Automatic analysis refreshes changed source metadata and updates its stamp")


        export.options.kinds = [.png]; export.automaticPictures = false; export.pictureTimes = "bad-time"
        try expect(export.settingsError != nil && export.previews.isEmpty && !export.canRun(tools: context.tools),
                   "An invalid global timestamp blocks Run without duplicating the error per source")
        try expect(export.items.allSatisfy { $0.error == nil && $0.status == .ready }, "Global form errors do not invalidate metadata")
        export.pictureTimes = "99"
        try expect(export.settingsError == nil && export.plans.allSatisfy { (try? $0.1.get().warnings.count) == 1 },
                   "PNG timestamps past each source duration are source warnings, not global errors")
        try expect(export.noOutputs && !export.canRun(tools: context.tools), "An entirely skipped export cannot start")
        try await waitUntil { controlElement(window.contentView!, title: "No outputs to export") != nil }
        let duration = export.items[0].asset?.duration
        export.items[0].asset?.duration = nil; export.pictureTimes = "33%"; export.items[1].selected = false
        try expect(export.noOutputs && !export.canRun(tools: context.tools), "Percentage PNG without duration blocks an otherwise empty export")
        export.items[1].selected = true
        try expect(!export.noOutputs && export.canRun(tools: context.tools), "A skipped source does not block another source with outputs")
        export.items[0].asset?.duration = duration
        export.pictureTimes = "0, 33%"
        try expect(export.plans.allSatisfy { (try? $0.1.get().items.count) == 2 }, "Mixed PNG times and percentages resolve for each source")
        export.pictureTimes = "0"
        let output = try export.plans[0].1.get().outputs[0]
        try await waitUntil {
            (try? export.currentPlanning?.previews[sources[0]]?.get().outputs) == [output]
                && export.canRun(tools: context.tools, planning: export.currentPlanning)
        }
        export.submit(context: context, queue: queue)
        export.cancel()
        try await waitUntil { !export.submitting }
        try expect(queue.jobs.isEmpty && export.error == nil, "Cancelling Export preflight for ready sources leaves the queue unchanged")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Existing output".utf8).write(to: output)
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.submitting }
        try expect(queue.jobs.isEmpty, "Run rechecks an output that appeared after planning")
        try await waitUntil {
            if case .failure(let error) = export.currentPlanning?.previews[sources[0]] { return error is RemuxConflict }
            return false
        }
        try expect(!export.canRun(tools: context.tools) && export.error == nil, "An existing output blocks Run without a footer conflict")
        if case .failure(let error) = export.previews[sources[0]] { try expect(error is RemuxConflict, "Conflict belongs to the source") }
        else { throw DoviRemuxerError("Existing output did not invalidate its source") }
        export.items[0].selected = false
        try expect(export.canRun(tools: context.tools), "Deselecting the conflicting source allows the other export")
        if case .failure(let error) = export.previews[sources[0]] { try expect(error is RemuxConflict, "An unchecked source still displays its existing-output conflict") }
        else { throw DoviRemuxerError("Unchecked source lost its existing-output conflict") }
        let tools = context.tools!
        let pending = try export.previews[sources[1]]!.get()
        let reservation = try JobTask(kind: "Export", input: pending.input, sources: [], outputs: pending.outputs,
                                      temp: pending.options.tempDirectory) { runner, _ in
            while true {
                try runner.checkCancellation()
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        export.submit(context: context, queue: queue)
        let existing = try queue.enqueue([reservation], tools: tools)[0]
        defer { queue.stop(existing) }
        try expect(!export.canRun(tools: context.tools) && export.error == nil, "An output reserved by a queued job invalidates its source without a footer error")
        try await waitUntil { !export.submitting }
        try expect(queue.jobs.map(\.id) == [existing.id], "Export must preserve a conflicting reservation added after Run takes its planning snapshot")
        queue.stopAll()
        try await waitUntil { queue.active == nil }
        for job in queue.jobs { queue.remove(job) }
        export.options.kinds = [.hevc]; export.options.layers = []
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.submitting }
        try expect(!export.canRun(tools: context.tools) && export.noOutputs && queue.jobs.isEmpty && export.error == nil,
                   "HEVC without variants produces no empty jobs or global error")
        export.options.kinds = []
        try expect(export.settingsError != nil && export.previews.isEmpty, "No export types is one global form error")

        navigation.section = .remux
        try await waitUntil { !context.busy && context.remux.items.count == 2 }
        context.remux.sampleSeconds = -1
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "Invalid shared Remux Sample belongs to the footer, not individual source plans")
        try await waitUntil { controlElement(window.contentView!, title: "Sample duration must be a positive number of seconds") != nil }
        context.remux.sampleSeconds = nil
        try expect(context.remux.settingsError == nil, "Correcting shared Sample clears its validation error")
        let temporaryPath = context.remux.tempPath
        context.remux.tempPath = sources[0].path
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "An unavailable explicit working directory is one global error and blocks Remux")
        context.remux.tempPath = temporaryPath
        try expect(context.remux.settingsError == nil, "Restoring working storage clears its global error")
        navigation.section = .export
        export.options.kinds = [.png]; export.automaticPictures = false; export.pictureTimes = "0"
        export.outputPath = root.appendingPathComponent("export-run-analysis").path
        let unread = root.appendingPathComponent("Unread.2025.mkv")
        try FileManager.default.copyItem(at: sources[0], to: unread)
        context.session.add([unread])
        try await waitUntil { !export.busy && export.items.contains { $0.url == unread && $0.status == .ready } }
        for item in export.items { item.selected = item.url == unread }
        try expect(export.canRun(tools: context.tools), "A newly analyzed selected movie can start")
        try await pressControl("Run / resume", in: window)
        try await waitUntil { !export.busy && !queue.hasWork && !queue.jobs.isEmpty }
        try expect(export.items.first { $0.url == unread }?.status == .ready && queue.jobs.last?.status == .done,
                   "Run queues a successful real PNG export using shared metadata")
        try expect(context.logs.contains { $0.source == unread && $0.level == .command && $0.tool == "ffprobe" }
                   && !context.logs.contains { $0.source == unread && $0.tool == "dovi_tool" },
                   "The preparatory analysis uses metadata tools without extracting RPU")

        let originalPNG = queue.jobs.last!.results[0], savedPNG = try FileStamp(originalPNG)
        export.pictureTimes = "0, 0.2"
        try expect(export.canRun(tools: context.tools), "A published PNG can stay selected while adding another timestamp")
        let previousCount = queue.jobs.count
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.submitting && !queue.hasWork }
        try expect(try queue.jobs.count == previousCount + 1 && queue.jobs.last?.status == .done
                   && queue.jobs.last?.results.count == 2 && FileStamp(originalPNG) == savedPNG,
                   "Incremental Export keeps the verified PNG and writes the new one")
        try Data(contentsOf: originalPNG).write(to: originalPNG, options: .atomic)
        try expect(!export.canRun(tools: context.tools), "Replacing the output invalidates the GUI checkpoint")
        export.pictureTimes = "0"

        let conflict = root.appendingPathComponent("UnreadConflict.2025.mkv")
        try FileManager.default.copyItem(at: sources[0], to: conflict)
        context.session.add([conflict])
        try await waitUntil { !export.busy && export.items.contains { $0.url == conflict && $0.status == .ready } }
        for item in export.items { item.selected = item.url == conflict }
        let expected = try ExportPlan(input: conflict, asset: export.items.first { $0.url == unread }?.asset, options: export.resolvedOptions()).outputs[0]
        let sentinel = Data("Existing output".utf8)
        try FileManager.default.createDirectory(at: expected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sentinel.write(to: expected)
        let queued = queue.jobs.count
        export.submit(context: context, queue: queue)
        try await waitUntil { !export.busy && export.items.first { $0.url == conflict }?.status == .ready }
        try expect(queue.jobs.count == queued && !export.canRun(tools: context.tools) && export.error == nil,
                   "An output conflict discovered during Run remains a source error and queues nothing")
        try expect(try Data(contentsOf: expected) == sentinel, "Run preflight preserves the existing PNG")

        context.session.remove([conflict])
        let remuxUnread = root.appendingPathComponent("UnreadRemux.2025.mkv")
        try FileManager.default.copyItem(at: sources[0], to: remuxUnread)
        context.session.add([remuxUnread])
        context.remux.outputPath = root.appendingPathComponent("remux-run-analysis").path
        navigation.section = .remux
        try await waitUntil { !context.busy && context.remux.items.contains { $0.url == remuxUnread && $0.status == .ready } }
        for item in context.remux.items { item.selected = item.url == remuxUnread }
        await context.remux.refreshPreviews()
        try await waitUntil { context.remux.currentPlanning != nil }
        try expect(context.canRun, "Remux can prepare an unread selected movie at Run")
        let prepared = try await context.prepareSubmissions()
        try expect(prepared.count == 1 && (try? prepared[0].plan.get()) != nil
                   && context.remux.items.first { $0.url == remuxUnread }?.status == .ready,
                   "Remux Run prepares a valid plan after reading missing metadata")
        print("PASS: Export per-source analysis, PNG percentages, source conflicts, no-op HEVC and global Export/Remux validation")
    }
}
