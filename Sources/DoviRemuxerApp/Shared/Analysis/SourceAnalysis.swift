import Foundation
import Observation
import DoviRemuxerCore

/// Owns metadata work independently of the workspace currently on screen.
@MainActor @Observable final class SourceAnalysis {
    struct Metadata: Sendable {
        let stamp: FileStamp
        let asset: MediaAsset?
        let videoDetails: VideoDetails?
    }
    struct Read {
        let id = UUID()
        let stamp: FileStamp?
        var status: InputStatus
        var result: Result<Metadata, Error>?
    }
    private(set) var reads: [URL: Read] = [:]
    private(set) var revision = 0
    private(set) var reporting: URL?
    @ObservationIgnored private var tools: Tools?
    @MainActor private final class Request {
        let stamp: FileStamp
        var runner: ToolRunner?
        var result: Result<Metadata, Error>?
        var waiters: [UUID: CheckedContinuation<Metadata, Error>] = [:]

        init(stamp: FileStamp) { self.stamp = stamp }
        func value() async throws -> Metadata {
            try Task.checkCancellation()
            if let result { return try result.get() }
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiters[id] = $0 }
            } onCancel: {
                Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
            }
        }
        func finish(_ result: Result<Metadata, Error>) {
            self.result = result
            let waiting = Array(waiters.values); waiters.removeAll()
            for waiter in waiting { waiter.resume(with: result) }
        }
    }
    @ObservationIgnored private var requests: [URL: Request] = [:]
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var reports: [URL: FileStamp] = [:]
    @ObservationIgnored private var reportFailures: [URL: FileStamp] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var freshnessRefresh: Task<Void, Never>?
    @ObservationIgnored private var workerID = UUID()
    @ObservationIgnored private var reportRunner: ToolRunner?
    @ObservationIgnored private var sources: [URL] = []
    @ObservationIgnored private var preferredReports: [URL] = []
    @ObservationIgnored private var allReports = false

    var busy: Bool { reads.values.contains { $0.status == .pending || $0.status == .reading } || reporting != nil }
    var status: String {
        if let source = reads.first(where: { $0.value.status == .reading })?.key {
            return localized("Analyzing: \(source.lastPathComponent)")
        }
        return reporting.map { localized("Loading report: \($0.lastPathComponent)") } ?? ""
    }
    func issue(_ source: URL) -> String? {
        guard case .failure(let error) = reads[source]?.result else { return nil }
        return error is CancellationError ? localized("Analysis cancelled. Retry to read metadata.") : error.localizedDescription
    }
    /// What a workspace's own copy of the source state must change to follow this read.
    func change(_ source: URL, status: InputStatus, error: String?) -> (status: InputStatus, error: String?)? {
        if status == .pending, let issue = issue(source) { return (.failed, issue) }
        switch reads[source]?.status {
        case .ready where status == .failed: return (.pending, nil)
        case let shared? where (shared == .pending || shared == .reading) && status != .ready && (status != shared || error != nil):
            return (shared, nil)
        default: return nil
        }
    }

    /// Every read updates the workspaces. Checking all their files on disk each time would block the window.
    func changed(_ source: URL, since stamp: FileStamp?) -> Bool {
        if let read = reads[source] { return read.stamp != stamp }
        return (try? FileStamp(source)) != stamp
    }

    func cachedMetadata(_ source: URL, tools: Tools) -> Metadata? {
        guard self.tools === tools, let result = reads[source]?.result else { return nil }
        return try? result.get()
    }

    private func configure(_ context: RemuxModel) {
        guard tools !== context.tools else { return }
        cancel()
        for (source, request) in Array(requests) {
            finish(source, request: request, result: .failure(CancellationError()))
        }
        tools = context.tools
        reads = [:]; reports = [:]; reportFailures = [:]
        revision += 1
    }
    func synchronize(_ context: RemuxModel, preferred: [URL], loadAllReports: Bool) {
        guard !context.isShuttingDown else { return }
        configure(context)
        updateSources(context)
        var seen = Set<URL>()
        preferredReports = (preferredReports + preferred).filter { sources.contains($0) && seen.insert($0).inserted }
        allReports = loadAllReports
        enqueueSources()
        startWorker(context)
        freshnessRefresh?.cancel()
        let completed = reads.filter { $0.value.result != nil }
        guard !completed.isEmpty else { return }
        let expected = completed.mapValues(\.stamp)
        let revisions = completed.mapValues(\.id)
        freshnessRefresh = Task { [weak self, weak context] in
            let stale = await Self.changedFiles(expected)
            guard !Task.isCancelled, let self, let context, tools === context.tools else { return }
            let changed = stale.filter { reads[$0]?.id == revisions[$0] }
            guard !changed.isEmpty else { return }
            for source in changed { reads[source] = nil }
            revision += 1
            enqueueSources()
            startWorker(context)
        }
    }
    @concurrent private static func changedFiles(_ expected: [URL: FileStamp?]) async -> [URL] {
        var changed: [URL] = []
        for (source, stamp) in expected {
            guard !Task.isCancelled else { return [] }
            if stamp != (try? FileStamp(source)) { changed.append(source) }
        }
        return changed
    }
    func retry(_ source: URL, context: RemuxModel) {
        guard !context.isShuttingDown else { return }
        configure(context)
        guard context.tools != nil, requests[source] == nil else { return }
        reads[source] = nil; reportFailures[source] = nil
        revision += 1
        _ = try? enqueue(source)
        startWorker(context)
    }

    func read(_ source: URL, context: RemuxModel, runner: ToolRunner) async throws -> Metadata {
        try await runner.waitFor(Task { try await read(source, context: context) })
    }

    func read(_ source: URL, context: RemuxModel) async throws -> Metadata {
        guard !context.isShuttingDown else { throw CancellationError() }
        try Task.checkCancellation()
        configure(context)
        guard context.tools != nil else { throw DoviRemuxerError(localized("Check the tool paths in Settings.")) }
        updateSources(context)
        enqueueSources()
        startWorker(context)
        let stamp = try? FileStamp(source)
        if let current = reads[source], current.stamp == stamp, let result = current.result { return try result.get() }
        if let request = requests[source], request.stamp != stamp {
            request.runner?.cancel()
            _ = try? await request.value()
            return try await read(source, context: context)
        }
        let request = try requests[source] ?? enqueue(source)
        startWorker(context)
        return try await request.value()
    }

    private func updateSources(_ context: RemuxModel) {
        let updated = context.session.infoInputs.filter { InfoModel.types.contains($0.pathExtension.lowercased()) }
        guard updated != sources else { return }
        sources = updated
        let currentSources = Set(sources)
        for source in Array(reads.keys) where !currentSources.contains(source) {
            if let request = requests[source] {
                request.runner?.cancel()
                finish(source, request: request, result: .failure(CancellationError()))
            }
            reads[source] = nil
        }
        preferredReports.removeAll { !currentSources.contains($0) }
    }
    private func enqueueSources() {
        guard tools != nil else { return }
        for source in sources where reads[source] == nil {
            _ = try? enqueue(source)
        }
    }
    private func enqueue(_ source: URL) throws -> Request {
        do {
            let request = Request(stamp: try FileStamp(source))
            requests[source] = request
            queue.append(source)
            reads[source] = Read(stamp: request.stamp, status: .pending)
            revision += 1
            return request
        } catch {
            reads[source] = Read(stamp: nil, status: .failed, result: .failure(error))
            revision += 1
            throw error
        }
    }
    private func finish(_ source: URL, request: Request, result: Result<Metadata, Error>) {
        guard requests[source] === request else { return }
        requests[source] = nil
        queue.removeAll { $0 == source }
        reads[source] = Read(stamp: request.stamp, status: (try? result.get()) == nil ? .failed : .ready, result: result)
        request.finish(result)
        revision += 1
    }
    private func readMetadata(_ source: URL, request: Request, context: RemuxModel) async {
        guard let tools = context.tools else { return }
        let runner = ToolRunner(timeout: 30), id = UUID(), stamp = request.stamp
        let mediaInfoRunner = ToolRunner(timeout: 30), mediaInfoID = UUID()
        request.runner = runner
        context.lightRunners[id] = runner; context.lightInputs[id] = [source]
        context.lightRunners[mediaInfoID] = mediaInfoRunner
        defer { context.lightRunners[id] = nil; context.lightInputs[id] = nil; context.lightRunners[mediaInfoID] = nil }
        let inspector = context.inspectorFor(tools, temp: FileManager.default.temporaryDirectory)
        reads[source]?.status = .reading
        revision += 1
        let result = await Task.detached { [weak context] in Result {
            try runner.checkCancellation()
            let lease = try WorkingSourceLock.protecting(source)
            defer { withExtendedLifetime(lease) {} }
            let video = InfoModel.videoTypes.contains(source.pathExtension.lowercased())
            let log: LogSink = { event in Task { @MainActor in context?.append(event) } }
            if video, inspector.cached(source) == nil {
                Task.detached { inspector.readMediaInfo(source, runner: mediaInfoRunner, log: log) }
            }
            defer { mediaInfoRunner.cancel() }
            let asset = try video ? inspector.inspect(source, runner: runner, log: log) : nil
            // Keep the header with the shared result after the bounded raw-probe cache evicts it.
            let details = video ? try? VideoDetails.read(source, tools: tools, runner: runner, log: log) : nil
            try runner.checkCancellation()
            guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("File changed while reading metadata.")) }
            return Metadata(stamp: stamp, asset: asset, videoDetails: details)
        } }.value
        finish(source, request: request, result: result)
    }

    func cancel() {
        worker?.cancel(); worker = nil
        freshnessRefresh?.cancel(); freshnessRefresh = nil
        workerID = UUID()
        for (source, request) in Array(requests) {
            if let runner = request.runner { runner.cancel() }
            else { finish(source, request: request, result: .failure(CancellationError())) }
        }
        if let source = reporting { reportFailures[source] = try? FileStamp(source) }
        reportRunner?.cancel(); reportRunner = nil; reporting = nil
    }
    private func startWorker(_ context: RemuxModel) {
        guard worker == nil, context.tools != nil else { return }
        let id = UUID(); workerID = id
        worker = Task { [weak self, weak context] in
            guard let self, let context else { return }
            defer { if self.workerID == id { self.worker = nil } }
            while !Task.isCancelled, self.workerID == id, self.tools === context.tools {
                @MainActor func needsReport(_ source: URL) -> Bool {
                    guard InfoModel.videoTypes.contains(source.pathExtension.lowercased()),
                          let read = self.reads[source], read.status == .ready, let stamp = read.stamp else { return false }
                    return self.reports[source] != stamp && self.reportFailures[source] != stamp
                }
                if let source = self.preferredReports.first(where: needsReport) {
                    await self.readReport(source, context: context, workerID: id)
                    continue
                }
                if !self.queue.isEmpty {
                    let source = self.queue.removeFirst()
                    guard let request = self.requests[source] else { continue }
                    await self.readMetadata(source, request: request, context: context)
                    continue
                }
                guard self.allReports, let source = self.sources.first(where: needsReport) else { return }
                await self.readReport(source, context: context, workerID: id)
            }
        }
    }
    private func readReport(_ source: URL, context: RemuxModel, workerID: UUID) async {
        guard let tools = context.tools, let stamp = reads[source]?.stamp,
              hasCurrentReportSource(source, stamp: stamp) else { return }
        let inspector = context.inspectorFor(tools, temp: FileManager.default.temporaryDirectory)
        let runner = ToolRunner(timeout: 30)
        let id = UUID()
        context.lightRunners[id] = runner; context.lightInputs[id] = [source]
        reporting = source; reportRunner = runner
        defer {
            if reportRunner === runner { reporting = nil; reportRunner = nil }
            context.lightRunners[id] = nil; context.lightInputs[id] = nil
        }
        let result = await Task.detached { Result {
            let lease = try WorkingSourceLock.protecting(source)
            defer { withExtendedLifetime(lease) {} }
            return try inspector.fullText(source, runner: runner) { event in Task { @MainActor in context.append(event) } }
        } }.value
        guard self.workerID == workerID, self.tools === tools,
              hasCurrentReportSource(source, stamp: stamp) else { return }
        switch result {
        case .success: reports[source] = stamp
        case .failure: reportFailures[source] = stamp
        }
        revision += 1
    }

    private func hasCurrentReportSource(_ source: URL, stamp: FileStamp) -> Bool {
        guard let read = reads[source], read.status == .ready, read.stamp == stamp else { return false }
        guard (try? FileStamp(source)) == stamp else {
            // Replace the stale ready state so the worker can continue even if the file is gone.
            _ = try? enqueue(source)
            return false
        }
        return true
    }
}
