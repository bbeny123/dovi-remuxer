import Foundation
import Observation
import Synchronization
import DoviRemuxerCore

enum JobStatus: String {
    case waiting = "Waiting", running = "Running", stopping = "Stopping"
    case done = "Completed", failed = "Error", stopped = "Stopped"
    var active: Bool { self == .running || self == .stopping }

    var title: String {
        switch self {
        case .waiting: localized("Waiting")
        case .running: localized("Running")
        case .stopping: localized("Stopping")
        case .done: localized("Completed")
        case .failed: localized("Error")
        case .stopped: localized("Stopped")
        }
    }
}

@MainActor @Observable final class QueuedJob: Identifiable {
    let id = UUID()
    let task: JobTask
    var input: URL { task.input }
    let tools: Tools
    let batchID: UUID?
    let added = Date()
    var logDirectory: URL
    var status = JobStatus.waiting
    var progress: StageProgress?
    var stage = localized("Waiting to start")
    var error: String?
    private(set) var log = LogTail()
    var events: [LogEvent] { log.events }
    var logURL: URL { logDirectory.appendingPathComponent("\(id.uuidString).jsonl") }
    // Events arrive after the archive opens, and completed jobs retain a tail.
    var hasLogHistory: Bool { !events.isEmpty }
    var value: RemuxPlan? { task.remux }
    var results: [URL] = []
    var rpuExtractionKeys: Set<String> = []
    var completion: ((QueuedJob) -> Void)?
    fileprivate var leases: JobLeases?

    init(task: JobTask, tools: Tools, batchID: UUID?, logDirectory: URL) {
        self.task = task; self.tools = tools
        self.batchID = batchID; self.logDirectory = logDirectory
    }
    func append(_ batch: [LogEvent]) {
        guard let last = batch.last else { return }
        log.append(batch)
        if stage != last.stage { stage = last.stage }
    }
    func finish(_ status: JobStatus, error: String? = nil) {
        self.status = status; self.error = error; leases = nil; progress = nil
        // Full history is on disk; inactive jobs only retain a small tail in memory.
        log.trim(to: 200)
    }
}

fileprivate struct JobLeases: Sendable {
    private let working: TemporarySourceLease
    private let inputs: [WorkingSourceLock]
    var logDirectory: URL { working.folder.appendingPathComponent("logs") }

    init(_ task: JobTask) throws {
        working = try TemporarySourceLease(input: task.input, root: task.temp)
        inputs = try Set(task.sources).subtracting([task.input]).compactMap(WorkingSourceLock.protecting)
    }
}

@MainActor @Observable final class JobQueue {
    struct PreparedJob: Sendable {
        fileprivate let task: JobTask
        fileprivate let leases: JobLeases

        init(_ task: JobTask) throws {
            self.task = task
            leases = try JobLeases(task)
        }
    }

    private var confirmation: (section: AppSection, job: QueuedJob, message: String)?
    func confirmSubmission(_ entries: [QueuedJob], in section: AppSection, message: String) {
        confirmation = nil
        guard let job = entries.first, job.status == .waiting else { return }
        confirmation = (section, job, message)
        Task { [weak self, weak job] in
            try? await Task.sleep(for: .milliseconds(2500))
            if self?.confirmation?.job === job { self?.confirmation = nil }
        }
    }
    func submissionMessage(in section: AppSection) -> String? {
        guard let confirmation, confirmation.section == section, confirmation.job.status == .waiting else { return nil }
        return confirmation.message
    }

    weak var session: SourceSession?
    private(set) var jobs: [QueuedJob] = []
    @ObservationIgnored private var runner: ToolRunner?
    @ObservationIgnored private(set) var pendingRemuxCleanup: Task<Void, Never>?
    var reservedPaths: Set<URL> {
        Set(jobs.filter { $0.status.active || $0.status == .waiting }
            .flatMap { [$0.input] + $0.task.sources + $0.task.outputs })
    }
    var active: QueuedJob? { jobs.first { $0.status.active } }
    func outputJobStatus(_ error: Error, matching matches: (JobTask) -> Bool) -> JobStatus? {
        guard let conflict = error as? RemuxConflict, conflict.reserved else { return nil }
        let destination = conflict.destination.resolvingSymlinksInPath().path
        return jobs.reversed().first { job in
            (job.status == .waiting || job.status.active) && matches(job.task) && job.task.outputs.contains {
                $0.path == destination || $0.resolvingSymlinksInPath().path == destination
            }
        }?.status
    }
    /// Keep the previous preview usable while the new plan catches up with the queue.
    func restoreReleasedOutputs<Plan>(in previews: inout [URL: Result<Plan, Error>], plans: [URL: Plan]) {
        lazy var reserved = Set(reservedPaths.map { $0.resolvingSymlinksInPath() })
        for (source, preview) in previews {
            guard case .failure(let error) = preview, let conflict = error as? RemuxConflict, conflict.reserved,
                  let plan = plans[source], !reserved.contains(conflict.destination.resolvingSymlinksInPath()) else { continue }
            previews[source] = .success(plan)
        }
    }
    var waitingCount: Int { jobs.filter { $0.status == .waiting }.count }
    var completedCount: Int { jobs.lazy.filter { $0.status == .done }.count }
    var hasWork: Bool { active != nil || waitingCount > 0 }
    var operations: [QueueOperation] {
        var result: [QueueOperation] = []
        var positions: [UUID: Int] = [:]
        for job in jobs where job.status.active || job.status == .waiting {
            let id = job.batchID ?? job.id
            if let index = positions[id] { result[index].jobs.append(job) }
            else {
                positions[id] = result.count
                result.append(QueueOperation(id: id, jobs: [job]))
            }
        }
        return result
    }

    @discardableResult
    func enqueue(_ tasks: [JobTask], tools: Tools, batchID: UUID? = nil, completion: ((QueuedJob) -> Void)? = nil) throws -> [QueuedJob] {
        try enqueue(prepared: tasks.map(PreparedJob.init), tools: tools, batchID: batchID, completion: completion)
    }
    @discardableResult
    func enqueue(prepared: [PreparedJob], tools: Tools, batchID: UUID? = nil, completion: ((QueuedJob) -> Void)? = nil) throws -> [QueuedJob] {
        guard !prepared.isEmpty else { throw DoviRemuxerError(localized("No jobs selected.")) }
        let batchID = batchID ?? (prepared.count > 1 ? UUID() : nil)
        let entries = prepared.map { entry in
            let job = QueuedJob(task: entry.task, tools: tools, batchID: batchID, logDirectory: entry.leases.logDirectory)
            job.completion = completion; job.leases = entry.leases
            return job
        }
        try validate(entries)
        jobs.append(contentsOf: entries)
        startNext()
        return entries
    }
    func removeWaiting() {
        for job in jobs where job.status == .waiting { remove(job) }
    }
    func removeCompleted() { jobs.removeAll { $0.status == .done } }
    /// Changes places with the nearest waiting job. Other jobs keep their position.
    func move(_ job: QueuedJob, by offset: Int) {
        let waiting = jobs.indices.filter { jobs[$0].status == .waiting }
        guard let position = waiting.firstIndex(where: { jobs[$0].id == job.id }), waiting.indices.contains(position + offset) else { return }
        jobs.swapAt(waiting[position], waiting[position + offset])
    }
    func stopAll() {
        stop(jobs)
    }
    func stopOperation(_ id: UUID) {
        stop(jobs.filter { ($0.batchID ?? $0.id) == id })
    }
    private func stop(_ entries: [QueuedJob]) {
        let waiting = entries.filter { $0.status == .waiting }
        // Mark the whole pending group before callbacks can schedule any more work.
        for job in waiting { job.finish(.stopped) }
        if let active, entries.contains(where: { $0.id == active.id }) { stop(active) }
        for job in waiting { job.completion?(job) }
    }
    func stop(_ job: QueuedJob) {
        guard jobs.contains(where: { $0.id == job.id }) else { return }
        if job.status == .waiting { stop([job]); return }
        guard job.status == .running, active?.id == job.id else { return }
        job.status = .stopping; runner?.cancel()
    }
    func remove(_ job: QueuedJob) {
        guard !job.status.active, jobs.contains(where: { $0.id == job.id }) else { return }
        jobs.removeAll { $0.id == job.id }
        discardVideoWorkingFiles(job)
        if job.status == .waiting { job.finish(.stopped); job.completion?(job) }
    }
    private func discardVideoWorkingFiles(_ job: QueuedJob) {
        guard job.status != .done, let plan = job.value else { return }
        // Two entries for the same destination can represent the same resumable workspace.
        guard !jobs.contains(where: {
            $0.status != .done && $0.input == job.input && $0.task.temp.standardizedFileURL == job.task.temp.standardizedFileURL
                && $0.value?.output == plan.output
        }) else { return }
        let previous = pendingRemuxCleanup, tools = job.tools
        pendingRemuxCleanup = Task.detached(priority: .utility) {
            await previous?.value
            try? plan.discardVideoWorkingFiles(tools: tools)
        }
    }
    func resume(_ job: QueuedJob) throws {
        guard jobs.contains(where: { $0.id == job.id }), job.status == .stopped || job.status == .failed else { return }
        guard job.task.error == nil else { throw DoviRemuxerError(localized("No valid plan. Fix the input and add the job again.")) }
        try validate([job])
        let leases = try JobLeases(job.task)
        let directory = leases.logDirectory
        try JobLogArchive.relocate(job.logURL, to: directory.appendingPathComponent("\(job.id.uuidString).jsonl"), recovering: job.events)
        jobs.removeAll { $0.id == job.id }
        job.leases = leases; job.logDirectory = directory
        job.status = .waiting; job.error = nil; job.stage = localized("Waiting to resume")
        jobs.append(job); startNext()
    }
    private func validate(_ entries: [QueuedJob]) throws {
        let pending = jobs.filter { $0.status.active || $0.status == .waiting } + entries
        let sources = Set(pending.flatMap { [$0.input] + $0.task.sources }.map { $0.resolvingSymlinksInPath() })
        var outputs = Set<URL>()
        for job in pending {
            for output in job.task.outputs {
                let path = output.resolvingSymlinksInPath()
                let unchangedSidecar = job.value?.subtitles.contains { $0.destination == output && $0.source.resolvingSymlinksInPath() == path } == true
                guard outputs.insert(path).inserted, !sources.contains(path) || unchangedSidecar else {
                    throw DoviRemuxerError(localized("Conflict with an input file or queued job: \(output.path)"))
                }
            }
        }
    }
    private func startNext() {
        guard runner == nil, let job = jobs.first(where: { $0.status == .waiting }) else { return }
        let runner = ToolRunner(duration: job.task.duration, toolPaths: job.tools.paths) { [weak job] value in
            Task { @MainActor in
                guard let job, job.status == .running else { return }
                job.progress = value
            }
        }
        self.runner = runner
        job.status = .running; job.stage = localized("Preparation")
        let task = job.task, input = job.input, url = job.logURL
        let cleanup = pendingRemuxCleanup
        pendingRemuxCleanup = nil
        Task {
            // A re-added job can use the same lock as the removed job's cleanup.
            await cleanup?.value
            // Keeps the Mac awake for the job. The display can still sleep.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: localized("Processing queue jobs"))
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let pending = Mutex<[LogEvent]>([])
            let flush: @MainActor @Sendable () -> Void = {
                job.append(pending.withLock { batch in
                    defer { batch = [] }
                    return batch
                })
            }
            let result = await Task.detached { () -> Result<[URL], Error> in
                Result {
                    let archive = try JobLogArchive(url) { event in
                        let first = pending.withLock { batch in
                            batch.append(event)
                            return batch.count == 1
                        }
                        if first {
                            Task { @MainActor in
                                if event.level == .tool { try? await Task.sleep(for: .milliseconds(200)) }
                                flush()
                            }
                        }
                    }
                    let sink: LogSink = { archive.append($0) }
                    sink(LogEvent(job: input.lastPathComponent, stage: localized("Queue"), source: input, level: .stage, message: localized("Starting / resuming job")))
                    do {
                        try runner.checkCancellation()
                        let outputs = try task.run(runner, sink)
                        do { try archive.checkWriting() }
                        catch {
                            sink(LogEvent(job: input.lastPathComponent, stage: localized("Queue"), source: input, level: .warning,
                                          message: localized("Log archive is incomplete: \(error.localizedDescription)")))
                        }
                        return outputs
                    } catch {
                        sink(LogEvent(job: input.lastPathComponent, stage: localized("Queue"), source: input, level: error is CancellationError ? .warning : .error,
                                      message: error is CancellationError ? localized("Stopped — completed stages preserved.") : error.localizedDescription))
                        throw error
                    }
                }
            }.value
            flush()
            switch result {
            case .success(let outputs):
                job.results = outputs; job.finish(.done)
                for output in outputs { session?.register(output) }
            case .failure(let error): job.finish(error is CancellationError ? .stopped : .failed, error: error is CancellationError ? nil : error.localizedDescription)
            }
            self.runner = nil
            job.completion?(job)
            startNext()
        }
    }
}

struct QueueOperation: Identifiable {
    let id: UUID
    var jobs: [QueuedJob]

    @MainActor var title: String {
        let title: String
        switch jobs.first?.task.kind {
        case "Extract RPU": title = localized("Stop extraction")
        case "Process RPUs": title = localized("Stop RPU processing")
        default: title = localized("Stop: \(jobs.first?.task.kind ?? "")")
        }
        return jobs.count > 1 ? "\(title) (\(jobs.count))" : title
    }
}
