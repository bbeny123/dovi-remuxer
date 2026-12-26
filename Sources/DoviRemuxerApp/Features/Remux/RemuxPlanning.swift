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
        var draft: Draft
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

    var sources: [Source]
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
                     runner: ToolRunner? = nil) async throws -> Self {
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
                    try plan.checkExistingOutput()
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
        guard !items.isEmpty, sampleError == nil, let working = try? directories.workingDirectory else { return nil }
        return planningInput(rules: rules(working: working))
    }

    /// Prepares only the sources that changed. Sources arrive one by one, and each arrival plans the whole list.
    private func planningSources(_ items: [RemuxSource], rules: BatchRules) -> [RemuxPlanningInput.Source] {
        let previous = plannedSources
        plannedSources = Dictionary(uniqueKeysWithValues: items.map { item in
            let id = ObjectIdentifier(item.inclusion)
            if let planned = previous[id], planned.item == item, planned.rules == rules { return (id, planned) }
            return (id, (item, rules, .init(item, rules: rules)))
        })
        return items.map { plannedSources[ObjectIdentifier($0.inclusion)]!.source }
    }

    private func planningInput(rules: BatchRules) -> RemuxPlanningInput {
        RemuxPlanningInput(sources: planningSources(items, rules: rules), selected: Set(items.filter(\.selected).map(\.url)), rules: rules,
                                  jobs: Dictionary(uniqueKeysWithValues: (queue?.jobs ?? []).map { ($0.id, $0.status) }), revision: planningRevision)
    }

    var currentPlanning: RemuxPlanningResult? { displayPlanning.currentResult }

    struct DisplayPlanning {
        let rules: BatchRules
        let workingDirectory: URL?
        let settingsError: Error?
        let input: RemuxPlanningInput?
        var result: RemuxPlanningResult?
        var currentResult: RemuxPlanningResult?
        var commandsReady = false
        var unchanged: Set<URL> = []
        var statuses: [URL: JobStatus] = [:]
        var previews: [URL: Result<RemuxPlan, Error>] = [:]

        func draft(for source: RemuxSource, at index: Int) -> RemuxPlanningInput.Source.Draft? {
            guard let input, input.sources.indices.contains(index),
                  input.sources[index].inclusion == ObjectIdentifier(source.inclusion) else { return nil }
            return input.sources[index].draft
        }

        func canCopy(_ url: URL) -> Bool { commandsReady || unchanged.contains(url) }
    }

    // Resolve the working directory once for the cards, rules, commands and footer.
    // Submission independently revalidates the inputs and filesystem.
    var displayPlanning: DisplayPlanning {
        // The tab and the footer read this separately. Both depend on the revision, also when they share the value.
        _ = displayRevision
        if let sharedDisplay { return sharedDisplay }
        let display = withObservationTracking { makeDisplayPlanning() } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.sharedDisplay = nil; self?.displayRevision += 1 }
        }
        sharedDisplay = display
        // Files can change without the model, so share the value only within one update.
        Task { sharedDisplay = nil }
        return display
    }
    private func makeDisplayPlanning() -> DisplayPlanning {
        let working: URL
        do { working = try directories.workingDirectory }
        catch { return DisplayPlanning(rules: rules(working: nil), workingDirectory: nil, settingsError: error, input: nil) }
        let rules = rules(working: working)
        let error = sampleError
        let input = items.isEmpty || error != nil ? nil : planningInput(rules: rules)
        var display = DisplayPlanning(rules: rules, workingDirectory: working, settingsError: error, input: input)
        guard let planning, let input else { return display }
        if planning.input == input {
            display.commandsReady = true
            display.currentResult = planning.result
            display.result = planning.result
        } else {
            // A title edit can keep Run enabled. Wait for the debounce before reading command metadata.
            display.currentResult = retitledPreview(input)
            let included = Set(items.filter { $0.status == .ready }.map { ObjectIdentifier($0.inclusion) })
            let urls = Set(planning.input.sources.filter { included.contains($0.inclusion) }.map(\.url))
            display.result = RemuxPlanningResult(plans: planning.result.plans.filter { urls.contains($0.key) },
                                                 previews: planning.result.previews.filter { urls.contains($0.key) }, allocations: displayedAllocations(input.rules, selected: input.selected))
            if planning.input.jobs == input.jobs, planning.input.revision == input.revision,
               planning.input.rules == input.rules, planning.input.selected == input.selected {
                display.unchanged = Set(zip(planning.input.sources, input.sources).compactMap { old, new in
                    old == new ? new.url : nil
                })
            }
        }
        display.statuses = outputJobStatuses(display.result)
        display.previews = presentedPreviews(display.result, statuses: display.statuses)
        if !display.commandsReady, let queue {
            for (source, preview) in display.previews {
                if case .failure(let error) = preview, let plan = display.result?.plans[source], queue.releasedOutput(error) { display.previews[source] = .success(plan) }
            }
        }
        return display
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
    var diskAllocations: [DiskAllocation] { displayPlanning.result?.allocations ?? [] }
    private func displayedAllocations(_ rules: BatchRules, selected: Set<URL>) -> [DiskAllocation] {
        guard let planning, planning.input.selected == selected,
              planning.input.rules.outputDirectory == rules.outputDirectory,
              planning.input.rules.tempDirectory == rules.tempDirectory,
              planning.input.rules.workingFiles == rules.workingFiles else { return [] }
        return planning.result.allocations
    }

    // A title-only edit leaves paths, conflicts and disk estimates intact unless it names a folder.
    private func retitledPreview(_ input: RemuxPlanningInput) -> RemuxPlanningResult? {
        guard let planning, planning.input.sources.count == input.sources.count else { return nil }
        var previous = planning.input
        var plans = planning.result.plans, previews = planning.result.previews
        var changed = false
        for (index, source) in input.sources.enumerated() where previous.sources[index] != source {
            guard case .request(let request) = source.draft,
                  case .success(let plan) = previews[source.url],
                  let updated = plan.updatingPreviewTitle(request.options.title) else { return nil }
            previous.sources[index].draft = .request(updated.request)
            plans[source.url] = updated
            previews[source.url] = .success(updated)
            changed = true
        }
        guard changed, previous == input else { return nil }
        return RemuxPlanningResult(plans: plans, previews: previews, allocations: planning.result.allocations)
    }

    func refreshPreviews() async {
        guard !Task.isCancelled, let input = planningInput else { return }
        let id = UUID()
        planningRead = id
        if let updated = retitledPreview(input) {
            planning = (input, updated)
            return
        }
        guard let result = try? await RemuxPlanningResult.read(input.sources, selected: input.selected, reservedPaths: queue?.reservedPaths ?? [],
                                                                estimating: input.rules),
              !Task.isCancelled, planningRead == id, input == planningInput else { return }
        planning = (input, result)
    }
}
