import AppKit
import Observation
import DoviRemuxerCore

@MainActor @Observable final class ExportModel {
    var items: [ExportSource] = []
    var roots: [URL] = []
    @ObservationIgnored private var session: SourceSession?
    @ObservationIgnored private var deferredInheritance = Set<ObjectIdentifier>()
    private var excluded = Set<URL>()
    private var discovered = Set<URL>()
    var options: ExportOptions {
        didSet {
            guard options.audioLanguages != oldValue.audioLanguages || options.srtLanguages != oldValue.srtLanguages
                || options.topsubsLanguages != oldValue.topsubsLanguages || options.skipCommentary != oldValue.skipCommentary else { return }
            for index in items.indices {
                for kind in [ExportKind.mp3, .srt, .topsubs] where items[index].matchesFilters(oldValue, kind: kind) {
                    items[index].applyFilters(options, kind: kind)
                }
            }
        }
    }
    var sampleLength: Double
    var queue: JobQueue?
    var directories: WorkspaceDirectories
    var outputPath: String { get { directories.outputPath } set { directories.outputPath = newValue } }
    var tempPath: String { get { directories.workingPath } set { directories.workingPath = newValue } }
    var createSubfolder: Bool { get { directories.createSubfolder } set { directories.createSubfolder = newValue } }
    var automaticPictures: Bool
    var pictureTimes: String
    var busy = false
    var readingMetadata = false
    var submitting = false
    var error: String?
    var status = localized("Choose inputs and export types")
    private var sourceListStatus: String {
        items.isEmpty ? localized("Choose inputs and export types") : localized("Sources: \(items.count)")
    }
    var planningRevision = 0
    var planning: (input: ExportPlanningInput, result: ExportPlanningResult)?
    @ObservationIgnored private var runner: ToolRunner?

    init(configuration: Configuration, directories: WorkspaceDirectories? = nil) {
        sampleLength = configuration.sampleLength
        self.directories = directories ?? DirectorySession(configuration: configuration).export
        options = ExportOptions(configuration: configuration)
        automaticPictures = configuration.export.automaticPictures; pictureTimes = configuration.export.pictureTimes
    }
    var needsDetection: Bool { selected.contains(where: \.needsAnalysis) }
    var selected: [ExportSource] { items.filter(\.selected) }
    func canRun(tools: Tools?) -> Bool {
        guard tools != nil, !selected.isEmpty else { return false }
        return canRun(tools: tools, planning: try? planningInput.read(estimates: false))
    }
    func canRun(tools: Tools?, planning: ExportPlanningResult?) -> Bool {
        tools != nil && !submitting && (!busy || readingMetadata) && planning?.canSubmit == true
    }
    var noOutputs: Bool { noOutputs(planning: try? planningInput.read(estimates: false)) }
    func noOutputs(planning: ExportPlanningResult?) -> Bool {
        guard let planning, !selected.isEmpty, !planning.needsAnalysis, planning.settingsError == nil else { return false }
        let plans = plans(from: planning.previews)
        return plans.count == selected.count && plans.allSatisfy { (try? $0.1.get().items.isEmpty) == true }
    }
    var settingsError: Error? {
        do { _ = try resolvedOptions(); return nil } catch { return error }
    }
    func resolvedOptions() throws -> ExportOptions { try planningInput.resolvedOptions() }
    var plans: [(URL, Result<ExportPlan, Error>)] {
        guard !selected.isEmpty else { return [] }
        return plans(from: previews)
    }
    func plans(from results: [URL: Result<ExportPlan, Error>]) -> [(URL, Result<ExportPlan, Error>)] {
        return selected.compactMap { item in results[item.url].map { (item.url, $0) } }
    }
    var previews: [URL: Result<ExportPlan, Error>] { (try? planningInput.read(estimates: false).previews) ?? [:] }
    var needsFallbackFPS: Bool {
        selected.contains { source in
            let ext = source.url.pathExtension.lowercased()
            let video = source.asset?.tracks.first { $0.kind == .video }
            let metadataInput = ["bin", "rpu", "txt", "edl", "hevc"].contains(ext) || video?.codec == "hevc"
            let needsRate = options.kinds.contains(.edl) && metadataInput || ext == "edl" && options.kinds.contains(.cuts)
                || ["bin", "rpu"].contains(ext) && options.kinds.contains(.rpu) && options.sampleSeconds != nil
            let rate = (video?.frameRate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return needsRate && (rate.isEmpty || (try? MediaTime.fps(rate)) == nil)
        }
    }
    func applyFilters(source: URL, kind: ExportKind? = nil) {
        if let index = items.firstIndex(where: { $0.url == source }) {
            items[index].applyFilters(options, kind: kind)
        }
    }
    func applyFiltersToAll(_ kind: ExportKind) {
        for index in items.indices { items[index].applyFilters(options, kind: kind) }
    }
    func detect(_ input: URL, context: RemuxModel) { analyze([input], context: context) }
    func analyzeSelected(context: RemuxModel) { analyze(selected.map(\.url), context: context) }
    private func analyze(_ inputs: [URL], context: RemuxModel) {
        let pending = items.filter { inputs.contains($0.url) && $0.needsAnalysis }
        guard !busy, !pending.isEmpty else { return }
        guard let tools = context.tools else { error = localized("Check the tool paths in Settings."); return }
        for source in pending where source.status == .failed { context.analysis.retry(source.url, context: context) }
        error = nil
        startMetadataRead(pending, context: context, tools: tools)
    }

    func remove(_ source: URL) {
        guard !busy || readingMetadata else { return }
        session?.remove([source]); excluded.insert(source)
        items.removeAll { $0.url == source }; roots.removeAll { $0 == source }
        status = sourceListStatus
    }
    func clear() {
        guard !busy || readingMetadata else { return }
        error = nil; planning = nil
        session?.clear(types: ExportPlan.inputExtensions)
        items = []; roots = []; excluded = []; discovered = []
        status = sourceListStatus
    }
    func synchronizeSources(_ context: RemuxModel, expandSingle: Bool = false) {
        session = context.session
        let urls = context.session.inputs.filter { ExportPlan.inputExtensions.contains($0.pathExtension.lowercased()) }
        guard urls != items.map(\.url) || items.contains(where: { $0.inclusion !== context.session.sourceInclusion($0.url) }) else { return }
        let previous = Dictionary(uniqueKeysWithValues: items.map { ($0.url, $0) })
        excluded.formUnion(Set(previous.keys).subtracting(urls))
        excluded.subtract(urls)
        let wasEmpty = items.isEmpty
        items = urls.map { url in
            let retained = previous[url].flatMap { $0.inclusion === context.session.sourceInclusion(url) ? $0 : nil }
            var source = retained ?? ExportSource(url: url)
            source.inclusion = context.session.sourceInclusion(url)
            if retained == nil {
                if busy { deferredInheritance.insert(ObjectIdentifier(source.inclusion)) }
                source.tracksExpanded = expandSingle && wasEmpty && urls.count == 1
                source.initialExpansionPending = !expandSingle && wasEmpty && urls.count == 1
            }
            return source
        }
        deferredInheritance.formIntersection(items.map { ObjectIdentifier($0.inclusion) })
        roots = roots.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true || urls.contains($0) }
        if !busy { status = sourceListStatus }
    }
    func inherit(_ context: RemuxModel, deferredOnly: Bool = false, expandSingle: Bool = false) {
        synchronizeSources(context)
        for i in items.indices {
            let source = items[i]
            if source.status != .ready,
               let shared = context.analysis.reads[source.url]?.status, shared == .pending || shared == .reading {
                items[i].status = shared; items[i].error = nil
            }
            if source.status == .pending, let issue = context.analysis.issue(source.url) {
                items[i].status = .failed; items[i].error = issue
            } else if source.status == .failed, context.analysis.reads[source.url]?.status == .ready {
                items[i].status = .pending; items[i].error = nil
            }
        }
        if expandSingle, items.count == 1, items[0].initialExpansionPending, items[0].status == .ready {
            items[0].tracksExpanded = true; items[0].initialExpansionPending = false
        }
        guard !busy, let tools = context.tools else { return }
        let pending = items.filter {
            ($0.status == .pending || $0.status == .reading || $0.status == .ready && $0.needsAnalysis)
                && (!deferredOnly || deferredInheritance.contains(ObjectIdentifier($0.inclusion)))
        }
        if deferredOnly { deferredInheritance.removeAll() }
        guard !pending.isEmpty else { return }
        startMetadataRead(pending, context: context, tools: tools)
    }

    private func startMetadataRead(_ pending: [ExportSource], context: RemuxModel, tools: Tools) {
        let id = UUID()
        let runner = ToolRunner()
        self.runner = runner
        busy = true; readingMetadata = true
        context.lightRunners[id] = runner
        context.lightInputs[id] = pending.map(\.url)

        Task {
            defer {
                if self.runner === runner { busy = false; readingMetadata = false; self.runner = nil }
                context.lightRunners.removeValue(forKey: id)
                context.lightInputs.removeValue(forKey: id)
            }
            do {
                try await readSources(pending, context: context, tools: tools, runner: runner)
            } catch is CancellationError {
                status = localized("Reading cancelled")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func readSources(_ sources: [ExportSource], context: RemuxModel, tools: Tools, runner: ToolRunner) async throws {
        try runner.clearTimeout()
        // Retire the whole requested batch, including sources not reached before cancellation.
        deferredInheritance.subtract(sources.map { ObjectIdentifier($0.inclusion) })
        for source in sources {
            let input = source.url
            guard let index = items.firstIndex(where: { $0.url == input && $0.inclusion === source.inclusion }), items[index].needsAnalysis else { continue }
            try runner.checkCancellation()
            let inclusion = items[index].inclusion
            items[index].status = .reading; items[index].error = nil; status = localized("Reading: \(input.lastPathComponent)")
            defer {
                if let index = items.firstIndex(where: { $0.url == input && $0.inclusion === inclusion }), items[index].status == .reading {
                    items[index].status = source.status; items[index].error = source.error
                    status = sourceListStatus
                }
            }
            do {
                let metadata = try await context.analysis.read(input, context: context, runner: runner)
                let stamp = metadata.stamp, asset = metadata.asset
                try runner.checkCancellation()
                guard let index = items.firstIndex(where: { $0.url == input && $0.inclusion === inclusion }) else { continue }
                guard tools === context.tools else { return }
                if asset == nil && ["mkv", "mp4", "ts", "m2ts", "hevc"].contains(input.pathExtension.lowercased()) {
                    items[index].status = .pending; continue
                }
                let changed = items[index].stamp != stamp
                items[index].asset = asset; items[index].stamp = stamp
                items[index].status = .ready; items[index].error = nil
                if changed { applyFilters(source: input) }
            } catch is CancellationError {
                guard let index = items.firstIndex(where: { $0.url == input && $0.inclusion === inclusion }) else {
                    try runner.checkCancellation()
                    continue
                }
                items[index].status = .failed; items[index].error = localized("Analysis cancelled. Retry to read metadata.")
                throw CancellationError()
            } catch {
                guard tools === context.tools else { return }
                if let index = items.firstIndex(where: { $0.url == input && $0.inclusion === inclusion }) {
                    items[index].asset = nil; items[index].status = .failed; items[index].error = error.localizedDescription
                }
            }
        }
        status = sourceListStatus
    }
    func choose(_ context: RemuxModel) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = localized("Videos, HEVC, RPU, SUP, TXT/EDL or folders")
        if panel.runModal() == .OK { add(panel.urls, context: context) }
    }
    @discardableResult func add(_ urls: [URL], context: RemuxModel, searchSubfoldersIfEmpty: Bool = true) -> Bool {
        guard !busy || readingMetadata, !urls.isEmpty, let tools = context.tools else { return false }
        session = context.session
        let id = UUID(), runner = ToolRunner(timeout: 20)
        self.runner = runner; context.lightRunners[id] = runner; context.lightInputs[id] = urls; busy = true; readingMetadata = false; error = nil
        var seen = Set<URL>()
        let scanRoots = (roots + urls).map { $0.resolvingSymlinksInPath() }.filter { seen.insert($0).inserted }
        let recursive = context.session.recursive, maxLevels = context.configuration.folderSearchLevels
        let recursionRevision = context.session.recursionRevision
        let searchDeeper = searchSubfoldersIfEmpty && context.session.searchSubfoldersIfEmpty && items.isEmpty
        // A scan must not undo newer removals or analyze replacements added after it began.
        let existingSources = Dictionary(uniqueKeysWithValues: context.session.inputs.map { ($0, context.session.sourceInclusion($0)) })
        Task {
            defer {
                if self.runner === runner { busy = false; readingMetadata = false; self.runner = nil }
                context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id)
            }
            do {
                let scan = try await Task.detached {
                    try Batch.discoverInputs(scanRoots, recursive: recursive, searchSubfoldersIfEmpty: searchDeeper, extensions: ExportPlan.inputExtensions, maxLevels: maxLevels, checkCancellation: runner.checkCancellation)
                }.value
                try runner.checkCancellation()
                let requested = Set(urls.map { $0.resolvingSymlinksInPath() })
                excluded.subtract(requested)
                let current = Set(context.session.inputs)
                let inputs = scan.inputs.filter { !excluded.contains($0) && (existingSources[$0] == nil || current.contains($0)) }
                context.session.updateRecursion(scan.recursive, ifUnchangedSince: recursionRevision)
                context.lightInputs[id] = inputs; roots = scanRoots
                let removed = Set(discovered.subtracting(inputs).filter {
                    current.contains($0) && existingSources[$0] === context.session.sourceInclusion($0)
                })
                items.removeAll { removed.contains($0.url) }
                context.session.remove(Array(removed))
                discovered = Set(inputs)
                context.session.add(inputs.filter { !current.contains($0) || requested.contains($0) })
                synchronizeSources(context, expandSingle: true)
                let sources = items.filter { (existingSources[$0.url] === $0.inclusion || !current.contains($0.url)) && $0.needsAnalysis }
                for source in sources where context.analysis.reads[source.url]?.status == .failed {
                    context.analysis.retry(source.url, context: context)
                }
                readingMetadata = true
                try await readSources(sources, context: context, tools: tools, runner: runner)
                if items.contains(where: { $0.status == .pending }) {
                    status = localized("Sources added: \(items.count) · Metadata queued")
                } else if items.isEmpty, inputs.isEmpty { status = localized("No supported inputs found.") }
            } catch is CancellationError { status = localized("Reading cancelled") }
            catch { self.error = error.localizedDescription }
        }
        return true
    }
    func cancel() { runner?.cancel() }
    func chooseDirectory(temp: Bool) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            if temp { tempPath = url.path } else { outputPath = url.path }
        }
    }
    private func submissionSnapshot(_ context: RemuxModel) -> SubmissionSnapshot {
        SubmissionSnapshot(sources: selected.map { ($0.url, $0.inclusion) }, extensions: ExportPlan.inputExtensions,
                           directories: directories, context: context)
    }
    func submit(context: RemuxModel, queue: JobQueue) {
        self.queue = queue
        guard !submitting, !busy || readingMetadata, !selected.isEmpty else { return }
        do {
            guard let tools = context.tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings.")) }
            let snapshot = submissionSnapshot(context), input = planningInput
            try snapshot.validate(submissionSnapshot(context), session: context.session)
            let id = UUID(), runner = ToolRunner()
            self.runner = runner; busy = true; readingMetadata = false; submitting = true; error = nil
            context.lightRunners[id] = runner; context.lightInputs[id] = selected.map(\.url)
            Task {
                defer { busy = false; submitting = false; self.runner = nil; context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id) }
                do {
                    @MainActor func plan(_ input: ExportPlanningInput) async throws -> ExportPlanningResult {
                        let configuration = context.configuration
                        let result = try await runner.waitFor(Task.detached(priority: .userInitiated) {
                            try input.read(estimates: false, configuration: configuration)
                        })
                        try runner.checkCancellation()
                        try snapshot.validate(submissionSnapshot(context), session: context.session)
                        return result
                    }
                    var preparedInput = input
                    var result = try await plan(preparedInput)
                    guard result.canSubmit else { planningRevision += 1; return }
                    if result.needsAnalysis {
                        let pending = result.pending
                        try await readSources(selected.filter { pending.contains($0.url) }, context: context, tools: tools, runner: runner)
                        try runner.checkCancellation()
                        try snapshot.validate(submissionSnapshot(context), session: context.session)
                        preparedInput = planningInput
                        result = try await plan(preparedInput)
                    }
                    try await enqueue(result, input: preparedInput, snapshot: snapshot, context: context, queue: queue, tools: tools, runner: runner)
                } catch is CancellationError { status = localized("Reading cancelled") }
                catch { self.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }
    private func enqueue(_ result: ExportPlanningResult, input: ExportPlanningInput, snapshot: SubmissionSnapshot,
                         context: RemuxModel, queue: JobQueue, tools: Tools, runner: ToolRunner) async throws {
        let selected = input.sources.filter(\.selected)
        guard !result.needsAnalysis, selected.allSatisfy({ (try? result.previews[$0.url]?.get()) != nil }) else {
            status = localized("Review the source errors."); planningRevision += 1; return
        }
        let options = try result.settings.get(), service = context.rpuServiceFor(tools, temp: options.tempDirectory)
        let jobs = try await runner.waitFor(Task.detached(priority: .userInitiated) {
            try selected.compactMap { source -> JobQueue.PreparedJob? in
                try Task.checkCancellation()
                guard let plan = try result.previews[source.url]?.get(), !plan.items.isEmpty else { return nil }
                guard try FileStamp(source.url) == source.stamp else { throw DoviRemuxerError(localized("Input changed since metadata was read.")) }
                return try JobQueue.PreparedJob(plan.task(tools: tools, service: service))
            }
        })
        try runner.checkCancellation()
        try snapshot.validate(submissionSnapshot(context), session: context.session)
        guard !jobs.isEmpty else { error = nil; status = localized("No outputs to export."); return }
        let publishesFullLayers = options.sampleSeconds == nil && options.kinds.contains(.hevc)
            && !options.layers.isDisjoint(with: [.base, .enhancement])
        let entries = try queue.enqueue(prepared: jobs, tools: tools) { [weak context] job in
            if publishesFullLayers, job.input.pathExtension.lowercased() == "mkv",
               job.results.contains(where: { $0.pathExtension == "hevc" }) {
                context?.exportedFELLayersRevision += 1
            }
        }
        if context.configuration.rememberOutputDirectory { directories.rememberOutput() }
        error = nil; status = ""
        queue.confirmSubmission(entries, in: .export, message: localized("Export jobs queued: \(jobs.count)"))
    }
}
