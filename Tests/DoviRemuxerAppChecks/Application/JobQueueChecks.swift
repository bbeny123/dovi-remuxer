import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension JobQueue {
    func enqueue(_ plans: [(input: URL, plan: Result<RemuxPlan, Error>)], tools: Tools, temp: URL, service: RPUService, batchID: UUID? = nil) throws {
        try enqueue(plans.map { JobTask(input: $0.input, plan: $0.plan, tools: tools, temp: temp, service: service) }, tools: tools, batchID: batchID)
    }
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkQueue(model: RemuxModel, queue: JobQueue, root: URL, a: URL, window: NSWindow, switchSection: (AppSection) -> Void) async throws {
        let fm = FileManager.default
        let hold = root.appendingPathComponent("gate.hold"), trace = root.appendingPathComponent("gate.events")
        try Data().write(to: hold)
        defer { queue.stopAll(); try? fm.removeItem(at: hold) }
        var configuration = model.configuration
        configuration.tools["mkvmerge"] = root.appendingPathComponent("gate-mkvmerge.py").path
        let tools = try Tools(configuration: configuration)
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        model.remux.clear()
        try await drop(model, [a])
        model.remux.format = .mkv; model.remux.createSubfolder = false
        model.remux.items[0].filename = "Captured-one"; model.remux.items[0].title = "Captured title"
        model.remux.outputPath = root.appendingPathComponent("controlled-one").path
        try await queue.enqueue(model.submissions(), tools: tools, temp: configuration.tempURL, service: service)
        let first = queue.jobs.last!, original = first.value!
        try await waitUntil { fm.fileExists(atPath: trace.path) }
        try await waitUntil { first.events.contains { $0.level == .tool && $0.message.contains("controlled tool output") } }
        let conflicting = try await model.submissions(queue: queue)
        if case .failure(let conflict) = conflicting.first?.plan {
            try expect(conflict is RemuxConflict, "A queued Remux output is still reserved before publication")
        } else { throw DoviRemuxerError("Remux planning missed an unpublished queued output") }
        model.remux.items[0].filename = "Captured-two"; model.remux.outputPath = root.appendingPathComponent("controlled-two").path
        try await queue.enqueue(model.submissions(), tools: tools, temp: configuration.tempURL, service: service)
        let second = queue.jobs.last!
        let secondConflict = try await model.submissions(queue: queue)
        model.remux.items[0].filename = "Removed-waiting"; model.remux.outputPath = root.appendingPathComponent("controlled-three").path
        try await queue.enqueue(model.submissions(), tools: tools, temp: configuration.tempURL, service: service)
        let third = queue.jobs.last!
        try expect(first.status == .running && second.status == .waiting && third.status == .waiting, "Exactly one heavy job runs")
        let count = queue.jobs.count
        do {
            try queue.enqueue([(original.request.asset.url, .success(original))], tools: tools, temp: configuration.tempURL, service: service)
            throw DoviRemuxerError("Duplicate destination must be rejected")
        } catch { try expect(queue.jobs.count == count, "Collision rejection is atomic") }
        // A waiting job could otherwise read a movie replaced by an earlier one.
        let other = root.appendingPathComponent("B.2023.mp4")
        let overwriting = try JobTask(kind: "Export", input: other, sources: [other], outputs: [a], temp: root) { _, _ in [] }
        do { try queue.enqueue([overwriting], tools: tools); throw NSError(domain: "A job may overwrite a queued job's source", code: 1) }
        catch let error as DoviRemuxerError { try expect(error.message.contains(a.path) && queue.jobs.count == count, "An output cannot replace a pending job's source") }
        switchSection(.settings)
        try await Task.sleep(for: .milliseconds(50))
        switchSection(.export)
        try await drop(model, [a])
        try expect(first.status == .running && queue.active?.id == first.id && !model.busy, "Input inspection runs beside heavy execution")
        switchSection(.remux)
        try await settle(window.contentView!)
        let submittedIDs = queue.jobs.map(\.id)
        model.remux.clear()
        try await settle(window.contentView!)
        try expect(queue.jobs.map(\.id) == submittedIDs && first.status == .running, "Clearing the Remux source list preserves active and waiting jobs")
        try await drop(model, [a])
        model.remux.items[0].title = "Changed after enqueue"; model.remux.items[0].filename = "Changed after enqueue"
        model.configuration.tools["mkvmerge"] = "/changed-after-enqueue"
        try expect(first.value?.request.options.title == "Captured title" && first.value?.output == original.output && second.value?.request.options.filename == "Captured-two", "Active and waiting requests are immutable snapshots")
        try expect(first.tools["mkvmerge"] == tools["mkvmerge"] && model.tools?["mkvmerge"] != first.tools["mkvmerge"], "Enqueued tool paths stay captured")
        switchSection(.queue)
        try await settle(window.contentView!)
        guard let split = firstView(NSSplitView.self, in: window.contentView!, where: { !$0.isVertical }) else { throw DoviRemuxerError("Shared log splitter missing") }
        // Keep the row used for pinning visible after navigating through different editor layouts.
        split.setPosition(split.bounds.height - 250, ofDividerAt: 0)
        try await snapshot(window, name: "queue-active")
        guard let prior = queue.jobs.first(where: { $0.status == .done }), let priorOutput = prior.value?.output else {
            throw DoviRemuxerError("Completed remux fixture missing")
        }
        func checkPinnedLog() async throws {
            let pasteboard = NSPasteboard.general
            let changeCount = pasteboard.changeCount
            try await pressControl("Copy log", in: window)
            try await waitUntil { pasteboard.changeCount != changeCount }
            let copied = pasteboard.string(forType: .string) ?? ""
            try expect(copied.contains(priorOutput.path) && !copied.contains("controlled tool output"),
                       "The log panel shows the pinned completed remux while a different job runs")
        }
        try await pressControl("Completed · Collapsed", in: window, role: .button)
        try await waitUntil { controlElement(window.contentView!, title: "Completed · Expanded", role: .button) != nil }
        try await checkPinnedLog()
        try await snapshot(window, name: "queue-pinned")
        queue.move(third, by: -1)
        try expect(queue.jobs.suffix(2).map(\.id) == [third.id, second.id] && queue.active?.id == first.id, "A waiting job moves ahead of another one")
        queue.move(third, by: -1)
        try expect(queue.jobs.suffix(2).map(\.id) == [third.id, second.id], "A waiting job does not move past the running one")
        queue.move(third, by: 1)
        queue.stop(first)
        try expect(first.status == .stopping && queue.jobs.contains { $0.id == first.id }, "Stopping retains the job and waits for process exit")
        try await waitUntil { first.status == .stopped && queue.active?.id == second.id }
        let running = second.value!
        var previews: [URL: Result<RemuxPlan, Error>] = [
            a: conflicting[0].plan,
            other: secondConflict[0].plan,
            priorOutput: .failure(RemuxConflict(destination: priorOutput))
        ]
        queue.restoreReleasedOutputs(in: &previews, plans: [a: original, other: running, priorOutput: prior.value!])
        guard case .success = previews[a], case .failure = previews[other], case .failure = previews[priorOutput] else {
            throw DoviRemuxerError("Only released reservations should clear while refreshing the preview")
        }
        try await waitUntil { ((try? String(contentsOf: trace, encoding: .utf8)) ?? "").components(separatedBy: "start ").count == 3 }
        try await checkPinnedLog()
        let lifecycle = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
        try expect(lifecycle.count == 3 && lifecycle[0].hasPrefix("start ") && lifecycle[1].hasPrefix("exit ") && lifecycle[2].hasPrefix("start "), "Next heavy process starts only after the stopped one exits: \(lifecycle)")
        queue.removeWaiting()
        try expect(!queue.jobs.contains { $0.id == third.id } && second.status == .running, "Remove waiting leaves the running job alone")
        queue.remove(prior)
        try expect(!queue.jobs.contains { $0.id == prior.id } && fm.fileExists(atPath: priorOutput.path), "Removing history retains output files")
        try queue.enqueue([(original.request.asset.url, .success(try changed(original, root: root, name: "Never-started")))], tools: tools, temp: configuration.tempURL, service: service)
        let pending = queue.jobs.last!
        queue.stopAll()
        try expect(pending.status == .stopped && queue.jobs.contains { $0.id == pending.id }, "Stop all retains pending work as stopped before cancelling the process")
        try await waitUntil { !queue.hasWork }
        try expect(second.status == .stopped && queue.jobs.contains { $0.id == second.id }, "Stop all retains stopped history")
        let panel = SharedLogPanel(model: model, queue: queue, selection: .constant(.current), collapsed: .constant(false), followMode: .constant(.following))
        try expect(panel.job?.id == second.id, "The current log stays on the interrupted job, not on one that never started")
        let before = try JobLogArchive.tail(first.logURL)
        try expect(before.contains { $0.level == .command } && before.contains { $0.level == .tool && $0.message.contains("controlled tool output") }, "Per-job archive includes commands and external tool output")
        try expect(before.allSatisfy { [first.input.lastPathComponent, original.output.lastPathComponent].contains($0.job) }, "Concurrent inspection does not mix into job logs")
        try fm.removeItem(at: hold)
        try queue.resume(first)
        try await waitUntil { !queue.hasWork }
        try expect(first.status == .done && fm.fileExists(atPath: original.output.path), "Stopped snapshot resumes independently of edited form")
        try Data().write(to: root.appendingPathComponent("gate.fail-once"))
        let bad = root.appendingPathComponent("bad.mkv")
        try queue.enqueue([(bad, .failure(DoviRemuxerError("Unreadable input"))),
                           (original.request.asset.url, .success(try changed(original, root: root, name: "Tool-error"))),
                           (original.request.asset.url, .success(try changed(original, root: root, name: "After-error")))], tools: tools, temp: configuration.tempURL, service: service, batchID: UUID())
        let invalid = queue.jobs[queue.jobs.count - 3], failing = queue.jobs[queue.jobs.count - 2], after = queue.jobs.last!
        try await waitUntil { !queue.hasWork }
        try expect(invalid.status == .failed && failing.status == .failed && after.status == .done, "Input/tool failures are recorded and the next film completes")
        try queue.resume(failing)
        try await waitUntil { !queue.hasWork }
        try expect(failing.status == .done && fm.fileExists(atPath: failing.value!.output.path), "A failed mux can resume with captured parameters")
        try await snapshot(window, name: "queue-history")
        let resumed = try JobLogArchive.tail(first.logURL)
        try expect(resumed.filter { $0.stage == "Queue" && $0.level == .stage }.count == 2 && resumed.prefix(before.count).map(\.id) == before.map(\.id), "Resume appends to the same log, preserving old events")
        try expect(!fm.fileExists(atPath: pending.value!.output.path), "Stopped waiting task never writes its output")
        model.configuration.tools.removeValue(forKey: "mkvmerge")
        let unfinished = queue.jobs.filter { $0.status != .done }.map(\.id)
        queue.removeCompleted()
        try expect(!unfinished.isEmpty && queue.jobs.map(\.id) == unfinished && fm.fileExists(atPath: after.value!.output.path),
                   "Clearing completed jobs keeps stopped and failed ones and every output")
        switchSection(.remux)
        try await checkGenericTasks(model, queue: queue, root: root, source: a, tools: tools)
        try await checkResumeWithUnavailableTemp(root: root, source: a, tools: tools)
        try await checkFailedLogWrite(root: root, source: a, tools: tools)
        try await checkQuitConfirmation(root: root, source: a, tools: tools)
        try await checkSharedDestinationRemoval(root: root, configuration: configuration)
    }

    @MainActor private static func checkGenericTasks(_ model: RemuxModel, queue: JobQueue, root: URL, source a: URL, tools: Tools) async throws {
        let fm = FileManager.default
        let copy = root.appendingPathComponent("generic-job-copy.mkv")
        let task = try JobTask(kind: "Export", input: a, sources: [a], outputs: [copy], temp: root) { runner, sink in
            _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/cp"), [a.path, copy.path]), job: a.lastPathComponent, stage: "copy", log: sink)
            return [copy]
        }
        try queue.enqueue([task], tools: tools)
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.last?.status == .done && queue.jobs.last?.results == [copy] && fm.contentsEqual(atPath: a.path, andPath: copy.path), "Queue executes and records results of non-remux tasks")
        try expect(model.session.history.contains { $0.url.lastPathComponent == copy.lastPathComponent }, "Queue results are available in session source menus")
        let snapshot = try JobTask(kind: "Export", input: copy, sources: [copy], outputs: [], temp: root) { _, _ in [] }
        let stamp = try FileStamp(copy), bytes = try Data(contentsOf: copy)
        try bytes.write(to: copy, options: .atomic)
        try fm.setAttributes([.modificationDate: stamp.modified], ofItemAtPath: copy.path)
        do {
            _ = try snapshot.run(ToolRunner(), { _ in })
            throw DoviRemuxerError("Changed task source should fail")
        } catch let error as DoviRemuxerError {
            try expect(error.message.contains("changed"), "Queued snapshots reject replaced inputs even with unchanged bytes and timestamp")
        }
    }

    @MainActor private static func checkQuitConfirmation(root: URL, source: URL, tools: Tools) async throws {
        let queue = JobQueue(), delegate = AppDelegate()
        delegate.queue = queue
        try expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow, "An idle app quits without asking")
        try await checkQuitWithUnsavedEdits(delegate, root: root)
        let task = try JobTask(kind: "Export", input: source, sources: [source], outputs: [], temp: root) { runner, sink in
            _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sleep"), ["30"]), job: "input", stage: "Export", log: sink)
            return []
        }
        let job = try queue.enqueue([task], tools: tools)[0]
        defer { queue.stopAll() }
        SimulatedFocus.alertAnswer = .alertSecondButtonReturn
        let shown = SimulatedFocus.alertsShown
        try expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel && SimulatedFocus.alertsShown == shown + 1 && job.status == .running,
                   "Cancelling the quit confirmation keeps the queue running")

        let model = RemuxModel()
        model.configuration.tempDirectory = root.appendingPathComponent("quit-storage").path
        model.configuration.cleanTempOnExit = true
        model.directories = DirectorySession(configuration: model.configuration)
        delegate.model = model
        let owner = try TemporarySourceLease(input: source, root: model.directories.workingDirectory).folder
        SimulatedFocus.alertAnswer = .alertFirstButtonReturn
        try expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater, "Quitting waits for the running tool")
        try expect(FileManager.default.fileExists(atPath: owner.path), "Working files stay until the tool ends")
        try await waitUntil { !FileManager.default.fileExists(atPath: owner.path) }
        try expect(job.status == .stopped && FileManager.default.fileExists(atPath: source.path),
                   "Quitting stops the job, then cleans working files and keeps the source")
    }
    @MainActor private static func checkQuitWithUnsavedEdits(_ delegate: AppDelegate, root: URL) async throws {
        let file = root.appendingPathComponent("Quit edits.srt"), subtitles = SubtitleModel()
        try "1\n00:00:01,000 --> 00:00:02,000\nText\n".write(to: file, atomically: true, encoding: .utf8)
        _ = subtitles.acceptDrop([file], session: SourceSession(configuration: Configuration()))
        try await waitUntil { !subtitles.anyLoading && !subtitles.busy }
        delegate.subtitles = subtitles
        func quit(answer: NSApplication.ModalResponse) -> (reply: NSApplication.TerminateReply, asked: Bool) {
            SimulatedFocus.alertAnswer = answer
            let shown = SimulatedFocus.alertsShown
            return (delegate.applicationShouldTerminate(NSApp), SimulatedFocus.alertsShown > shown)
        }
        let source = subtitles.sources[0]
        try expect(quit(answer: .alertSecondButtonReturn) == (.terminateNow, false), "Unedited subtitles quit without asking")
        source.setText("Edited", cueID: 0)
        try expect(quit(answer: .alertSecondButtonReturn) == (.terminateCancel, true), "Unsaved subtitle edits can cancel quitting")
        try expect(quit(answer: .alertFirstButtonReturn) == (.terminateNow, true), "Unsaved subtitle edits can be discarded")
        try subtitles.export(source, to: root.appendingPathComponent("Quit edits.Edited.srt"))
        try expect(quit(answer: .alertSecondButtonReturn) == (.terminateNow, false), "Exported subtitle edits quit without asking")
        source.setText("Edited again", cueID: 0)
        try expect(quit(answer: .alertSecondButtonReturn) == (.terminateCancel, true), "Edits made after an export ask again")

        let window = testWindow(200, 100, styleMask: [.titled, .closable])
        window.contentView = NSHostingView(rootView: Color.clear.background(WindowTitlebar(leading: AnyView(EmptyView()), trailing: AnyView(EmptyView()))))
        let appDelegate = NSApp.delegate
        NSApp.delegate = delegate
        defer { NSApp.delegate = appDelegate; window.close() }
        window.orderFront(nil); window.contentView?.layoutSubtreeIfNeeded()
        SimulatedFocus.alertAnswer = .alertSecondButtonReturn
        window.performClose(nil)
        try expect(window.isVisible, "Cancelling keeps the window with its unsaved edits open")
        delegate.subtitles = nil
    }
    /// Raw HEVC for MP4 keeps a prepared MKV that every entry with the same destination can resume from.
    @MainActor private static func checkSharedDestinationRemoval(root: URL, configuration original: Configuration) async throws {
        var configuration = original
        configuration.tools.removeValue(forKey: "mkvmerge")
        configuration.tempDirectory = root.appendingPathComponent("shared-destination").path
        let tools = try Tools(configuration: configuration), rules = BatchRules(configuration: configuration)
        let source = root.appendingPathComponent("replacement.HEVC"), output = root.appendingPathComponent("shared-destination-output")
        let (plan, prepared) = try await Task.detached {
            var request = rules.request(for: try Inspector(tools: tools, temp: rules.tempDirectory).inspect(source, runner: ToolRunner(timeout: 20)), subtitles: [])
            request.options.format = .mp4; request.options.outputDirectory = output
            let interrupted = ToolRunner(timeout: 20)
            do {
                _ = try RemuxJob(tools: tools, runner: interrupted).run(request) { event in
                    if event.stage == LogStage.mux && event.level == .command { interrupted.cancel() }
                }
                throw DoviRemuxerError("Expected interruption before MP4 mux")
            } catch is CancellationError {}
            guard let file = try request.cachedWorkingFiles(tools: tools)[.muxMKV] else { throw DoviRemuxerError("Missing prepared MKV") }
            return (try request.plan(), URL(fileURLWithPath: file.path))
        }.value
        let queue = JobQueue()
        defer { queue.stopAll() }
        let blocker = try JobTask(kind: "Export", input: source, sources: [source], outputs: [], temp: root) { runner, sink in
            _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sleep"), ["30"]), job: "blocker", stage: "Export", log: sink)
            return []
        }
        try queue.enqueue([blocker], tools: tools)
        let entries = try (0..<2).map { _ in
            let job = try queue.enqueue([JobTask(input: source, plan: .success(plan), tools: tools, temp: configuration.tempURL)], tools: tools)[0]
            queue.stop(job)
            return job
        }
        queue.remove(entries[0])
        await queue.pendingRemuxCleanup?.value
        try expect(FileManager.default.fileExists(atPath: prepared.path), "Removing one entry keeps the files that another entry can resume from")
        queue.remove(entries[1])
        await queue.pendingRemuxCleanup?.value
        try expect(!FileManager.default.fileExists(atPath: prepared.path), "Removing the last entry deletes its prepared video")
        queue.stopAll()
        try await waitUntil { !queue.hasWork }
    }
    @MainActor private static func checkFailedLogWrite(root: URL, source: URL, tools: Tools) async throws {
        let queue = JobQueue()
        let task = try JobTask(kind: "Export", input: source, sources: [source], outputs: [], temp: root) { _, sink in
            // A file size limit makes only the archive write fail, like a full disk.
            let handler = signal(SIGXFSZ, SIG_IGN)
            var limit = rlimit()
            getrlimit(RLIMIT_FSIZE, &limit)
            var full = limit; full.rlim_cur = 1
            setrlimit(RLIMIT_FSIZE, &full)
            sink(LogEvent(job: "input", stage: "Export", level: .stage, message: "Not archived"))
            setrlimit(RLIMIT_FSIZE, &limit); signal(SIGXFSZ, handler)
            return []
        }
        let job = try queue.enqueue([task], tools: tools)[0]
        try await waitUntil { !queue.hasWork }
        let archive = try JobLogArchive.tail(job.logURL)
        try expect(job.status == .done && job.events.contains { $0.message == "Not archived" }
                   && !archive.contains { $0.message == "Not archived" } && archive.last?.level == .warning,
                   "A failed log write leaves a warning and a readable archive without failing the finished job")
    }
    @MainActor private static func checkResumeWithUnavailableTemp(root: URL, source: URL, tools: Tools) async throws {
        let fm = FileManager.default, queue = JobQueue()
        let temp = root.appendingPathComponent("resume-storage"), saved = root.appendingPathComponent("resume-storage-saved")
        let allowed = root.appendingPathComponent("resume-allowed")
        let task = try JobTask(kind: "Export", input: source, sources: [source], outputs: [], temp: temp) { _, _ in
            guard FileManager.default.fileExists(atPath: allowed.path) else { throw DoviRemuxerError("Controlled first failure") }
            return []
        }
        let job = try queue.enqueue([task], tools: tools)[0]
        try await waitUntil { !queue.hasWork }
        try expect(job.status == .failed, "Resume fixture must start as a failed job")
        try fm.moveItem(at: temp, to: saved)
        try Data().write(to: temp)
        defer {
            if fm.fileExists(atPath: saved.path) { try? fm.removeItem(at: temp); try? fm.moveItem(at: saved, to: temp) }
        }
        let before = queue.jobs.map(\.id), originalError = job.error
        var rejected = false
        do { try queue.resume(job) } catch { rejected = true }
        try expect(rejected, "Resume must reject unavailable storage")
        try expect(queue.jobs.map(\.id) == before && job.status == .failed && job.error == originalError,
                   "Failed storage acquisition must preserve the job, history order and error")
        try fm.removeItem(at: temp); try fm.moveItem(at: saved, to: temp)
        try Data().write(to: allowed)
        try queue.resume(job)
        try await waitUntil { !queue.hasWork }
        try expect(job.status == .done && queue.jobs.count == 1, "Preserved job must resume once storage is available")
    }
    private static func changed(_ original: RemuxPlan, root: URL, name: String) throws -> RemuxPlan {
        var request = original.request
        request.options.filename = name; request.options.outputDirectory = root.appendingPathComponent("queue-output")
        return try request.plan()
    }
    @MainActor static func checkArchive(_ root: URL, input: URL, tools: Tools) throws {
        let task = try JobTask(kind: "Analyze", input: input, sources: [input], outputs: [], temp: root) { _, _ in [] }
        let live = QueuedJob(task: task, tools: tools, batchID: nil, logDirectory: root)
        live.status = .running
        let start = LogEvent(job: "input", stage: "Analyze", level: .stage, message: "Starting")
        live.append([start])
        live.append((0...LogTail.limit).map {
            LogEvent(job: "input", stage: "Analyze", level: .tool, message: "Frame \($0)", tool: "cm_analyze", detailedOnly: true)
        })
        try expect(live.log.events(for: .compact).map(\.id) == [start.id] && live.log.events(for: .detailed).count == LogTail.limit,
                   "Switching live log modes preserves Compact history during long analysis")

        let url = root.appendingPathComponent("archive-check/events.jsonl")
        let archive = try JobLogArchive(url)
        let events = (0..<12_030).map { LogEvent(job: "input.mkv", stage: "mux", level: .command, message: "full command \($0)", tool: "mkvmerge", displayMessage: "short \($0)") }
        for event in events { archive.append(event) }
        try archive.checkWriting()
        let tail = try JobLogArchive.tail(url, limit: 137)
        guard tail.map(\.id) == events.suffix(137).map(\.id), tail.last?.time == events.last?.time,
              tail.last?.displayMessage == "short 12029", tail.last?.message == "full command 12029",
              try JobLogArchive.tail(url).count == 10_000 else { throw DoviRemuxerError("Archive tail must preserve full events and enforce the display limit") }
        let hidden = LogEvent(job: "input.mkv", stage: "Analyze", level: .tool, message: String(repeating: "x", count: 70_000), tool: "cm_analyze", detailedOnly: true)
        let quoted = LogEvent(job: "input.mkv", stage: "Analyze", level: .warning, message: #"Literal "detailedOnly":true"#)
        archive.append(quoted)
        archive.append(hidden)
        try archive.checkWriting()
        let compact = try JobLogArchive.tail(url, limit: 138, mode: .compact)
        try expect(compact.map(\.id) == tail.map(\.id) + [quoted.id] && (try JobLogArchive.tail(url, limit: 1)).last?.id == hidden.id,
                   "Detailed records spanning chunks must not displace Compact history")
    }
}
