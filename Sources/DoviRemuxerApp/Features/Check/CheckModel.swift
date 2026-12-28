import Foundation
import Observation
import DoviRemuxerCore

enum CheckOutcome: Sendable {
    case report(CheckReport), failure(CheckReadFailure)
    var externalSubtitles: [CheckSubtitleInput]? {
        switch self {
        case .report(let report): report.externalSubtitles
        case .failure(let failure): failure.externalSubtitles
        }
    }
    var rpuUnchecked: Bool {
        if case .report(let report) = self { return report.rpuUnchecked }
        return false
    }
}

@MainActor @Observable final class CheckModel {
    var selected: URL?
    var collapsedGroups: Set<CheckGroup> = []
    private(set) var outcomes: [URL: CheckOutcome] = [:]
    /// Shown until the source is checked again.
    private(set) var staleOutcomes: [URL: CheckOutcome] = [:]
    private(set) var busy = false
    private(set) var activeSource: URL?
    private(set) var requestRevision = 0
    var error: String?
    var status = localized("Sources are checked automatically")
    @ObservationIgnored private var runner: ToolRunner?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var sources: [URL] = []
    private var pending: [URL: CheckWork] = [:]
    private var directRequests: Set<URL> = []
    private var activeWork: CheckWork = .cached
    /// Sources that changed during or right after a check, such as unfinished downloads.
    @ObservationIgnored private var retries: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored var retryDelay = 3.0
    @ObservationIgnored private var outcomeKeys: [URL: CheckPublication] = [:]
    @ObservationIgnored private var freshnessRefresh: Task<Void, Never>?
    private var refreshGeneration = 0
    @ObservationIgnored private var configuredOptions: CheckOptions?
    @ObservationIgnored private var cancellationGeneration = 0

    // An import into Check is a one-off request, not a permanent source attribute.
    func requestRPUChecks(_ urls: [URL]) {
        directRequests.formUnion(urls)
        requestRevision += 1
    }
    @discardableResult
    func refresh(_ urls: [URL], context: RemuxModel, automatic: Bool = true) -> Task<Void, Never>? {
        guard !context.isShuttingDown else { return nil }
        freshnessRefresh?.cancel(); refreshGeneration += 1
        let generation = refreshGeneration
        reconcile(urls)
        configure(context.configuration.checkOptions)
        guard context.configuration.check.isEnabled else {
            stop()
            outcomes.removeAll(); outcomeKeys.removeAll(); staleOutcomes.removeAll()
            return nil
        }
        for (source, outcome) in outcomes where outcomeKeys[source]?.identity.matchesContext(identityInputs(source, context: context)) != true {
            staleOutcomes[source] = outcome
            outcomes[source] = nil; outcomeKeys[source] = nil
        }
        // Without tools, nothing will replace previous reports.
        if context.tools == nil { staleOutcomes.removeAll() }
        let reports = outcomes, publications = outcomeKeys
        enqueueAutomatic(context: context, enabled: automatic)
        guard !reports.isEmpty else { return nil }
        let service = checkRPUService(context), output = context.directories.info.outputDirectory
        let refresh = Task { [weak self] in
            let stale = await Self.staleOutcomes(reports, publications: publications, service: service, output: output)
            guard let self, !Task.isCancelled, generation == refreshGeneration else { return }
            for source in stale where outcomeKeys[source]?.id == publications[source]?.id {
                if let publication = publications[source], publication.published.timeIntervalSinceNow > -retryDelay,
                   (try? FileStamp(source)) != publication.identity.source { retry(source, work: .cached, context: context) }
                staleOutcomes[source] = outcomes[source]; outcomes[source] = nil; outcomeKeys[source] = nil
            }
            enqueueAutomatic(context: context, enabled: automatic)
        }
        freshnessRefresh = refresh
        return refresh
    }
    private func enqueueAutomatic(context: RemuxModel, enabled: Bool) {
        for source in sources where directRequests.remove(source) != nil { pending[source] = .full }
        if enabled {
            for source in sources where outcomes[source] == nil && (source != activeSource || worker?.isCancelled == true) && pending[source] == nil && retries[source] == nil { pending[source] = .cached }
        }
        startWorker(context: context)
    }
    /// Checking a growing file again at once would run without a break.
    private func retry(_ source: URL, work: CheckWork, context: RemuxModel) {
        retries[source]?.cancel()
        retries[source] = Task { [weak self, weak context, retryDelay] in
            try? await Task.sleep(for: .seconds(retryDelay))
            guard !Task.isCancelled, let self, let context else { return }
            retries[source] = nil
            if outcomes[source] == nil, pending[source] == nil { pending[source] = work }
            startWorker(context: context)
        }
    }
    private func cancelRetry(_ source: URL) { retries.removeValue(forKey: source)?.cancel() }
    func reconcile(_ urls: [URL]) {
        sources = urls
        let current = Set(urls)
        outcomes = outcomes.filter { current.contains($0.key) }
        outcomeKeys = outcomeKeys.filter { current.contains($0.key) }
        staleOutcomes = staleOutcomes.filter { current.contains($0.key) }
        pending = pending.filter { current.contains($0.key) }
        directRequests.formIntersection(current)
        for source in retries.keys where !current.contains(source) { cancelRetry(source) }
        if selected == nil || !current.contains(selected!) { selected = urls.first }
    }
    func clearSources() {
        stop()
        reconcile([])
        error = nil
        status = localized("Sources are checked automatically")
    }
    func cancel() {
        let incomplete = sources.filter { source in
            outcomes[source] == nil && (pending[source]?.allowsRPU == true || directRequests.contains(source)
                || (activeSource == source && activeWork.allowsRPU))
        }
        stop()
        // Restore the ordinary report using cached data; cancelled full checks stay cancelled.
        for source in incomplete { pending[source] = .cached }
    }
    private func stop() {
        cancellationGeneration += 1
        pending.removeAll(); directRequests.removeAll()
        for source in retries.keys { cancelRetry(source) }
        freshnessRefresh?.cancel(); refreshGeneration += 1
        worker?.cancel(); runner?.cancel()
    }
    private func configure(_ options: CheckOptions) {
        guard configuredOptions != options else { return }
        pending = pending.mapValues { $0.allowsRPU ? .full : .cached }
        if options.isEnabled, worker?.isCancelled == false, let activeSource, sources.contains(activeSource), pending[activeSource] == nil {
            pending[activeSource] = activeWork.allowsRPU ? .full : .cached
        }
        configuredOptions = options
    }
    func retry(_ source: URL, context: RemuxModel) {
        if context.analysis.issue(source) != nil { context.analysis.retry(source, context: context) }
        perform([source], context: context)
    }
    func perform(_ urls: [URL], context: RemuxModel) {
        guard !urls.isEmpty, context.configuration.check.isEnabled else { return }
        configure(context.configuration.checkOptions)
        reconcile(sources + urls.filter { !sources.contains($0) })
        for source in urls where !checkingRPU(source) { cancelRetry(source); pending[source] = .full }
        startWorker(context: context)
    }
    func refreshSubtitles(_ source: URL, context: RemuxModel) {
        guard !busy, case .report(let report) = outcomes[source], report.externalSubtitles != nil,
              let publication = outcomeKeys[source], publication.identity.matchesContext(identityInputs(source, context: context)) else { return }
        let metadata = try? context.analysis.reads[source]?.result?.get().asset
        pending[source] = .subtitles(report, metadata, publication)
        startWorker(context: context)
    }
    func needsRPUCheck(_ source: URL) -> Bool {
        (outcomes[source] ?? staleOutcomes[source])?.rpuUnchecked ?? true
    }
    func checkingRPU(_ source: URL) -> Bool {
        busy && worker?.isCancelled == false && activeSource == source && activeWork.allowsRPU
    }
    func queuedRPUCheck(_ source: URL) -> Bool {
        pending[source]?.allowsRPU == true || directRequests.contains(source)
    }
    func extractRPU(_ urls: [URL], context: RemuxModel, queue: JobQueue) {
        guard context.configuration.check.isEnabled else { return }
        let generation = cancellationGeneration
        do {
            let temp = try context.directories.info.workingDirectory
            let output = context.directories.info.outputDirectory
            let states = context.rpuAvailability(urls, temp: temp, outputDirectory: output, queue: queue)
            try context.extractRPU(urls, temp: temp, outputDirectory: output, queue: queue)
            perform(urls.filter { states[$0] == .available }, context: context)
            let requests = urls.compactMap { source -> (source: URL, key: String)? in
                guard states[source] != .available, let key = try? rpuExtractionKey(source, temp: temp, outputDirectory: output) else { return nil }
                return (source, key)
            }
            // Attach to this explicit extraction, including an already queued extraction.
            for job in queue.jobs where job.status.active || job.status == .waiting {
                let requested = requests.filter { job.rpuExtractionKeys.contains($0.key) }.map(\.source)
                guard !requested.isEmpty else { continue }
                let previous = job.completion
                job.completion = { [weak self] job in
                    previous?(job)
                    guard let self, job.status == .done, cancellationGeneration == generation else { return }
                    let currentSources = context.session.infoInputs
                    perform(requested.filter(currentSources.contains), context: context)
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    private func checkRPUService(_ context: RemuxModel) -> RPUService? {
        guard context.configuration.check.enabled(.rpu), let tools = context.tools,
              let temp = try? context.directories.info.workingDirectory else { return nil }
        return context.rpuServiceFor(tools, temp: temp)
    }
    private func identity(_ source: URL, context: RemuxModel, outcome: CheckOutcome? = nil) async -> CheckIdentity {
        let inputs = identityInputs(source, context: context)
        return await Self.readIdentity(inputs, outcome: outcome, service: checkRPUService(context),
                                       output: context.directories.info.outputDirectory)
    }
    @concurrent private static func readIdentity(_ inputs: CheckIdentity, outcome: CheckOutcome?, service: RPUService?, output: URL?) async -> CheckIdentity {
        let rpu = service?.cachedExtraction(inputs.url, outputDirectory: output)
        return fileIdentity(inputs, outcome: outcome, service: service, cachedRPU: rpu)
    }
    private func identityInputs(_ source: URL, context: RemuxModel) -> CheckIdentity {
        let asset = try? context.analysis.reads[source]?.result?.get().asset
        let codec = asset?.tracks.video?.codec
        return CheckIdentity(url: source, options: context.configuration.checkOptions, tools: context.tools,
                             directories: [context.directories.info.workingPath, context.directories.info.outputPath],
                             metadataStatus: context.analysis.reads[source]?.status, hasNonHEVCVideo: codec != nil && codec != "hevc")
    }
    nonisolated private static func fileIdentity(_ inputs: CheckIdentity, outcome: CheckOutcome?, service: RPUService?, cachedRPU: URL?) -> CheckIdentity {
        var value = inputs
        let source = inputs.url
        value.source = try? FileStamp(source)
        if ["mkv", "mp4"].contains(source.pathExtension.lowercased()), value.options.checksExternalSubtitles {
            value.subtitleDirectoryReadable = FileManager.default.isReadableFile(atPath: source.deletingLastPathComponent().path)
        }
        value.rpu = nil; value.noRPU = false; value.rpuCache = []
        if let service {
            value.rpu = cachedRPU.flatMap { try? FileStamp($0) }
            value.noRPU = value.rpu == nil && (service.hasNoRPU(source) || inputs.hasNonHEVCVideo)
            // Complete results remain valid even if exported helper files are later cleaned up.
            if outcome?.rpuUnchecked != false, let rpu = value.rpu {
                let url = URL(fileURLWithPath: rpu.path)
                value.rpuCache = [service.cachedSummary(url)?.text ?? ""] + service.cachedExportFiles(url).values.map(\.key).sorted()
            }
        }
        return value
    }
    private func nextSource(context: RemuxModel) -> URL? {
        let ready = sources.filter { pending[$0] != nil && context.analysis.reads[$0]?.result != nil }
        if let selected, ready.contains(selected) { return selected }
        return ready.first ?? sources.first { pending[$0] != nil }
    }
    private func startWorker(context: RemuxModel) {
        guard !context.isShuttingDown else { stop(); return }
        guard !busy, !pending.isEmpty, context.tools != nil, context.configuration.check.isEnabled else { return }
        let id = UUID(), runner = ToolRunner()
        self.runner = runner; busy = true; error = nil
        context.lightRunners[id] = runner; context.lightInputs[id] = Array(pending.keys)
        worker = Task {
            defer {
                context.lightRunners[id] = nil; context.lightInputs[id] = nil
                busy = false; activeSource = nil; self.runner = nil; worker = nil
                startWorker(context: context)
            }
            var completed = 0
            do {
                while let source = nextSource(context: context) {
                    try Task.checkCancellation(); try runner.checkCancellation()
                    guard let tools = context.tools else { break }
                    let work = pending.removeValue(forKey: source) ?? .cached
                    activeSource = source; activeWork = work
                    status = localized("Checking: \(source.lastPathComponent)")
                    let outcome: CheckOutcome
                    let previous: CheckOutcome? = if case .subtitles(let report, _, _) = work { .report(report) } else { nil }
                    var key = await identity(source, context: context, outcome: previous)
                    do {
                        try Task.checkCancellation()
                        if case .subtitles(let report, let metadata, let publication) = work {
                            guard key == publication.identity, outcomeKeys[source]?.id == publication.id,
                                  key.matchesContext(identityInputs(source, context: context)) else { continue }
                            outcome = try await Task.detached {
                                .report(try report.refreshingSubtitles(metadata: metadata, runner: runner))
                            }.value
                        } else {
                            let metadata = try await context.analysis.read(source, context: context)
                            try Task.checkCancellation(); try runner.renewTimeout(60)
                            key = await identity(source, context: context)
                            try Task.checkCancellation()
                            guard key.tools === tools, key.matchesContext(identityInputs(source, context: context)) else { continue }
                            let temp = try context.directories.info.workingDirectory
                            let inspector = context.inspectorFor(tools, temp: temp), service = context.rpuServiceFor(tools, temp: temp)
                            let options = key.options, output = context.directories.info.outputDirectory
                            outcome = try await Task.detached {
                                .report(try CheckReport.read(source, inspector: inspector, service: service, options: options,
                                    outputDirectory: output, cachedRPUOnly: !work.allowsRPU,
                                    metadata: metadata.asset, metadataStamp: metadata.stamp, videoDetails: metadata.videoDetails, runner: runner,
                                    log: { event in Task { @MainActor in context.append(event) } }))
                            }.value
                        }
                    } catch is CancellationError {
                        if !Task.isCancelled, !sources.contains(source) || tools !== context.tools { continue }
                        // Shared metadata reading was cancelled, not this check.
                        guard !Task.isCancelled, (try? runner.checkCancellation()) != nil,
                              let issue = context.analysis.issue(source) else { throw CancellationError() }
                        outcome = .failure(CheckReadFailure(issue))
                    }
                    catch {
                        outcome = .failure((error as? CheckReadFailure) ?? CheckReadFailure(error.localizedDescription))
                        context.append(LogEvent(job: source.lastPathComponent, stage: "Check", source: source, level: .error, message: error.localizedDescription))
                    }
                    try Task.checkCancellation()
                    guard tools === context.tools else { continue }
                    key.metadataStatus = context.analysis.reads[source]?.status
                    let current = await identity(source, context: context, outcome: outcome)
                    // A full check produces exports itself. Exports that another tab adds during a cached check must repeat it.
                    if work.allowsRPU || !outcome.rpuUnchecked { key.rpuCache = current.rpuCache }
                    if case .report(let report) = outcome, key.options.enabled(.rpu) {
                        key.rpu = report.rpuStamp; key.noRPU = report.noRPU
                    }
                    guard key.matchesContext(identityInputs(source, context: context)) else { continue }
                    let valid = await Self.verifyPublication(key, outcome: outcome, service: checkRPUService(context),
                                                             output: context.directories.info.outputDirectory)
                    try Task.checkCancellation()
                    guard valid, sources.contains(source), key.matchesContext(identityInputs(source, context: context)) else {
                        if sources.contains(source), (try? FileStamp(source)) != key.source {
                            retry(source, work: work.allowsRPU ? .full : .cached, context: context)
                        }
                        continue
                    }
                    staleOutcomes[source] = nil; outcomes[source] = outcome; outcomeKeys[source] = CheckPublication(identity: key); completed += 1
                }
                status = completed == 0 ? localized("Sources are checked automatically")
                    : completed == 1 ? localized("Checked 1 source") : localized("Checked \(completed) sources")
            } catch is CancellationError {
                status = localized("Sources are checked automatically")
            } catch {
                self.error = error.localizedDescription; status = localized("Check failed")
            }
        }
    }
    @concurrent private static func verifyPublication(_ key: CheckIdentity, outcome: CheckOutcome, service: RPUService?, output: URL?) async -> Bool {
        let snapshot: CheckSubtitleSnapshot?
        if let request = CheckSubtitleRequest(source: key.url, outcome: outcome, options: key.options) {
            snapshot = await subtitleSnapshots([request])[key.url]
        } else { snapshot = nil }
        guard !Task.isCancelled, await readIdentity(key, outcome: outcome, service: service, output: output) == key else { return false }
        return outcome.externalSubtitles == snapshot?.files && (outcome.externalSubtitles == nil || snapshot?.isCurrent == true)
    }
    @concurrent private static func staleOutcomes(_ reports: [URL: CheckOutcome], publications: [URL: CheckPublication],
                                                  service: RPUService?, output: URL?) async -> Set<URL> {
        let rpus = service?.cachedExtractions(Set(reports.keys), outputDirectory: output) ?? [:]
        var stale = Set<URL>(), subtitles: [CheckSubtitleRequest] = []
        for (source, outcome) in reports {
            guard !Task.isCancelled else { return [] }
            guard let key = publications[source]?.identity else { continue }
            if fileIdentity(key, outcome: outcome, service: service, cachedRPU: rpus[source]) != key { stale.insert(source) }
            else if let request = CheckSubtitleRequest(source: source, outcome: outcome, options: key.options) { subtitles.append(request) }
        }
        let snapshots = await subtitleSnapshots(subtitles)
        for request in subtitles where snapshots[request.source]?.files != request.files || snapshots[request.source]?.isCurrent != true {
            stale.insert(request.source)
        }
        return stale
    }
    @concurrent private static func subtitleSnapshots(_ requests: [CheckSubtitleRequest]) async -> [URL: CheckSubtitleSnapshot] {
        let groups = Dictionary(grouping: requests, by: { $0.source.deletingLastPathComponent() })
        var snapshots: [URL: CheckSubtitleSnapshot] = [:]
        for (directory, reports) in groups {
            guard !Task.isCancelled else { return snapshots }
            guard let modified = try? FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate] as? Date,
                  let files = try? FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            let folder = SubtitleFolder(files)
            for request in reports {
                guard !Task.isCancelled else { return snapshots }
                let inputs = folder.tracks(beside: request.source).map { CheckSubtitleInput($0.source, readContents: request.readContents) }
                snapshots[request.source] = CheckSubtitleSnapshot(files: inputs, directory: directory, modified: modified)
            }
        }
        return snapshots
    }
}

private enum CheckWork: Sendable {
    case cached, full, subtitles(CheckReport, MediaAsset?, CheckPublication)
    var allowsRPU: Bool {
        if case .full = self { return true }
        return false
    }
}

private struct CheckSubtitleRequest: Sendable {
    let source: URL
    let files: [CheckSubtitleInput]
    let readContents: Bool
    init?(source: URL, outcome: CheckOutcome, options: CheckOptions) {
        guard let files = outcome.externalSubtitles else { return nil }
        self.source = source; self.files = files; readContents = options.checksExternalSubtitleContents
    }
}

private struct CheckSubtitleSnapshot: Sendable {
    let files: [CheckSubtitleInput]
    let directory: URL
    let modified: Date
    var isCurrent: Bool {
        (try? FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate] as? Date) == modified
            && files.allSatisfy(\.isCurrent)
    }
}

private struct CheckIdentity: Equatable, Sendable {
    let url: URL
    let options: CheckOptions
    let tools: Tools?
    let directories: [String]
    var metadataStatus: InputStatus?
    var hasNonHEVCVideo: Bool
    var source: FileStamp?
    var rpu: FileStamp?
    var noRPU = false
    var subtitleDirectoryReadable: Bool?
    var rpuCache: [String] = []

    func matchesContext(_ other: Self) -> Bool {
        options == other.options && tools === other.tools && directories == other.directories
            && metadataStatus == other.metadataStatus && hasNonHEVCVideo == other.hasNonHEVCVideo
    }
}

private struct CheckPublication: Sendable {
    let identity: CheckIdentity
    let id = UUID()
    let published = Date()
}
