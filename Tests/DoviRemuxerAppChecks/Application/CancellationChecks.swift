import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    private static func cancellationTask(_ name: String, source: URL, root: URL, gate: URL? = nil) throws -> JobTask {
        let output = root.appendingPathComponent(name + ".result")
        return try JobTask(kind: "Extract RPU", input: source, sources: [source], outputs: [output], temp: root) { runner, log in
            if let gate {
                _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c",
                    #"echo 'cancellation gate ready'; while [ -e "$1" ]; do /bin/sleep 0.02; done"#, "gate", gate.path]),
                    job: source.lastPathComponent, stage: "Cancellation check", log: log)
            }
            try runner.checkCancellation()
            try Data(name.utf8).write(to: output)
            return [output]
        }
    }

    @MainActor static func checkScopedCancellation(context: RemuxModel, root: URL, sources: [URL]) async throws {
        let queue = JobQueue(), tools = context.tools!, fm = FileManager.default
        let gate = root.appendingPathComponent("cancellation.hold")
        try Data().write(to: gate)
        defer { queue.stopAll(); try? fm.removeItem(at: gate) }
        var completions: [UUID] = []
        let tasks = try [cancellationTask("completed", source: sources[0], root: root),
                         cancellationTask("running", source: sources[0], root: root, gate: gate),
                         cancellationTask("pending", source: sources[1], root: root)]
        let group = try queue.enqueue(tasks, tools: tools) { completions.append($0.id) }
        queue.confirmSubmission(group, in: .remux, message: "Queued")
        try expect(queue.submissionMessage(in: .remux) == nil, "An immediately started batch shows only its progress")
        let unrelated = try queue.enqueue([cancellationTask("unrelated", source: sources[2], root: root)], tools: tools)[0]
        try await waitUntil { group[0].status == .done && group[1].events.contains { $0.message == "cancellation gate ready" } }
        try expect(queue.operations.count == 2 && queue.operations[0].jobs.map(\.id) == [group[1].id, group[2].id],
                   "Each submission has one operation containing only unfinished jobs")
        let local = RemuxModel()
        var tabs = WorkspaceModels(model: local)
        let session = local.session
        queue.session = session
        for reset in [false, true] {
            local.remux.audioLanguages = "test"
            session.add(sources)
            tabs.info.inherit(session)
            tabs.comparison.setInputs(sources, session: session)
            tabs.watcher.folderPath = root.path
            tabs.export.error = "old export"
            tabs.info.error = "old info"
            tabs.clear(model: local, queue: queue, reset: reset)
            try expect(tabs.watcher.folderPath == (reset ? local.configuration.watcherFolder : root.path)
                       && tabs.export.error == nil && tabs.info.error == nil, "Clear preserves Watcher folder and drops old errors")
            try expect(local.session.inputs.isEmpty && tabs.info.comparisonSources.isEmpty
                       && tabs.comparison.comparisonSources.isEmpty && !tabs.watcher.running,
                       "Clear and reset remove shared and local inputs")
            try expect((local.session === session) == !reset && queue.session === local.session
                       && (local.remux.audioLanguages == "test") == !reset,
                       "Only reset restores session defaults and reconnects the queue")
            try expect(queue.active === group[1] && unrelated.status == .waiting,
                       "Clearing tabs preserves running and waiting jobs")
        }
        queue.confirmSubmission([unrelated], in: .hybrid, message: "Queued")
        try expect(queue.submissionMessage(in: .hybrid) == "Queued" && queue.submissionMessage(in: .remux) == nil,
                   "A waiting submission confirms only in its workspace")
        let completedBytes = try Data(contentsOf: group[0].results[0])
        queue.stopOperation(group[0].batchID!)
        try expect(group[1].status == .stopping && group[2].status == .stopped && unrelated.status == .waiting,
                   "Stopping a batch marks its waiting jobs before stopping its process, without touching unrelated work")
        try await waitUntil { !queue.hasWork }
        try expect(queue.submissionMessage(in: .hybrid) == nil, "The confirmation disappears when the waiting job advances")
        try expect(group.map(\.status) == [.done, .stopped, .stopped] && unrelated.status == .done && queue.jobs.count == 4,
                   "Completed and stopped history survives while the next independent submission completes")
        try expect(group[1].hasLogHistory && !group[2].hasLogHistory && !fm.fileExists(atPath: group[2].logURL.path),
                   "Stopped pending jobs have no archive to read or reveal, while started jobs retain theirs")
        let history = try JobLogArchive.tail(group[1].logURL)
        try expect(!fm.fileExists(atPath: group[1].task.outputs[0].path) && !fm.fileExists(atPath: group[2].task.outputs[0].path)
                   && completions.count == 3 && Set(completions).count == 3,
                   "Stopped jobs do not write final output and each terminal transition calls completion once")
        try queue.resume(group[2]); try await waitUntil { !queue.hasWork }
        try expect(group[2].status == .done && completions.filter { $0 == group[2].id }.count == 2,
                   "A stopped pending job retains its snapshot and can run for the first time through Resume")
        try expect(group[2].hasLogHistory && !(try JobLogArchive.tail(group[2].logURL)).isEmpty,
                   "First Resume creates an archive for a previously unstarted job")
        try fm.removeItem(at: gate)
        try queue.resume(group[1]); try await waitUntil { !queue.hasWork }
        try expect(group[1].status == .done && (try Data(contentsOf: group[0].results[0])) == completedBytes,
                   "The interrupted job resumes without changing an already completed result")
        try expect(try JobLogArchive.tail(group[1].logURL).prefix(history.count).map(\.id) == history.map(\.id),
                   "Resuming a started job appends to its existing archive")

        try Data().write(to: gate)
        let first = try queue.enqueue([cancellationTask("single", source: sources[0], root: root, gate: gate)], tools: tools)[0]
        let second = try queue.enqueue([cancellationTask("single-other", source: sources[0], root: root)], tools: tools)[0]
        try await waitUntil { first.events.contains { $0.message == "cancellation gate ready" } }
        queue.stopOperation(first.id)
        try await waitUntil { !queue.hasWork }
        try expect(first.status == .stopped && second.status == .done, "Separate single clicks remain independently stoppable, even for the same source and kind")
        try await checkQueuedWorkingSource(context: context, root: root, source: sources[0])
        print("PASS: scoped batch/single cancellation, actual process exit, unrelated work, callbacks, retained results and Resume")
    }

    @MainActor private static func checkQueuedWorkingSource(context: RemuxModel, root: URL, source: URL) async throws {
        let queue = JobQueue(), tools = context.tools!, manager = FileManager.default
        let ownedRoot = root.appendingPathComponent("queued-source-owner")
        let jobRoot = root.appendingPathComponent("queued-source-working")
        let derived = try { () throws -> URL in
            let owner = try TemporarySourceLease(input: source, root: ownedRoot)
            let derived = owner.folder.appendingPathComponent("Generated.hevc")
            try manager.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: derived)
            return derived
        }()
        defer { queue.stopAll() }
        let read = try JobTask(kind: "Process RPUs", input: source, sources: [derived, source], outputs: [], temp: jobRoot) { _, _ in
            _ = try Data(contentsOf: derived)
            return []
        }
        let jobs = try queue.enqueue([cancellationTask("working-source-blocker", source: source, root: jobRoot), read], tools: tools)
        let pending = jobs[1]
        try expect(pending.status == .waiting, "Cleanup reaches the secondary input before its job starts")
        // A cleanup already in progress captured its protected inputs before this submission.
        try expect(try TemporaryStorage.clean(ownedRoot).skipped == 1 && manager.fileExists(atPath: derived.path),
                   "A newly queued job protects its secondary input in the input's own working directory")
        queue.stop(pending)
        try queue.resume(pending)
        try expect(try TemporaryStorage.clean(ownedRoot).skipped == 1 && manager.fileExists(atPath: derived.path),
                   "Resume renews protection while the job waits for another job")
        try await waitUntil { !queue.hasWork }
        try expect(pending.status == .done && (try TemporaryStorage.clean(ownedRoot).removed) == 1,
                   "The queued file remains readable until completion and can then be cleaned")
    }

    @MainActor static func checkResumeLogArchives(context: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("queue-log-revisions"), manager = FileManager.default, queue = JobQueue()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("repairable.source"), allowed = directory.appendingPathComponent("allowed")
        let gate = directory.appendingPathComponent("hold")
        try Data([0, 0]).write(to: source); try Data().write(to: gate)
        defer { queue.stopAll(); try? manager.removeItem(at: gate) }
        let task = try JobTask(kind: "Generate", input: source, sources: [source], outputs: [], temp: directory,
            acceptingChanges: { $0.identity == $1.identity && $0.size == $1.size }) { _, _ in
            guard FileManager.default.fileExists(atPath: allowed.path) else {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.write(contentsOf: Data([1]))
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: source.path)
                throw DoviRemuxerError("Controlled failure after accepted in-place repair")
            }
            return []
        }
        let job = try queue.enqueue([task], tools: context.tools!)[0]
        try await waitUntil { !queue.hasWork && job.hasLogHistory }
        let original = job.logURL, history = try JobLogArchive.tail(original)
        _ = try queue.enqueue([cancellationTask("log-blocker", source: root.appendingPathComponent("A.2024.mkv"), root: directory, gate: gate)], tools: context.tools!)
        try await waitUntil { queue.active?.events.contains { $0.message == "cancellation gate ready" } == true }
        try queue.resume(job)
        queue.stop(job)
        try expect(job.status == .stopped && job.logURL != original && !manager.fileExists(atPath: original.path)
            && (try JobLogArchive.tail(job.logURL)).map(\.id) == history.map(\.id),
            "Repair changes the working owner, but stopping resumed pending work retains its complete archive")

        _ = try TemporaryStorage.clean(directory)
        let retained = job.events
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 20)], ofItemAtPath: source.path)
        try queue.resume(job)
        try expect(job.status == .waiting && (try JobLogArchive.tail(job.logURL)).map(\.id) == retained.map(\.id),
                   "After working cleanup, a changed source's new archive recovers its retained in-memory tail")
        try Data().write(to: allowed); try manager.removeItem(at: gate)
        try await waitUntil { !queue.hasWork }
        try expect(job.status == .done && (try JobLogArchive.tail(job.logURL)).prefix(retained.count).map(\.id) == retained.map(\.id),
                   "A valid repaired source resumes and appends without losing preceding attempts")

        let conflict = directory.appendingPathComponent("existing.jsonl"), saved = try Data(contentsOf: job.logURL)
        try Data("unrelated".utf8).write(to: conflict)
        let relocation = Result { try JobLogArchive.relocate(job.logURL, to: conflict, recovering: job.events) }
        if case .success = relocation { throw DoviRemuxerError("Archive relocation overwrote an existing destination") }
        try expect(try Data(contentsOf: job.logURL) == saved && Data(contentsOf: conflict) == Data("unrelated".utf8),
                   "Archive relocation preserves both files on a destination conflict")
        print("✓ Queue log archives follow accepted source revisions, survive pending Stop, recover after cleanup and preserve conflicts.")
    }

    @MainActor static func checkExtractionCancellation(context: RemuxModel, root: URL, sources: [URL]) async throws {
        let local = RemuxModel(), queue = JobQueue(), gate = root.appendingPathComponent("extraction-cancellation.hold")
        local.configuration = context.configuration; local.tools = context.tools
        try Data().write(to: gate)
        defer { queue.stopAll(); try? FileManager.default.removeItem(at: gate) }
        let blocker = try queue.enqueue([cancellationTask("extraction-blocker", source: sources[0], root: root, gate: gate)], tools: local.tools!)[0]
        try await waitUntil { blocker.events.contains { $0.message == "cancellation gate ready" } }
        try local.extractRPU([sources[0], sources[1], sources[0]], queue: queue)
        let batch = Array(queue.jobs.suffix(2)), count = queue.jobs.count
        try expect(count == 3 && batch[0].batchID != nil && batch[0].batchID == batch[1].batchID,
                   "Extract RPUs deduplicates sources and groups all newly queued files from one click")
        try local.extractRPU([sources[0], sources[1]], queue: queue)
        try expect(queue.jobs.count == count, "Already queued extraction is not added to a later invocation")
        try local.extractRPU([sources[2]], queue: queue)
        let single = queue.jobs.last!
        queue.stopOperation(batch[0].batchID!)
        try expect(batch.allSatisfy { $0.status == .stopped } && single.status == .waiting && blocker.status == .running,
                   "Cancelling a waiting extraction batch leaves the active process and another extraction alone")
        let availability = local.rpuAvailability(sources, queue: queue)
        try expect(availability[sources[0]] == .missing && availability[sources[1]] == .missing && availability[sources[2]] == .queued,
                   "Extraction badges become actionable again only for cancelled files")
        queue.stop(single)
        try expect(single.status == .stopped && blocker.status == .running, "An individual waiting extraction can be stopped without cancelling the active job")
        queue.stopAll(); try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.count == 4 && queue.jobs.allSatisfy { $0.status == .stopped }, "Stop all preserves waiting extraction history for Resume")
        print("PASS: real extraction scheduling, invocation grouping, deduplication, waiting cancellation and badge recovery")
    }

    @MainActor static func checkQueueLifecycle(context: RemuxModel, root: URL, source: URL) async throws {
        let local = RemuxModel(), queue = JobQueue(), navigation = CheckNavigation()
        local.configuration = context.configuration; local.tools = context.tools
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 800), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); queue.stopAll() }
        window.contentView = NSHostingView(rootView: AppView(model: local, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 })))
        window.orderBack(nil)
        try await drop(local, [source])
        local.remux.format = .mkv; local.remux.createSubfolder = false
        local.remux.outputPath = root.appendingPathComponent("queue-seed-output").path
        try await queue.enqueue(local.submissions(), tools: local.tools!, temp: local.configuration.tempURL,
                          service: local.rpuServiceFor(local.tools!, temp: local.configuration.tempURL))
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.last?.status == .done, "A real mux seeds the queue lifecycle checks")
        try await checkQueue(model: local, queue: queue, root: root, a: source, window: window) { navigation.section = $0 }
        print("PASS: real mux FIFO, immutable snapshots, process-exit ordering, Stop all, Resume and failure continuation")
    }

    @MainActor static func checkCancellationInterface(context: RemuxModel, root: URL, source: URL) async throws {
        let local = RemuxModel(), queue = JobQueue(), navigation = CheckNavigation()
        local.configuration = context.configuration; local.tools = context.tools
        let watcher = WatcherModel(configuration: local.configuration)
        let gate = root.appendingPathComponent("footer-cancellation.hold")
        try Data().write(to: gate)
        let job = try queue.enqueue([cancellationTask("footer", source: source, root: root, gate: gate)], tools: local.tools!)[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 800), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { watcher.stop(); window.close(); queue.stopAll(); try? FileManager.default.removeItem(at: gate) }
        window.contentView = NSHostingView(rootView: AppView(model: local, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), watcher: watcher))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { job.events.contains { $0.message == "cancellation gate ready" } }
        try await Task.sleep(for: .milliseconds(100))
        guard NSApp.isActive && window.isKeyWindow else {
            queue.stopAll(); try await waitUntil { !queue.hasWork }
            print("SKIP: Queue/footer clicks require an active macOS desktop"); return
        }
        for section in [AppSection.remux, .info, .settings, .queue] {
            try await select(section, window: window, navigation: navigation)
            guard let stop = controlElement(window.contentView!, title: "Stop extraction", role: .button),
                  let queue = windowControl(window, title: "Queue", role: .button) else {
                throw DoviRemuxerError("Global extraction control disappeared in " + section.title)
            }
            let frame = controlFrame(stop)
            try expect(frame.width > 0 && frame.minX - window.frame.minX < 24 && frame.maxX < controlFrame(queue).minX,
                       "The Stop icon stays at the left of the footer after switching workspaces")
        }
        let title = "Extract RPU · " + source.lastPathComponent
        try await pressControl(title, in: window, role: .button)
        try await waitUntil { controlElement(window.contentView!, title: source.path) != nil }
        let detail = controlFrame(controlElement(window.contentView!, title: source.path)!)
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: detail.midX, y: detail.midY)))
        try await Task.sleep(for: .milliseconds(50))
        try expect(controlElement(window.contentView!, title: source.path) != nil, "Clicking selectable details does not collapse the card")
        try await pressControl(title, in: window, role: .button)
        try await waitUntil { controlElement(window.contentView!, title: source.path) == nil }
        // The padded edge belongs to the card, outside the disclosure/header button.
        let header = controlFrame(controlElement(window.contentView!, title: title, role: .button)!)
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: header.minX - 6, y: header.midY)))
        try await waitUntil { controlElement(window.contentView!, title: source.path) != nil }
        try expect(controlElement(window.contentView!, title: "Input") != nil, "Card padding expands the actual job details")
        let folder = root.appendingPathComponent("empty-watch-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        watcher.folderPath = folder.path; watcher.start(local)
        try expect(watcher.running && watcher.error == nil, "The independent lightweight watcher starts")
        try await select(.settings, window: window, navigation: navigation)
        // AppKit exposes this native menu by role, without its visible SwiftUI label.
        try await waitUntil { controlElement(window.contentView!, role: .menuButton) != nil }
        // Native menus run an event-tracking loop; schedule keyboard navigation through it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            for keyCode: UInt16 in [125, 125, 36] {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let key = keyCode == 36 ? "\r" : String(UnicodeScalar(NSDownArrowFunctionKey)!)
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: keyCode == 36 ? [] : .function, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            }
        }
        try await pressControl(in: window, role: .menuButton)
        try await waitUntil { !watcher.running }
        try expect(job.status == .running, "Choosing Stop watcher from the footer menu leaves extraction running")
        try await waitUntil { controlElement(window.contentView!, title: "Stop extraction", role: .button) != nil }
        try await pressControl("Stop extraction", in: window, role: .button)
        try await waitUntil { job.status == .stopped }
        try expect(controlElement(window.contentView!, title: "Stop extraction", role: .button) == nil,
                   "The footer button stops the real process from Settings and disappears after completion")
        try await select(.queue, window: window, navigation: navigation)
        try await pressControl(title, in: window, role: .button)
        try await pressControl("Resume", in: window, role: .button)
        try await waitUntil { job.events.filter { $0.message == "cancellation gate ready" }.count == 2 }
        try expect(controlElement(window.contentView!, title: source.path) != nil, "Resume does not toggle the disclosure")
        try await pressControl("Stop", in: window, role: .button)
        try await waitUntil { job.status == .stopped }
        try expect(controlElement(window.contentView!, title: source.path) != nil, "The embedded Stop button does not toggle the disclosure")
        print("PASS: native Queue card/header clicks, global Stop across workspaces and scoped multi-operation menu")
    }

    @MainActor static func checkCancelledRPUProcessing(context: RemuxModel, root: URL, source: URL) async throws {
        let local = RemuxModel(), queue = JobQueue(), fm = FileManager.default
        local.configuration = context.configuration; local.tools = context.tools
        let model = InfoModel(configuration: local.configuration, comparison: true)
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        let inputs = (0..<3).map { root.appendingPathComponent("cancel-compare-\($0).bin") }
        for input in inputs { try fm.copyItem(at: fixture, to: input) }
        model.setInputs(inputs, session: local.session)
        model.tab = .information; model.comparisonTrim = 0; model.frameIndex = 0
        for input in inputs.dropFirst() { model.setComparisonShift("0", source: input) }
        let gate = root.appendingPathComponent("processing-cancellation.hold")
        try Data().write(to: gate)
        let blocker = try queue.enqueue([cancellationTask("processing-blocker", source: source, root: root, gate: gate)], tools: local.tools!)[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); model.cancel(); queue.stopAll(); try? fm.removeItem(at: gate) }
        // A pending export can reserve a file already published during an earlier attempt.
        let export = try JobTask(kind: "Export", input: source, sources: [source], outputs: [inputs[2]], temp: root) { _, _ in [] }
        let conflicting = try queue.enqueue([export], tools: local.tools!)[0]
        model.processRPUs(context: local, queue: queue)
        try expect(queue.jobs.map(\.id) == [blocker.id, conflicting.id] && !model.processing && model.error?.contains(inputs[2].path) == true,
                   "A conflict on the last donor rejects the entire Process RPUs batch")
        queue.remove(conflicting)
        model.processRPUs(context: local, queue: queue)
        let jobs = Array(queue.jobs.suffix(2))
        try expect(jobs.count == 2 && jobs[0].batchID != nil && jobs[0].batchID == jobs[1].batchID,
                   "Process RPUs groups all donor-pair tasks from one click")
        window.contentView = NSHostingView(rootView: RPUComparisonView(info: model, context: local, queue: queue))
        window.orderBack(nil)
        // Let the view's automatic refresh settle while processing is still pending.
        try await Task.sleep(for: .milliseconds(300))
        queue.stopOperation(jobs[0].batchID!)
        try await Task.sleep(for: .milliseconds(400))
        try expect(!model.processing && !model.busy && model.comparison.isEmpty && local.logs.isEmpty
                   && jobs.allSatisfy { $0.status == .stopped } && blocker.status == .running,
                   "Stopping Process RPUs must not automatically restart the same work through preview refresh")
        local.rpuRevision += 1
        try await Task.sleep(for: .milliseconds(300))
        try expect(!model.busy && model.comparison.isEmpty && local.logs.isEmpty,
                   "An unrelated cache update must not restart cancelled comparison processing")
        try queue.resume(jobs[0])
        try expect(model.processing, "Resuming from Queue marks comparison processing as active again")
        model.processRPUs(context: local, queue: queue)
        try expect(queue.jobs.count == 3, "An active resumed job prevents duplicate Process RPUs submissions")
        queue.stop(jobs[0])
        try expect(!model.processing, "Stopping the resumed pending job clears the processing state")
        model.processRPUs(context: local, queue: queue)
        queue.stop(blocker)
        try await waitUntil { !queue.hasWork && !model.busy && model.frameReports.count == 2 }
        try expect(model.comparison.count == 3 && model.error == nil && queue.jobs.suffix(2).allSatisfy { $0.status == .done },
                   "Explicitly retrying Process RPUs completes the batch and updates the selected preview")
        print("PASS: grouped Process RPUs, cancellation without automatic restart, and explicit retry with preview refresh")
    }
}
