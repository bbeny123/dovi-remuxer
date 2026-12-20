import Foundation
import DoviRemuxerCore

struct RemuxPlanningInput: Equatable, Sendable {
    struct Source: Hashable, Sendable {
        enum Draft: Hashable, Sendable {
            case request(RemuxRequest)
            case invalidL5(RemuxL5Error)
            case unavailable(String)
        }

        let url: URL
        let inclusion: ObjectIdentifier
        let draft: Draft
        let asset: MediaAsset?
        let rpuEnabled: Bool

        @MainActor init(_ item: RemuxSource, rules: BatchRules) {
            url = item.url
            inclusion = ObjectIdentifier(item.inclusion)
            asset = item.asset
            rpuEnabled = item.effectiveRPU(rules: rules).enabled
            do {
                try item.validateL5(rules: rules)
                draft = .request(try item.request(rules: rules))
            } catch let error as RemuxL5Error {
                draft = .invalidL5(error)
            } catch {
                draft = .unavailable(error.localizedDescription)
            }
        }

        func plan() throws -> RemuxPlan {
            switch draft {
            case .request(let request): try request.plan()
            case .invalidL5(let error): throw error
            case .unavailable(let message): throw DoviRemuxerError(message)
            }
        }

        func diskAllocations(plan: RemuxPlan?, rules: BatchRules, offset: Int) -> [DiskAllocation] {
            if let plan, let allocations = try? plan.diskAllocations() {
                return allocations.map { $0.delayed(by: offset) }
            }
            let directory = rules.outputDirectory ?? url.deletingLastPathComponent()
            let size = DiskSpace.videoSize(url, asset: asset, sample: rules.sampleSeconds)
            var files = [DiskAllocation(localized("Final output"), directory: directory, bytes: size, start: offset + 3)]
            if rpuEnabled {
                for (kind, start, end) in [(WorkingFileKind.baseHEVC, 0, 2), (.hybridHEVC, 1, 4), (.muxMKV, 2, 4)] {
                    if let path = try? rules.workingFiles.directory(kind, source: url, output: directory, temp: rules.tempDirectory) {
                        files.append(DiskAllocation(kind.title, directory: path, bytes: size, start: offset + start, end: offset + end))
                    }
                }
            }
            return files
        }
    }

    let sources: [Source]
    let selected: Set<URL>
    let rules: BatchRules
    let jobs: [UUID: JobStatus]
    let revision: Int
}

struct RemuxPlanningResult: Sendable {
    // Keep valid plans available for estimates even if publication would conflict.
    let plans: [URL: RemuxPlan]
    let previews: [URL: Result<RemuxPlan, Error>]
    let allocations: [DiskAllocation]

    static func read(_ sources: [RemuxPlanningInput.Source], selected: Set<URL>, reservedPaths: Set<URL>, estimating rules: BatchRules? = nil,
                     configuration: Configuration, runner: ToolRunner? = nil) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) {
            var plans: [URL: RemuxPlan] = [:]
            var previews: [URL: Result<RemuxPlan, Error>] = [:]
            var allocations: [DiskAllocation] = [], offset = 0
            for source in sources {
                try Task.checkCancellation()
                try runner?.checkCancellation()
                previews[source.url] = Result {
                    let plan = try source.plan()
                    plans[source.url] = plan
                    try plan.checkExistingOutput(configuration: configuration)
                    return plan
                }
                if let rules, selected.contains(source.url) {
                    allocations += source.diskAllocations(plan: plans[source.url], rules: rules, offset: offset)
                    offset += 10
                }
            }
            let selectedPlans = sources.filter { selected.contains($0.url) }.compactMap { try? previews[$0.url]?.get() }
            if !reservedPaths.isEmpty, !selectedPlans.isEmpty {
                let reserved = try Set(reservedPaths.map { path in
                    try Task.checkCancellation()
                    try runner?.checkCancellation()
                    return path.resolvingSymlinksInPath()
                })
                for plan in selectedPlans {
                    try Task.checkCancellation()
                    try runner?.checkCancellation()
                    let outputs = [plan.output] + [plan.rpuOutput].compactMap { $0 }
                        + plan.subtitles.filter { $0.source.resolvingSymlinksInPath() != $0.destination.resolvingSymlinksInPath() }.map(\.destination)
                    if let output = outputs.first(where: { reserved.contains($0.resolvingSymlinksInPath()) }) {
                        previews[plan.request.asset.url] = .failure(RemuxConflict(reservation: output))
                    }
                }
            }
            try Task.checkCancellation()
            try runner?.checkCancellation()
            for (url, problem) in Batch.conflicts(in: selectedPlans) { previews[url] = .failure(problem) }
            return Self(plans: plans, previews: previews, allocations: allocations)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

extension RemuxWorkspace {
    var selectedPlanningSources: [RemuxPlanningInput.Source] {
        let rules = rules
        return items.filter(\.selected).map { .init($0, rules: rules) }
    }

    var planningInput: RemuxPlanningInput? {
        guard settingsError == nil, !items.isEmpty else { return nil }
        let rules = rules
        return RemuxPlanningInput(sources: items.map { .init($0, rules: rules) }, selected: Set(items.filter(\.selected).map(\.url)), rules: rules,
                                  jobs: Dictionary(uniqueKeysWithValues: (queue?.jobs ?? []).map { ($0.id, $0.status) }), revision: planningRevision)
    }

    var currentPlanning: RemuxPlanningResult? {
        guard let planning, planning.input == planningInput else { return nil }
        return planning.result
    }

    var previews: [URL: Result<RemuxPlan, Error>] { currentPlanning?.previews ?? [:] }
    func outputJobStatuses(_ result: RemuxPlanningResult?) -> [URL: JobStatus] {
        guard let result, let queue else { return [:] }
        var statuses: [URL: JobStatus] = [:]
        for (source, preview) in result.previews {
            guard case .failure(let error) = preview, let plan = result.plans[source] else { continue }
            statuses[source] = queue.outputJobStatus(error) { $0.remuxDraft == plan.request }
        }
        return statuses
    }

    func presentedPreviews(_ result: RemuxPlanningResult?, statuses: [URL: JobStatus]) -> [URL: Result<RemuxPlan, Error>] {
        var previews = result?.previews ?? [:]
        for source in statuses.keys {
            if let plan = result?.plans[source] { previews[source] = .success(plan) }
        }
        return previews
    }
    var diskAllocations: [DiskAllocation] { currentPlanning?.allocations ?? [] }

    func refreshPreviews(configuration: Configuration = Configuration()) async {
        guard !Task.isCancelled, let input = planningInput else { return }
        let id = UUID()
        planningRead = id
        guard let result = try? await RemuxPlanningResult.read(input.sources, selected: input.selected, reservedPaths: queue?.reservedPaths ?? [],
                                                                estimating: input.rules, configuration: configuration),
              !Task.isCancelled, planningRead == id, input == planningInput else { return }
        planning = (input, result)
    }
}
