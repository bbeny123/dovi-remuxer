import Foundation
import DoviRemuxerCore

enum RPUAvailability: Sendable {
    case available, missing, queued, extracting, noDV

    var title: String {
        switch self {
        case .available: localized("RPU available")
        case .missing: localized("Extract RPU")
        case .queued: localized("Queued")
        case .extracting: localized("Extracting…")
        case .noDV: localized("No DV")
        }
    }
}

enum RPUAvailabilityEntry: Sendable {
    case available(URL), noDV, missing(String)

    func state(pending: [String: RPUAvailability]) -> RPUAvailability {
        switch self {
        case .available: .available
        case .noDV: .noDV
        case .missing(let key): pending[key] ?? .missing
        }
    }

    static func scan(_ sources: [URL], service: RPUService, sample: RPUSample?, outputDirectory: URL?) -> [URL: Self] {
        let uniqueSources = Set(sources)
        let cached = service.cachedExtractions(uniqueSources, sample: sample, outputDirectory: outputDirectory)
        var entries: [URL: Self] = [:]
        for source in uniqueSources {
            guard !Task.isCancelled else { break }
            if let file = cached[source] { entries[source] = .available(file) }
            else if service.hasNoRPU(source, sample: sample) { entries[source] = .noDV }
            else if let key = try? rpuExtractionKey(source, temp: service.temp, sample: sample, outputDirectory: outputDirectory) {
                entries[source] = .missing(key)
            }
        }
        return entries
    }
}

// A badge and its action must use the same source, range and storage settings.
struct RPUExtractionRequest: Equatable, Sendable {
    let source: URL
    let sample: RPUSample?
    let temp: URL
    let outputDirectory: URL

    /// A sample also uses a full RPU when there is one.
    func entry(service: RPUService) -> RPUAvailabilityEntry? {
        if sample != nil, let full = service.cachedExtraction(source, outputDirectory: outputDirectory) { return .available(full) }
        return RPUAvailabilityEntry.scan([source], service: service, sample: sample, outputDirectory: outputDirectory)[source]
    }
    @MainActor func availability(context: RemuxModel, queue: JobQueue) -> RPUAvailability? {
        _ = context.rpuRevision; _ = context.tempCleanupGeneration
        guard let tools = context.tools, let entry = entry(service: context.rpuServiceFor(tools, temp: temp)) else { return nil }
        return queue.rpuAvailability([source: entry])[source]
    }
    @MainActor func enqueue(context: RemuxModel, queue: JobQueue, batchID: UUID? = nil) throws {
        try context.extractRPU([source], sample: sample, temp: temp,
                               outputDirectory: outputDirectory, queue: queue, batchID: batchID)
    }
}

func rpuExtractionKey(_ source: URL, temp: URL, sample: RPUSample? = nil, outputDirectory: URL?) throws -> String {
    let scope = RPUService.extractionScope(source, sample: sample)
    let output = sample == nil ? outputDirectory?.path ?? "" : ""
    return try FileStamp(source).key + "|\(temp.path)|\(scope)|\(output)"
}

extension RemuxModel {
    // Observe service updates and cleanup; availability itself only reads existing file metadata.
    func rpuAvailability(_ sources: [URL], sample: RPUSample? = nil,
                         temp: URL? = nil, outputDirectory: URL? = nil, queue: JobQueue) -> [URL: RPUAvailability] {
        _ = rpuRevision; _ = tempCleanupGeneration
        guard let tools, let root = try? temp ?? directories.workingDirectory else { return [:] }
        let service = rpuServiceFor(tools, temp: root)
        let entries = RPUAvailabilityEntry.scan(sources, service: service, sample: sample, outputDirectory: outputDirectory)
        return queue.rpuAvailability(entries)
    }
    func registerRPUExtraction(_ job: QueuedJob, sample: RPUSample? = nil, outputDirectory: URL?) {
        job.rpuExtractionKeys = Set(job.task.sources.compactMap {
            try? rpuExtractionKey($0, temp: job.task.temp, sample: sample, outputDirectory: outputDirectory)
        })
    }
    func extractRPU(_ sources: [URL], sample: RPUSample? = nil,
                    temp: URL? = nil, outputDirectory: URL? = nil, queue: JobQueue, batchID: UUID? = nil) throws {
        guard let tools else { throw DoviRemuxerError(localized("Fix tool paths.")) }
        let service = rpuServiceFor(tools, temp: try temp ?? directories.workingDirectory)
        let states = rpuAvailability(sources, sample: sample, temp: service.temp, outputDirectory: outputDirectory, queue: queue)
        var seen = Set<URL>()
        var tasks: [JobTask] = []
        for source in sources where seen.insert(source).inserted {
            _ = try FileStamp(source)
            guard states[source] == .missing else { continue }
            let task = try JobTask(kind: "Extract RPU", input: source, sources: [source], outputs: [], temp: service.temp) { runner, log in
                do {
                    _ = try service.extract(source, sample: sample, outputDirectory: outputDirectory, runner: runner, log: log)
                }
                catch is NoRPUMetadata { log(LogEvent(job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, level: .tool, message: localized("No Dolby Vision RPU found"))) }
                return []
            }
            tasks.append(task)
        }
        guard !tasks.isEmpty else {
            // An Original RPU may have appeared since the availability scan.
            rpuRevision += 1
            return
        }
        let jobs = try queue.enqueue(tasks, tools: tools, batchID: batchID) { [weak self] _ in self?.rpuRevision += 1 }
        for job in jobs {
            registerRPUExtraction(job, sample: sample, outputDirectory: outputDirectory)
        }
    }
}

extension JobQueue {
    /// Until a new scan sees the files of finished jobs, their extraction still counts as running.
    func rpuAvailability(_ entries: [URL: RPUAvailabilityEntry], outdated: Bool = false) -> [URL: RPUAvailability] {
        var pending: [String: RPUAvailability] = [:]
        for job in jobs where job.status.active || job.status == .waiting || outdated && job.status == .done {
            for key in job.rpuExtractionKeys {
                if job.status != .waiting { pending[key] = .extracting }
                else if pending[key] == nil { pending[key] = .queued }
            }
        }
        return entries.mapValues { $0.state(pending: pending) }
    }
}
