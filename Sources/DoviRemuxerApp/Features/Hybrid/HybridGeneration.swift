import AppKit
import DoviRemuxerCore
import Synchronization

struct HybridRPUAvailabilityRequest: Equatable {
    struct Scope: Equatable {
        let sources: [RPUExtractionRequest]
        let tools: ObjectIdentifier
        let findAtSource: Bool
        let findInOutput: Bool
        let cleanup: Int
    }
    let scope: Scope
    let revision: Int
    let sourcesRevision: Int
}

extension HybridModel {
    var generatePlan: Result<GeneratePlan, Error> { Result {
        guard let base else { throw DoviRemuxerError(localized("Choose Base.")) }
        var value = generationOptions
        value.remux = try planRemux()
        value.output = options.output
        value.fix = options.fix; value.fps = options.fps
        value.transferLevels = operation == .generateTransfer
        value.donorShift = options.sync == .manual ? options.shift : detectedShift
        value.donorSync = options.sync
        value.donorSources = donorSources
        return try GeneratePlan(source: base, asset: asset, tracks: outputTracks, options: value, donor: donor, donorAsset: outputDonorAsset)
    } }
    func resolvedOptions() -> HybridOptions {
        var value = options
        value.remux.createSubfolder = createSubfolder
        value.donorSources = donorSources
        value.remux.keepChapters = effectiveChapters != .none
        value.remux.chapterSource = effectiveChapters == .donor ? donor : nil
        value.automaticShift = value.sync == .auto ? detectedShift : nil
        value.wholeRPU = operation == .donor
        value.useDonorRPU = operation != .base
        return value
    }
    private var outputBaseDirectory: URL? {
        directories.outputDirectory ?? base?.deletingLastPathComponent()
    }
    var rpuOutputDirectory: URL? {
        let subfolder = outputSubfolder
        return subfolder.isEmpty ? outputBaseDirectory : outputBaseDirectory?.appendingPathComponent(subfolder, isDirectory: true)
    }
    private func planRemux() throws -> RemuxOptions {
        guard let output = outputBaseDirectory else { throw DoviRemuxerError(localized("Choose Base.")) }
        var value = resolvedOptions().remux
        value.tempDirectory = try directories.workingDirectory
        value.outputDirectory = output
        return value
    }
    var cutsFPS: String { options.fps.isEmpty ? asset?.tracks.video?.frameRate ?? "" : options.fps }
    var effectiveChapters: HybridChapterSource {
        chapterOverride ?? defaultChapters
    }
    var defaultChapters: HybridChapterSource {
        switch defaults.chapters {
        case .none: return .none
        case .base: return chapterSourceAvailable(.base) ? .base : .none
        case .fallback:
            if chapterSourceAvailable(.base) { return .base }
            return chapterSourceAvailable(.donor) ? .donor : .none
        }
    }
    func chapterSourceAvailable(_ source: HybridChapterSource) -> Bool {
        switch source {
        case .none: return true
        case .base: return base != nil && (asset?.chapterCount ?? 0) > 0
        case .donor: return donor != nil && (donorAsset?.chapterCount ?? 0) > 0
        }
    }
    var donorTimingNeeded: Bool {
        donorRPUTimingNeeded || donorMuxTimingNeeded
    }
    var donorRPUTimingNeeded: Bool {
        guard donor != nil else { return false }
        if operation == .transfer || operation == .donor { return true }
        if operation.generates && generationOptions.cuts == .donor { return true }
        if generationPrepared?.usesDonorL5 == true && generationPrepared?.outputL5.isVariable == true { return true }
        if donorMetadataShiftRequired || options.fix.l5Mode == .donor && generationPrepared == nil { return true }
        return false
    }
    var donorFPSWarning: String? {
        guard donorMuxTimingNeeded else { return nil }
        let detected = asset?.tracks.video?.frameRate
        let baseFPS = options.fps.isEmpty || prepared?.usesOriginalTiming == true ? detected : options.fps
        return HybridPlan.donorFPSWarning(base: baseFPS, donor: donorAsset?.tracks.video?.frameRate)
    }
    func updateCapabilities(_ context: RemuxModel) {
        guard let tools = context.tools else { return }
        let service = (try? directories.workingDirectory).map { context.rpuServiceFor(tools, temp: $0) }
        func state(_ source: URL?, asset: MediaAsset?, useGenerateProbe: Bool = false) -> SourceRPUState {
            guard let source else { return .absent }
            if source.isRPU || service?.cachedExtraction(source, outputDirectory: rpuOutputDirectory) != nil { return .present }
            if service?.hasNoRPU(source) == true { return .absent }
            guard let video = asset?.tracks.video else { return .unknown }
            if video.dvProfile != nil || video.dvSignalled { return .present }
            if useGenerateProbe, service?.hasNoRPU(source, sampleSeconds: GeneratePlan.baseRPUProbeSeconds) == true { return .absent }
            return video.dvUncertain ? .unknown : .absent
        }
        baseRPUState = state(base, asset: asset, useGenerateProbe: operation.generates)
        donorRPUState = state(donor, asset: donorAsset)
        if operation == .generateTransfer, baseRPUState == .absent { setOperation(.generateInject) }
    }
    func rpuAvailability(_ request: RPUExtractionRequest, context: RemuxModel, queue: JobQueue) -> RPUAvailability? {
        displayed(request.availability(context: context, queue: queue), for: request)
    }
    func rpuAvailabilityRequest(_ context: RemuxModel) -> HybridRPUAvailabilityRequest? {
        guard let tools = context.tools, let sources = try? rpuExtractions(), !sources.isEmpty else { return nil }
        return HybridRPUAvailabilityRequest(
            scope: .init(sources: sources, tools: ObjectIdentifier(tools), findAtSource: context.configuration.findRPUAtSource,
                         findInOutput: context.configuration.findRPUInOutput, cleanup: context.tempCleanupGeneration),
            revision: context.rpuRevision, sourcesRevision: context.session.sourcesRevision)
    }
    func visibleRPUAvailability(_ request: HybridRPUAvailabilityRequest?, queue: JobQueue) -> [URL: RPUAvailability] {
        guard let request, let snapshot = rpuAvailabilitySnapshot, snapshot.scope == request.scope else { return [:] }
        let states = queue.rpuAvailability(snapshot.entries, outdated: snapshot.revision != request.revision)
        return request.scope.sources.reduce(into: [:]) { $0[$1.source] = displayed(states[$1.source], for: $1) }
    }
    func refreshRPUAvailability(_ request: HybridRPUAvailabilityRequest?, context: RemuxModel) async {
        guard let request, let tools = context.tools, let temp = request.scope.sources.first?.temp else { return }
        let entries = await Self.scan(request.scope.sources, service: context.rpuServiceFor(tools, temp: temp))
        guard !Task.isCancelled, request == rpuAvailabilityRequest(context) else { return }
        rpuAvailabilitySnapshot = (request.scope, entries, request.revision)
    }
    @concurrent private static func scan(_ sources: [RPUExtractionRequest], service: RPUService) async -> [URL: RPUAvailabilityEntry] {
        sources.reduce(into: [:]) { $0[$1.source] = $1.entry(service: service) }
    }
    private func displayed(_ availability: RPUAvailability?, for request: RPUExtractionRequest) -> RPUAvailability? {
        if availability == .missing, operation.generates, request.source == base, baseRPUState == .absent { return .noDV }
        return availability
    }
    var baseRPUAvailable: Bool { base != nil && baseRPUState != .absent }
    var donorRPUAvailable: Bool { donor != nil && donorRPUState != .absent }
    func operationAvailable(_ operation: HybridOperation, context: RemuxModel) -> Bool {
        guard operation.available(base: baseRPUState, donor: donorRPUState, hasDonor: donor != nil) else { return false }
        return !operation.generates || canResume || context.tools?.paths["cm_analyze"] != nil
    }
    func generationIssue(context: RemuxModel) -> String? {
        let issues = generationIssues(context: context)
        return issues.analysis ?? issues.fel
    }
    func generationIssues(context: RemuxModel) -> (analysis: String?, fel: String?) {
        guard operation.generates, !canResume, let tools = context.tools else { return (nil, nil) }
        do { try GenerateDependencies.requireAnalysis(tools: tools) }
        catch { return (error.localizedDescription, nil) }
        do {
            if let prepared = generationPrepared { try GenerateDependencies.requireFEL(prepared: prepared, reconstruct: generationOptions.reconstructFEL, configuration: context.configuration) }
        } catch { return (nil, error.localizedDescription) }
        return (nil, nil)
    }
    var mayHaveFEL: Bool {
        asset?.tracks.video.map { $0.dvProfile == 7 && $0.enhancementLayer != "MEL" } ?? false
    }
    /// The analysed picture should match the output: with FEL when it stays, BL only when it is removed.
    var felInputWarning: String? {
        let removesEL = operation.method == .replace || options.fix.convertP7.converts(profile: 7, layer: "FEL")
        guard generationOptions.reconstructFEL == removesEL else { return nil }
        return removesEL
            ? localized("Output removes EL, so analysis includes picture data that the output will not have. BL only matches the output.")
            : localized("The enhancement layer is excluded from analysis.")
    }
    func setRPUSource(_ source: HybridRPUSource?) {
        guard let source else { rpuSource = nil; invalidate(); return }
        switch source {
        case .base: setOperation(.base)
        case .donor: setOperation(baseRPUState == .absent ? .donor : .transfer)
        case .generate: setOperation(baseRPUState == .absent ? .generateInject : .generateTransfer)
        }
    }
    func setMethod(_ method: HybridMethod) {
        if rpuSource == .generate { setOperation(method == .transfer ? .generateTransfer : .generateInject) }
        else if rpuSource == .donor { setOperation(method == .transfer ? .transfer : .donor) }
    }
    func setLevelPreset(_ preset: HybridLevelPreset) {
        levelPreset = preset
        if let levels = preset.levels { options.levels = levels; levelsText = levels.map(String.init).joined(separator: ", ") }
    }
    func setOperation(_ operation: HybridOperation) {
        self.operation = operation
        if operation.generates { options.remux.sampleSeconds = nil }
        lastAutomaticKey = nil
    }
    var shiftText: String { options.sync == .manual ? String(options.shift) : "" }
    func setShiftText(_ text: String, session: SourceSession) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setSync(.auto, session: session)
        } else if let value = Int(text) { setShift(value, session: session) }
    }
    func setL5(_ area: ActiveArea, analysis: Bool) {
        if analysis { generationOptions.analysisL5.area = area; generationOptions.analysisL5.l5Mode = .manual }
        else { options.fix.area = area; options.fix.l5Mode = .manual }
    }
    func selectProRes(_ stamp: FileStamp?) {
        var value = generationOptions
        guard let stamp else {
            value.newProResID = UUID(); value.prores = nil
            generationOptions = value; return
        }
        guard let movie = proresMovies.first(where: { $0.stamp == stamp }) else { return }
        value.prores = stamp; value.newProResID = nil
        if let fel = movie.reconstructedFEL { value.reconstructFEL = fel }
        generationOptions = value
    }
    func chooseProRes() {
        let panel = NSOpenPanel(); panel.message = localized("ProRes file"); panel.allowedContentTypes = [.quickTimeMovie]
        if panel.runModal() == .OK, let url = panel.url { loadProRes(url) }
    }
    func loadProRes(_ url: URL) {
        do {
            var value = generationOptions
            value.prores = try FileStamp(url); value.newProResID = nil
            generationOptions = value
        } catch { self.error = error.localizedDescription }
    }
    func chooseCuts() {
        let panel = NSOpenPanel(); panel.message = localized("Scene cuts (TXT or EDL)")
        if panel.runModal() == .OK, let url = panel.url {
            selectCuts(.file(url))
        }
    }
    func chooseAnalysisJSON() {
        let panel = NSOpenPanel(); panel.message = localized("Variable analysis L5 (JSON)")
        if panel.runModal() == .OK, let url = panel.url {
            generationOptions.analysisL5.l5File = url; generationOptions.analysisL5.l5Mode = .file
        }
    }
    func detectL5(analysis: Bool, context: RemuxModel) {
        guard !busy, !analyzing, let base, let tools = context.tools else { return }
        applyL5DetectionSettings(context.configuration.l5Settings)
        let runner = ToolRunner(timeout: 90), id = UUID(), token = generation
        let previous = analysis ? generationOptions.analysisL5 : options.fix
        let settings = context.configuration.l5Settings
        let temp: URL, stamp: FileStamp
        do { temp = try directories.workingDirectory; stamp = try FileStamp(base) }
        catch { self.error = error.localizedDescription; return }
        self.runner = runner; analyzing = true; error = nil
        context.lightRunners[id] = runner; context.lightInputs[id] = [base]
        Task {
            defer { if self.runner === runner { analyzing = false; self.runner = nil }; context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id) }
            @MainActor func isCurrent() -> Bool {
                let current = analysis ? generationOptions.analysisL5 : options.fix
                return self.runner === runner && tools === context.tools && token == generation && self.base == base
                    && current.l5Mode == previous.l5Mode && current.area == previous.area
                    && current.l5File == previous.l5File && current.detectionArea == previous.detectionArea
                    && settings == context.configuration.l5Settings
            }
            do {
                let result = await Task.detached {
                    Result {
                        try L5Detection.detect(base, settings: settings, tools: tools,
                            temp: temp, runner: runner, log: { event in Task { @MainActor in context.append(event) } })
                    }
                }.value
                try runner.checkCancellation()
                guard isCurrent() else { return }
                guard try FileStamp(base) == stamp else {
                    if reportChangedSources() { return }
                    throw DoviRemuxerError(localized("Source changed while reading metadata. Retry to update it."))
                }
                let area: ActiveArea?, warning: Bool, issue: String?
                switch result {
                case .success(let detection):
                    l5Detection = detection; l5DetectionStamp = stamp
                    context.l5Preview.remember(detection, source: base, settings: settings)
                    area = detection.majorityArea; warning = detection.status != .consistent
                    issue = area == nil ? localized("L5 detection has no majority. Inspect L5 or set Constant") : nil
                case .failure(let failure):
                    if failure is CancellationError { throw CancellationError() }
                    l5Detection = nil; l5DetectionStamp = nil
                    area = nil; warning = false
                    issue = localized("L5 detection failed: \(failure.localizedDescription)")
                }
                if analysis {
                    generationOptions.analysisL5.l5Mode = .detection
                    generationOptions.analysisL5.detectionArea = area
                    generationOptions.analysisL5.detectionWarning = warning
                    analysisL5DetectionError = issue
                } else {
                    options.fix.l5Mode = .detection; options.fix.detectionArea = area
                    options.fix.detectionWarning = warning
                    outputL5DetectionError = issue
                }
            } catch is CancellationError { if self.runner === runner { status = localized("L5 detection cancelled") } }
            catch { if isCurrent() { self.error = error.localizedDescription } }
        }
    }
    func prepareGenerate(context: RemuxModel) {
        guard sourceIssues.isEmpty, let tools = context.tools, !busy, !analyzing else { return }
        generationPrepared = nil; l5PreparationError = nil; previewCancelled = false
        guard let plan = try? generatePlan.get() else { lastAutomaticKey = nil; return }
        let token = generation, key = automaticKey, revision = context.rpuRevision, cleanup = context.tempCleanupGeneration
        let shiftInputs = shiftSources
        let service = context.rpuServiceFor(tools, temp: plan.options.remux.tempDirectory)
        let discovery: GeneratePlan, inputs: [URL], stamps: [FileStamp]
        do {
            var options = plan.options
            if let selected = options.prores, !FileManager.default.fileExists(atPath: selected.path) { options.prores = nil }
            if let repaired = options.prores.flatMap(MOVMasteringMinimum.repaired) { options.prores = repaired }
            discovery = try GeneratePlan(source: plan.source, asset: plan.asset, tracks: plan.tracks, options: options, donor: plan.donor, donorAsset: plan.donorAsset)
            inputs = try discovery.inputFiles(); stamps = try inputs.map(FileStamp.init)
        } catch { self.error = error.localizedDescription; return }
        let runner = ToolRunner(timeout: 90), id = UUID()
        self.runner = runner; previewRunner = runner; analyzing = true; error = nil
        context.lightRunners[id] = runner; context.lightInputs[id] = inputs
        Task {
            defer { if self.runner === runner { analyzing = false; self.runner = nil }; context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id) }
            let result = await Task.detached { Result {
                try GenerateDependencies.requireAnalysis(tools: tools)
                let log: LogSink = { event in Task { @MainActor in context.append(event) } }
                let movies = try discovery.availableProRes(service: service, runner: runner, log: log)
                return (movies, discovery.options.prores, Result { try discovery.preview(service: service, runner: runner, log: log) })
            } }.value
            guard token == generation, key == automaticKey, revision == context.rpuRevision, cleanup == context.tempCleanupGeneration else { return }
            do { try runner.checkCancellation() }
            catch { if !(error is CancellationError) { self.error = error.localizedDescription }; return }
            guard (try? discovery.inputFiles().map(FileStamp.init)) == stamps else {
                lastAutomaticKey = nil
                if !reportChangedSources() { error = localized("Source changed while reading metadata. Retry to update it.") }
                return
            }
            switch result {
            case .success(let (movies, selected, prepared)):
                let movie: ProResMovie?
                switch prepared {
                case .success(let value): movie = value.prores
                case .failure:
                    if discovery.options.newProResID != nil { movie = nil }
                    else { movie = selected == nil ? movies.first : movies.first { $0.stamp == selected } }
                }
                guard movie.map({ (try? FileStamp($0.url)) == $0.stamp }) ?? true else {
                    proresMovies = []; lastAutomaticKey = nil
                    error = localized("Source changed while reading metadata. Retry to update it."); return
                }
                proresMovies = movies
                if generationOptions.prores != selected { generationOptions.prores = selected }
                switch prepared {
                case .success(let value):
                    generationPrepared = value
                    if plan.options.donorSync == .auto, !value.trimsBase, let shift = value.donorShift {
                        rememberDetectedShift(shift, warning: value.shiftWarning, sources: shiftInputs, session: context.session)
                    }
                    status = value.mastering == nil ? localized("Choose an MDL preset before Generate.") : localized("Ready for Generate")
                case .failure(let failure):
                    donorMetadataShiftRequired = (failure as? DonorShiftRequired)?.usesDonorMetadata == true
                    if let failure = failure as? L5ResolutionError { l5PreparationError = failure; status = "" }
                    else if failure is RPUExtractionRequired { status = failure.localizedDescription }
                    else if !(failure is CancellationError), !canResume { error = failure.localizedDescription }
                }
                lastAutomaticKey = refreshKey(context)
                if !folderChanged { await refreshWorkingFiles(context: context) }
            case .failure(let failure): if !(failure is CancellationError), !canResume { error = failure.localizedDescription }
            }
        }
    }
    func extractGenerationBase(_ request: RPUExtractionRequest, context: RemuxModel, queue: JobQueue, batchID: UUID?) throws {
        guard rpuAvailability(request, context: context, queue: queue) == .missing, let tools = context.tools else { return }
        let plan = try generatePlan.get(), service = context.rpuServiceFor(tools, temp: request.temp)
        let task = try JobTask(kind: "Extract RPU", input: request.source, sources: [request.source], outputs: [], temp: request.temp) { runner, log in
            do { _ = try plan.extractRPU(service: service, runner: runner, log: log) }
            catch is NoRPUMetadata { log(LogEvent(job: plan.source.lastPathComponent, stage: LogStage.rpuExtraction, source: plan.source, level: .tool, message: localized("No Dolby Vision RPU found"))) }
            return []
        }
        let jobs = try queue.enqueue([task], tools: tools, batchID: batchID) { [weak context] _ in context?.rpuRevision += 1 }
        for job in jobs { context.registerRPUExtraction(job, outputDirectory: request.outputDirectory) }
    }
    /// Full RPU supersedes a prefix estimate without replacing a manual override.
    func refreshFullShift(context: RemuxModel) {
        guard options.sync == .auto, !quickShifts.isEmpty, let pair = shiftSources.map(Set.init), quickShifts.contains(pair),
              let base, let donor, context.session.manualShift(base, donor) == nil,
              let tools = context.tools, let temp = try? directories.workingDirectory else { return }
        let service = context.rpuServiceFor(tools, temp: temp)
        guard service.cachedExtraction(base, outputDirectory: rpuOutputDirectory) != nil,
              service.cachedExtraction(donor, outputDirectory: rpuOutputDirectory) != nil else { return }
        quickShifts.remove(pair)
        detectedShift = nil; context.session.rememberManualShift(nil, a: base, b: donor)
        invalidate()
    }
    func calculateShift(full: Bool, context: RemuxModel, queue: JobQueue) {
        guard !busy, !analyzing, let base, let donor, let tools = context.tools else { return }
        do {
            let temp = try directories.workingDirectory
            let service = context.rpuServiceFor(tools, temp: temp), output = rpuOutputDirectory ?? base.deletingLastPathComponent()
            guard service.cachedExtraction(base, outputDirectory: output) != nil else { throw DoviRemuxerError(localized("Extract Base RPU before calculating the Donor shift.")) }
            let full = full || operation.generates && generationOptions.cuts == .donor
            let seconds = full ? nil : Optional(Double(context.configuration.hybrid.quickShiftSeconds))
            let fps = try MediaTime.fps(options.fps.isEmpty ? asset?.tracks.video?.frameRate ?? "" : options.fps)
            let result = Mutex<SceneCuts.Alignment?>(nil)
            let sampled = Mutex(false)
            let stamps = try [base, donor].map(FileStamp.init)
            let sync = options.sync, manualShift = options.shift
            let sharedShift = context.session.manualShift(base, donor)
            let task = try JobTask(kind: full ? "Full shift" : "Quick shift", input: donor, sources: [base, donor], outputs: [], temp: temp) { runner, log in
                guard let baseRPU = try service.existingOriginal(base, outputDirectory: output, runner: runner, log: log) else {
                    throw DoviRemuxerError(localized("Extract Base RPU before calculating the Donor shift."))
                }
                let existing = try service.existingOriginal(donor, outputDirectory: output, runner: runner, log: log)
                sampled.withLock { $0 = existing == nil && seconds != nil }
                let donorRPU = try existing ?? service.extract(donor, sampleSeconds: seconds, fps: fps, outputDirectory: output, runner: runner, log: log)
                let first = try service.cuts(baseRPU, runner: runner, log: log)
                let alignment = try service.alignment(first, donor: donorRPU, of: donor, runner: runner, log: log)
                result.withLock { $0 = alignment }; return []
            }
            _ = try queue.enqueue([task], tools: tools) { [weak self, weak context] job in
                guard let self, let context else { return }
                context.rpuRevision += 1
                guard context.matchesRPUSettings(service),
                      (try? self.directories.workingDirectory.path) == temp.path,
                      (self.rpuOutputDirectory ?? base.deletingLastPathComponent()).path == output.path else { return }
                guard self.base == base, self.donor == donor,
                      stamps.allSatisfy({ (try? FileStamp(URL(fileURLWithPath: $0.path))) == $0 }) else { return }
                guard self.options.sync == sync, self.options.shift == manualShift,
                      context.session.manualShift(base, donor) == sharedShift else { return }
                if job.status == .done, let alignment = result.withLock({ $0 }) {
                    self.setSync(.auto, session: context.session)
                    self.rememberDetectedShift(alignment.shift, warning: alignment.warning, sources: stamps, session: context.session)
                    if sampled.withLock({ $0 }) { self.quickShifts.insert(Set(stamps)) }
                    else { self.quickShifts.remove(Set(stamps)) }
                    self.lastAutomaticKey = nil; self.status = localized("Donor shift: \(alignment.shift) frames")
                } else if let error = job.error { self.error = error }
            }
        } catch { self.error = error.localizedDescription }
    }
}
