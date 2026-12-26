import Foundation
import DoviRemuxerCore

struct ExportPlanningInput: Equatable, Sendable {
    struct Source: Equatable, Sendable {
        let url: URL
        let selected: Bool
        let asset: MediaAsset?
        let stamp: FileStamp?
        let status: InputStatus
        let error: String?
        let trackIDs: Set<String>

        @MainActor init(_ item: ExportSource) {
            url = item.url; selected = item.selected; asset = item.asset; stamp = item.stamp
            status = item.status; error = item.error; trackIDs = item.trackIDs
        }

        func plan(options: ExportOptions) throws -> ExportPlan {
            var value = options
            value.trackIDs = trackIDs
            return try ExportPlan(input: url, asset: asset, options: value)
        }
    }

    let sources: [Source]
    let options: ExportOptions
    let outputDirectory: URL?
    let workingPath: String
    let workingDefaults: [String]
    let createSubfolder: Bool
    let pictureTimes: String?
    let needsFallbackFPS: Bool
    let reservedPaths: Set<URL>
    let revision: Int

    func resolvedOptions() throws -> ExportOptions {
        var value = options
        value.tempDirectory = try TemporaryStorage.resolve(workingPath, defaults: workingDefaults)
        value.outputDirectory = outputDirectory
        value.createSubfolder = createSubfolder
        value.pictureTimes = try pictureTimes.map(PictureTime.parse)
        try value.validate()
        try ExportPlan.validateSample(value, containsDualTrackDV7: sources.contains { $0.selected && $0.asset?.dualTrackDV7 != nil })
        if needsFallbackFPS {
            if value.kinds.contains(.edl) || value.kinds.contains(.cuts) && sources.contains(where: { $0.selected && $0.url.pathExtension.lowercased() == "edl" }) {
                _ = try SceneCuts.nominalFPS(value.fps)
            } else { _ = try MediaTime.fps(value.fps) }
        }
        return value
    }

    func read(estimates: Bool, configuration: Configuration = Configuration()) throws -> ExportPlanningResult {
        let settings = Result { try resolvedOptions() }
        let resolved = try? settings.get()
        let inputs = resolved == nil ? [] : Set(sources.map { $0.url.resolvingSymlinksInPath() })
        let reserved = resolved == nil ? [] : Set(reservedPaths.map { $0.resolvingSymlinksInPath() })
        let estimateOptions = resolved ?? options
        var plans: [URL: ExportPlan] = [:]
        var previews: [URL: Result<ExportPlan, Error>] = [:]
        var owners: [URL: [URL]] = [:]
        var allocations: [DiskAllocation] = []
        var selectedIndex = 0
        var pending: Set<URL> = []
        for source in sources {
            try Task.checkCancellation()
            let plan: Result<ExportPlan, Error>? = resolved.flatMap { value in
                source.status == .ready ? Result { try source.plan(options: value) } : nil
            }
            var reused: Set<URL> = []
            if let plan {
                previews[source.url] = plan.flatMap { value in
                    plans[source.url] = value
                    let paths = value.outputs.map { (output: $0, canonical: $0.resolvingSymlinksInPath()) }
                    let existing = Set(value.outputs.filter { FileManager.default.fileExists(atPath: $0.path) })
                    reused = value.reusableOutputs(in: existing, configuration: configuration)
                    if let conflict = paths.first(where: { inputs.contains($0.canonical) || existing.contains($0.output) && !reused.contains($0.output) }) {
                        return .failure(RemuxConflict(destination: conflict.output))
                    }
                    if source.selected {
                        for path in paths { owners[path.canonical, default: []].append(source.url) }
                    }
                    return .success(value)
                }
            } else if resolved != nil {
                previews[source.url] = .failure(DoviRemuxerError(source.error ?? source.status.title))
            }
            if source.selected {
                if estimates {
                    let estimate = if let plan { try? plan.get() } else { try? source.plan(options: estimateOptions) }
                    if let estimate {
                        allocations += estimate.diskAllocations(reusing: reused).map { $0.delayed(by: selectedIndex * 10) }
                    } else if estimateOptions.kinds.contains(.hevc) {
                        let directory = estimateOptions.outputDirectory ?? source.url.deletingLastPathComponent()
                        if let hevc = ExportPlan.hevcDiskAllocation(source.url, directory: directory, layers: estimateOptions.layers) {
                            allocations.append(hevc.delayed(by: selectedIndex * 10))
                        }
                    }
                }
                if source.status != .ready || source.stamp != (try? FileStamp(source.url)) { pending.insert(source.url) }
                selectedIndex += 1
            }
        }
        for (output, sources) in owners where sources.count > 1 || reserved.contains(output) {
            for source in sources {
                if sources.count > 1 { previews[source] = .failure(RemuxConflict(destination: output)) }
                else if case .success? = previews[source] { previews[source] = .failure(RemuxConflict(reservation: output)) }
            }
        }
        let selected = sources.filter(\.selected)
        let canSubmit = resolved != nil && !selected.isEmpty && selected.allSatisfy {
            $0.status == .pending || $0.status == .reading || $0.status == .ready && (try? previews[$0.url]?.get()) != nil
        } && (!pending.isEmpty || selected.contains { (try? previews[$0.url]?.get().items.isEmpty) == false })
        return ExportPlanningResult(settings: settings, plans: plans, previews: previews, allocations: allocations, pending: pending, canSubmit: canSubmit)
    }
}

struct ExportPlanningResult: Sendable {
    let settings: Result<ExportOptions, Error>
    let plans: [URL: ExportPlan]
    let previews: [URL: Result<ExportPlan, Error>]
    let allocations: [DiskAllocation]
    let pending: Set<URL>
    let canSubmit: Bool
    var needsAnalysis: Bool { !pending.isEmpty }

    var settingsError: Error? {
        if case .failure(let error) = settings { return error }
        return nil
    }
}

extension ExportModel {
    func outputJobStatuses(_ result: ExportPlanningResult?) -> [URL: JobStatus] {
        guard let result, let queue else { return [:] }
        var statuses: [URL: JobStatus] = [:]
        for (source, preview) in result.previews {
            guard case .failure(let error) = preview, let plan = result.plans[source] else { continue }
            statuses[source] = queue.outputJobStatus(error) { $0.export == plan }
        }
        return statuses
    }

    var planningInput: ExportPlanningInput {
        ExportPlanningInput(sources: items.map(ExportPlanningInput.Source.init), options: options,
                            outputDirectory: directories.outputDirectory, workingPath: tempPath, workingDefaults: directories.workingDefaults,
                            createSubfolder: createSubfolder, pictureTimes: automaticPictures || !options.kinds.contains(.png) ? nil : pictureTimes,
                            needsFallbackFPS: needsFallbackFPS, reservedPaths: queue?.reservedPaths ?? [], revision: planningRevision)
    }

    var lastOutputPlans: [(URL, Result<ExportPlan, Error>)] {
        guard let planning else { return [] }
        let stamps = Dictionary(uniqueKeysWithValues: planning.input.sources.map { ($0.url, $0.stamp) })
        return selected.compactMap { item in
            guard item.status == .ready, let stamp = item.stamp, stamps[item.url] == stamp,
                  case .success(let plan) = planning.result.previews[item.url] else { return nil }
            return (item.url, .success(plan))
        }
    }

    var currentPlanning: ExportPlanningResult? {
        guard let planning, planning.input == planningInput else { return nil }
        return planning.result
    }

    /// The last plan stays visible while an edit is planned. Submission always plans again.
    var displayPlanning: ExportPlanningResult? {
        guard let planning else { return nil }
        let input = planningInput
        guard planning.input != input else { return planning.result }
        let current = Dictionary(uniqueKeysWithValues: input.sources.map { ($0.url, $0) })
        let kept = Set(planning.input.sources.filter { old in
            current[old.url].map { $0.stamp == old.stamp && $0.status == old.status && $0.asset == old.asset } == true
        }.map(\.url))
        let result = planning.result
        return ExportPlanningResult(settings: result.settings, plans: result.plans.filter { kept.contains($0.key) },
                                    previews: result.previews.filter { kept.contains($0.key) }, allocations: result.allocations,
                                    pending: result.pending, canSubmit: result.canSubmit)
    }

    func refreshPreviews(_ input: ExportPlanningInput, configuration: Configuration) async {
        guard !Task.isCancelled else { return }
        let worker = Task.detached(priority: .userInitiated) { try input.read(estimates: true, configuration: configuration) }
        let result = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let result, input == planningInput else { return }
        planning = (input, result)
    }
}
