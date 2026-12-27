import AppKit
import Observation
import UniformTypeIdentifiers
import DoviRemuxerCore

private extension HybridOptions {
    var previewOptions: Self {
        var value = self
        value.remux.filename = ""
        value.remux.title = ""
        return value
    }
}

@MainActor @Observable final class HybridModel {
    static let inputTypes = HybridPlan.baseTypes.union(GeneratePlan.inputTypes)
    private(set) var baseChoice = SourceSelection()
    var base: URL?
    var donor: URL?
    var asset: MediaAsset? {
        didSet { checkAssetChange(oldValue, asset, donor: false) }
    }
    var donorAsset: MediaAsset? {
        didSet { checkAssetChange(oldValue, donorAsset, donor: true) }
    }
    private func checkAssetChange(_ old: MediaAsset?, _ new: MediaAsset?, donor: Bool) {
        var previous = old
        previous?.attachments = new?.attachments ?? []
        if previous != new || outputEffects(donor ? asset : old, donor ? old : donorAsset, tracks, showDonor) != previewEffects {
            invalidate()
        }
    }
    var tracks: [Track] = [] {
        didSet { if outputEffects(asset, donorAsset, oldValue, showDonor) != previewEffects { invalidate() } }
    }
    var outputSubfolder: String {
        guard createSubfolder, let base else { return "" }
        return (try? MediaName(base).subfolder(title: options.remux.title, keepYear: options.remux.keepYear)) ?? ""
    }
    var defaultTracks: [Track] = []
    private var manualSubtitles: [Track] = []
    var options: HybridOptions {
        didSet {
            if oldValue.previewOptions != options.previewOptions { invalidate() }
        }
    }
    var generationOptions: GenerateOptions {
        didSet {
            if oldValue.cuts != generationOptions.cuts { automaticCutsFile = false }
            invalidate()
        }
    }
    private var automaticCutsFile = false
    var rpuSource: HybridRPUSource?
    var levelPreset = HybridLevelPreset.cm40
    var operation = HybridOperation.base { didSet { rpuSource = operation.source; invalidate() } }
    var generationPrepared: GeneratePrepared?
    var proresMovies: [ProResMovie] = []
    var chapterOverride: HybridChapterSource? {
        didSet { if (oldValue ?? defaultChapters) != effectiveChapters { invalidate() } }
    }
    var sampleLength: Double
    var donorSources: [URL] = []
    var baseRPUState = SourceRPUState.unknown { didSet { updateAutomaticCuts() } }
    var donorRPUState = SourceRPUState.unknown
    private var detectedTiming: (sources: [FileStamp], shift: Int, warning: String?)?
    /// Pairs whose shift comes from a short Donor sample.
    @ObservationIgnored var quickShifts: Set<Set<FileStamp>> = []
    var shiftSources: [FileStamp]? {
        guard let base, let donor else { return nil }
        return try? [base, donor].map(FileStamp.init)
    }
    var detectedShift: Int? {
        get {
            guard let detectedTiming, detectedTiming.sources == shiftSources else { return nil }
            return detectedTiming.shift
        }
        set { detectedTiming = newValue.flatMap { shift in shiftSources.map { ($0, shift, nil) } } }
    }
    var shiftWarning: String? {
        guard options.sync == .auto else { return nil }
        if let warning = generationPrepared?.shiftWarning { return warning }
        return detectedShift == nil ? nil : detectedTiming?.warning
    }
    var donorMetadataShiftRequired = false
    var tracksExpanded = true
    var showDonor: Bool {
        didSet {
            if oldValue != showDonor, outputEffects(asset, donorAsset, tracks, oldValue) != previewEffects { invalidate() }
        }
    }
    var hasDonorTracks: Bool {
        donor != nil && (tracks.contains { [.audio, .subtitles].contains($0.kind) && donorSources.contains($0.source) }
                        || donorAsset?.attachments.isEmpty == false)
    }
    var showsDonorTracks: Bool { showDonor && hasDonorTracks }
    var outputDonorAsset: MediaAsset? {
        guard !showDonor, var asset = donorAsset else { return donorAsset }
        asset.attachments = asset.attachments.map { var item = $0; item.selected = false; return item }
        return asset
    }
    var outputTracks: [Track] { visibleOutputTracks(tracks, showDonor: showDonor) }
    private func visibleOutputTracks(_ tracks: [Track], showDonor: Bool) -> [Track] {
        guard !showDonor, !donorSources.isEmpty else { return tracks }
        return tracks.map { track in
            var value = track
            if donorSources.contains(value.source) { value.selected = false }
            return value
        }
    }
    func visibleTracks(_ kind: TrackKind) -> [Track] {
        let showDonor = showsDonorTracks
        return tracks.filter { $0.kind == kind && (showDonor || !donorSources.contains($0.source)) }
    }
    func moveTrack(_ track: Track, by offset: Int) {
        let group = visibleTracks(track.kind)
        guard let index = group.firstIndex(where: { $0.id == track.id }), group.indices.contains(index + offset),
              let from = tracks.firstIndex(where: { $0.id == track.id }),
              let to = tracks.firstIndex(where: { $0.id == group[index + offset].id }) else { return }
        tracks.swapAt(from, to)
    }
    var l5Detection: L5Detection?
    @ObservationIgnored var l5DetectionStamp: FileStamp?
    /// A read replaced track or attachment choices, so a waiting Run must not use the defaults.
    @ObservationIgnored private var choicesReset = false
    private static var choicesResetMessage: String { localized("Source tracks changed. Track selection was reset to the default rules.") }
    var outputL5DetectionError: String?
    var analysisL5DetectionError: String?
    var l5PreparationError: L5ResolutionError?
    func l5Error(analysis: Bool) -> String? {
        if analysis && (!operation.generates || !generationOptions.separateAnalysisL5) { return nil }
        if let failure = l5PreparationError, failure.analysis == analysis { return failure.detail }
        let fix = analysis ? generationOptions.analysisL5 : options.fix
        guard fix.l5Mode == .detection, fix.detectionArea == nil else { return nil }
        return analysis ? analysisL5DetectionError : outputL5DetectionError
    }
    let defaults: HybridDefaults
    let remuxDefaults: (createSubfolder: Bool, workingFiles: WorkingFiles)
    var selectedProRes: ProResMovie? {
        guard generationOptions.newProResID == nil else { return nil }
        if let selected = generationOptions.prores { return proresMovies.first { $0.stamp == selected } }
        if let generationPrepared { return generationPrepared.prores }
        return proresMovies.first
    }
    var rpuAvailabilitySnapshot: (scope: HybridRPUAvailabilityRequest.Scope, entries: [URL: RPUAvailabilityEntry])?
    var workingCandidates: [WorkingFileKind: WorkingFileCandidate] = [:]
    /// A Profile 7 Base can have a copy with EL and another without it.
    @ObservationIgnored var baseHEVCCandidates: [Bool: WorkingFileCandidate] = [:]
    @ObservationIgnored var lastWorkingKey: String?
    func invalidate() {
        prepared = nil; generationPrepared = nil; l5PreparationError = nil; donorMetadataShiftRequired = false
        workingCandidates = [:]; workingFolder = nil; previewInputs = nil
        lastWorkingKey = nil; lastAutomaticKey = nil; previewCancelled = false
        previewRevision += 1
    }
    /// Changes when the same path must be read again, which no setting in the key shows.
    private var previewRevision = 0
    var previewCancelled = false
    @ObservationIgnored weak var previewRunner: ToolRunner?
    var levelsText = HybridOptions.standardLevels.map(String.init).joined(separator: ", ") { didSet { prepared = nil } }
    var directories: WorkspaceDirectories
    var outputPath: String { get { directories.outputPath } set { directories.outputPath = newValue; invalidate() } }
    var tempPath: String { get { directories.workingPath } set { directories.workingPath = newValue; invalidate() } }
    var createSubfolder: Bool { get { directories.createSubfolder } set { directories.createSubfolder = newValue; invalidate() } }
    var busy = false
    private var readingMetadata = false
    /// Missing metadata is not an error until it has been read.
    var waitsForMetadata: Bool { busy && asset == nil && base?.isRPU == false }
    var scanningSources: Bool { busy && !readingMetadata }
    var canEditSources: Bool { !busy || readingMetadata }
    var analyzing = false
    /// Started with a Detect button, unlike a preview that follows an edit.
    var detecting: Bool { analyzing && runner !== previewRunner }
    private(set) var submitting = false
    var needsDetection: Bool {
        guard let base else { return false }
        func needsMetadata(_ source: URL, asset: MediaAsset?) -> Bool {
            if source.isRPU { return false }
            if sourceIssues[source] != nil { return true }
            guard let asset else { return true }
            return asset.tracks.first?.sourceStamp.map { $0 != (try? FileStamp(source)) } ?? false
        }
        if let donor, needsMetadata(donor, asset: donorAsset) { return true }
        return needsMetadata(base, asset: asset)
    }
    /// Offers Retry on each source that no longer matches its loaded metadata.
    @discardableResult func reportChangedSources() -> Bool {
        var changed = false
        for (source, asset) in [(base, asset), (donor, donorAsset)] {
            guard let source, !source.isRPU, sourceIssues[source] == nil,
                  let stamp = asset?.tracks.first?.sourceStamp, stamp != (try? FileStamp(source)) else { continue }
            sourceIssues[source] = localized("Source changed. Retry to read it again.")
            changed = true
        }
        return changed
    }
    var error: String?
    var sourceIssues: [URL: String] = [:]
    var status = localized("Choose Base and optional Donor")
    var prepared: HybridPreview?
    @ObservationIgnored var runner: ToolRunner?
    private var displayRevision = 0
    @ObservationIgnored private var sharedDisplay: DisplayPlanning?
    @ObservationIgnored private var appliedShift: Int?
    @ObservationIgnored private var deferredInheritance = false
    var generation = 0
    init(configuration: Configuration, directories: WorkspaceDirectories? = nil) {
        sampleLength = configuration.sampleLength
        self.directories = directories ?? DirectorySession(configuration: configuration).hybrid
        defaults = configuration.hybrid
        showDonor = configuration.hybrid.showDonor
        remuxDefaults = (configuration.createSubfolder, configuration.workingFiles)
        options = HybridOptions(input: URL(fileURLWithPath: "/Movie.mkv"), configuration: configuration)
        generationOptions = GenerateOptions(input: URL(fileURLWithPath: "/Movie.mkv"), configuration: configuration)
        generationOptions.analysisL5.l5Mode = configuration.hybrid.analysisDetection ? .detection : .manual
        options.fix = configuration.hybrid.fix; options.fix.detection = configuration.l5Settings
        options.output = configuration.hybrid.output
    }
    var plan: Result<HybridPlan, Error> { Result {
        guard let base else { throw DoviRemuxerError(localized("Choose a base.")) }
        var options = resolvedOptions()
        if operation == .transfer, donor != nil {
            let parts = levelsText.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            let levels = parts.compactMap { Int($0) }
            guard levels.count == parts.count else { throw DoviRemuxerError(localized("Levels must be comma-separated numbers.")) }; options.levels = levels
        }
        options.remux.tempDirectory = try directories.workingDirectory
        options.remux.outputDirectory = directories.outputDirectory ?? base.deletingLastPathComponent()
        return try HybridPlan(base: base, donor: donor, asset: asset, tracks: outputTracks, options: options, donorAsset: outputDonorAsset)
    } }
    // Keep the layout stable while filenames or other draft fields are invalid.
    var resolvedOutput: HybridOutput { previewEffects.output }
    /// The video whose RPU is kept or fixed. A generated RPU has none.
    var outputRPUVideo: Track? {
        switch operation {
        case .donor: donorAsset?.tracks.video
        case .generateInject: nil
        case .base, .transfer, .generateTransfer: asset?.tracks.video
        }
    }
    var donorMuxTimingNeeded: Bool { previewEffects.timedDonor }
    private var previewEffects: (output: HybridOutput, timedDonor: Bool) {
        outputEffects(asset, donorAsset, tracks, showDonor)
    }
    private func outputEffects(_ asset: MediaAsset?, _ donorAsset: MediaAsset?, _ tracks: [Track], _ showDonor: Bool) -> (HybridOutput, Bool) {
        guard let base else { return (.rpu, false) }
        let selected = visibleOutputTracks(tracks, showDonor: showDonor)
        let output: HybridOutput
        if operation.generates {
            var value = generationOptions
            value.output = options.output; value.fix = options.fix; value.transferLevels = operation == .generateTransfer
            output = GeneratePlan.resolvedOutput(source: base, asset: asset, tracks: selected, options: value, donorAsset: showDonor ? donorAsset : nil)
        } else {
            var value = options
            value.wholeRPU = operation == .donor
            output = HybridPlan.resolvedOutput(base: base, asset: asset, tracks: selected, options: value, donorAsset: showDonor ? donorAsset : nil)
        }
        guard donor != nil, [.mkv, .mp4].contains(output) else { return (output, false) }
        let chapters = effectiveChapters == .donor && chapterSourceAvailable(.donor)
        return (output, chapters || selected.contains { $0.selected && $0.kind != .video && donorSources.contains($0.source) })
    }
    func outputFrameCount(_ count: Int) -> String {
        let container = base.map { !["hevc", "bin", "rpu"].contains($0.pathExtension.lowercased()) } ?? false
        if options.remux.sampleSeconds != nil {
            if resolvedOutput != .rpu { return localized("up to \(count) frames") }
            if container { return localized("\(count) preview frames") }
        }
        return localized("\(count) frames")
    }
    var dualTrackIssue: String? {
        asset?.dualTrackDV7 != nil || donorAsset?.dualTrackDV7 != nil ? DualTrackDV7.hybridMessage : nil
    }
    struct DisplayPlanning {
        let files: Result<[URL], Error>
        let allocations: [DiskAllocation]
        let validationError: String?
    }
    /// Builds the plan once for everything shown in a single update.
    var displayPlanning: DisplayPlanning {
        // The tab and the footer read this separately. Both depend on the revision, also when they share the value.
        _ = displayRevision
        if let sharedDisplay { return sharedDisplay }
        let display = withObservationTracking { currentPlanning() } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.sharedDisplay = nil; self?.displayRevision += 1 }
        }
        sharedDisplay = display
        // Files can change without the model, so share the value only within one update.
        Task { sharedDisplay = nil }
        return display
    }
    /// Checks the files again. Views share `displayPlanning` instead.
    func currentPlanning() -> DisplayPlanning {
        let files: Result<[URL], Error>, allocations: [DiskAllocation]?
        if operation.generates {
            let plan = generatePlan
            files = plan.flatMap { plan in Result { try plan.outputFiles() } }
            allocations = (try? plan.get()).flatMap(plannedAllocations)
        } else {
            let plan = plan
            files = plan.flatMap { plan in Result { try plan.outputFiles() } }
            allocations = (try? plan.get()).flatMap(plannedAllocations)
        }
        return DisplayPlanning(files: files, allocations: allocations ?? draftAllocations, validationError: validationError(files))
    }
    private func validationError(_ planned: Result<[URL], Error>) -> String? {
        guard base != nil else { return nil }
        if let dualTrackIssue { return dualTrackIssue }
        do {
            let files = try planned.get()
            if [.mkv, .mp4].contains(resolvedOutput), !chapterSourceAvailable(effectiveChapters) {
                return localized("Selected chapter source is unavailable. Retry metadata or choose another.")
            }
            if let output = files.first(where: { FileManager.default.fileExists(atPath: $0.path) }) { return localized("Output file already exists: \(output.path)") }
            if operation.generates, !canResume {
                if generationOptions.cuts == .base, baseRPUState == .absent {
                    return localized("Base has no RPU cuts. Choose Donor or TXT / EDL.")
                }
                if generationOptions.cuts == .donor, donor == nil || donorRPUState == .absent {
                    return localized("Donor has no RPU cuts. Choose Base or TXT / EDL.")
                }
            }
            if !canResume {
                if options.fix.l5Mode == .base && !baseRPUAvailable || options.fix.l5Mode == .donor && !donorRPUAvailable {
                    return localized("The selected L5 source has no prepared RPU.")
                }
                if options.fix.fixL6 && (options.fix.l6Mode == .base && !baseRPUAvailable || options.fix.l6Mode == .donor && !donorRPUAvailable) {
                    return localized("The selected L6 source has no prepared RPU.")
                }
            }
            return nil
        } catch { return error.localizedDescription }
    }
    func canRun(context: RemuxModel, planning: DisplayPlanning) -> Bool {
        guard context.tools != nil, rpuSource != nil, !busy, !analyzing, !folderChanged, sourceIssues.isEmpty, base != nil,
              planning.validationError == nil, l5Error(analysis: false) == nil, l5Error(analysis: true) == nil,
              operationAvailable(operation, context: context) else { return false }
        if operation.generates { return canResume || generationPrepared?.mastering != nil && generationIssue(context: context) == nil }
        return true
    }
    private func resolveBase(in session: SourceSession) -> URL? {
        let source = baseChoice.resolve(in: session.inputs, types: Self.inputTypes)
        guard baseChoice.isAutomatic, source == session.donor else { return source }
        return session.inputs.first { $0 != session.donor && Self.inputTypes.contains($0.pathExtension.lowercased()) }
    }
    @discardableResult func synchronizeSources(_ context: RemuxModel) -> Bool {
        let input = resolveBase(in: context.session)
        guard canEditSources else { return false }
        let changed = base != input || donor != context.session.donor
        if changed {
            applySources(base: input, donor: context.session.donor, context: context, detect: false)
            deferredInheritance = true
        }
        restoreShift(context.session)
        return changed
    }
    func inherit(_ context: RemuxModel, deferredOnly: Bool = false) {
        synchronizeSources(context)
        guard !busy, !deferredOnly || deferredInheritance else { return }
        deferredInheritance = false
        let failed = [base, donor].compactMap { $0 }.contains { sourceIssues[$0] != nil && context.analysis.reads[$0]?.status == .failed }
        if let base, needsDetection, !failed {
            readMetadata(base, context: context)
        }
    }
    func useAutomaticBase(_ context: RemuxModel) {
        baseChoice.select(nil); inherit(context)
    }
    func setBase(_ value: URL?, context: RemuxModel) {
        if let value { selectDrop([value.resolvingSymlinksInPath()], asDonor: false, context: context, detect: true) }
        else {
            if let base { context.session.remove([base]) }
            baseChoice.select(nil); inherit(context)
        }
    }
    func setDonor(_ value: URL?, context: RemuxModel, detect: Bool = true) {
        guard value.map({ HybridPlan.donorTypes.contains($0.pathExtension.lowercased()) }) ?? true else { error = localized("Unsupported Hybrid source."); return }
        if let value, value.resolvingSymlinksInPath() == base {
            if donor != nil { swap(context, detect: detect) }
            return
        }
        context.session.setDonor(value)
        let base = resolveBase(in: context.session)
        applySources(base: base, donor: context.session.donor, context: context, detect: detect)
    }
    func load(base: URL?, donor: URL?, context: RemuxModel, detect: Bool = true) {
        guard base.map({ Self.inputTypes.contains($0.pathExtension.lowercased()) }) ?? true,
              donor.map({ HybridPlan.donorTypes.contains($0.pathExtension.lowercased()) }) ?? true else { error = localized("Unsupported Hybrid source."); return }
        baseChoice.select(base)
        if let base { context.session.add([base]) }
        context.session.setDonor(donor)
        applySources(base: base, donor: donor, context: context, detect: detect)
    }
    private func restoreShift(_ session: SourceSession, force: Bool = false) {
        let value = base.flatMap { base in donor.flatMap { session.shift(base, $0) } }
        let manual = base.flatMap { base in donor.flatMap { session.manualShift(base, $0) } }
        guard force || value != appliedShift || (manual != nil) != (options.sync == .manual)
                || manual == nil && detectedShift != value else { return }
        appliedShift = value
        options.sync = manual == nil ? .auto : .manual; options.shift = manual ?? 0; detectedShift = manual == nil ? value : nil
        if let base, let donor { detectedTiming?.warning = session.shiftWarning(base, donor) }
    }
    func rememberDetectedShift(_ shift: Int, warning: String?, sources: [FileStamp]?, session: SourceSession) {
        guard let sources, sources.count == 2, sources == shiftSources, let base, let donor else { return }
        session.rememberShift(shift, warning: warning, a: sources[0], b: sources[1])
        guard session.manualShift(base, donor) == nil else { return }
        detectedTiming = (sources, shift, session.shiftWarning(base, donor)); appliedShift = shift
    }
    func setSync(_ sync: RPUSync, session: SourceSession) {
        options.sync = sync
        guard let base, let donor else { return }
        appliedShift = sync == .manual ? options.shift : nil
        session.rememberManualShift(appliedShift, a: base, b: donor)
        if sync == .auto, let detectedShift { rememberDetectedShift(detectedShift, warning: detectedTiming?.warning, sources: shiftSources, session: session) }
    }
    func setShift(_ shift: Int, session: SourceSession) {
        options.sync = .manual; options.shift = shift
        guard let base, let donor else { return }
        appliedShift = shift; session.rememberManualShift(shift, a: base, b: donor)
    }
    func choose(side: Int, context: RemuxModel) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = side == 0; panel.canChooseDirectories = true
        panel.message = side == 0 ? localized("Add Hybrid inputs") : localized("Choose a Hybrid donor")
        if panel.runModal() == .OK { drop(panel.urls, context: context, asDonor: side == 1) }
    }
    var canSwap: Bool { canEditSources && donor != nil && base.map { HybridPlan.donorTypes.contains($0.pathExtension.lowercased()) } == true }
    func swap(_ context: RemuxModel, detect: Bool = true) {
        guard canSwap else { return }
        load(base: donor, donor: base, context: context, detect: detect)
    }
    private func selectDrop(_ inputs: [URL], asDonor: Bool, context: RemuxModel, detect: Bool) {
        guard let first = inputs.first else { return }
        if asDonor {
            if first == base {
                if donor != nil { swap(context, detect: detect) }
            } else { setDonor(first, context: context, detect: detect) }
        } else {
            guard first != donor || base != nil else { return }
            context.session.add(inputs)
            if first == donor {
                if base != nil { swap(context, detect: detect) }
            } else { load(base: first, donor: donor, context: context, detect: detect) }
        }
    }
    @discardableResult func drop(_ urls: [URL], context: RemuxModel, asDonor: Bool = false, detect: Bool = true) -> Bool {
        let types = asDonor ? HybridPlan.donorTypes : Self.inputTypes
        var seen = Set<URL>()
        let roots = urls.filter(\.isFileURL).map { $0.resolvingSymlinksInPath() }.filter {
            seen.insert($0).inserted && (types.contains($0.pathExtension.lowercased()) ||
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
        guard canEditSources, !roots.isEmpty else { return false }
        if !roots.contains(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) {
            selectDrop(roots, asDonor: asDonor, context: context, detect: detect)
            return true
        }
        stopAnalysis()
        let id = UUID(), runner = ToolRunner()
        let donorRevision = context.session.donorRevision
        let previousBase = resolveBase(in: context.session)
        let previousInputs = Set(context.session.infoInputs)
        let explicitRoots = Set(roots)
        self.runner = runner; context.lightRunners[id] = runner; context.lightInputs[id] = roots
        busy = true; error = nil; status = localized("Finding inputs…")
        Task {
            var imported: [URL] = []
            defer {
                busy = false; self.runner = nil
                context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id)
                synchronizeSources(context)
                let donorChanged = context.session.donorRevision != donorRevision
                let baseChanged = base != previousBase
                let staleSelection = asDonor ? donorChanged || (baseChanged && imported.first == base)
                    : baseChanged || (donorChanged && imported.first == donor)
                if staleSelection {
                    if !asDonor, let first = imported.first, base != nil || first != donor {
                        context.session.add(imported)
                        synchronizeSources(context)
                    }
                } else { selectDrop(imported, asDonor: asDonor, context: context, detect: detect) }
            }
            do {
                let found = try await context.session.discoverInputs(roots, types: types, runner: runner)
                let removed = previousInputs.subtracting(context.session.infoInputs)
                imported = found.filter { !removed.contains($0) || explicitRoots.contains($0) }
                status = imported.isEmpty ? localized("No supported inputs found.") : localized("Sources found: \(imported.count)")
            } catch is CancellationError { status = localized("Reading cancelled") }
            catch { self.error = error.localizedDescription }
        }
        return true
    }
    private func applySources(base: URL?, donor: URL?, context: RemuxModel, detect: Bool) {
        guard canEditSources else { return }
        let base = base?.resolvingSymlinksInPath(), donor = donor?.resolvingSymlinksInPath()
        guard base.map({ Self.inputTypes.contains($0.pathExtension.lowercased()) }) ?? true,
              donor.map({ HybridPlan.donorTypes.contains($0.pathExtension.lowercased()) }) ?? true else { error = localized("Unsupported Hybrid source."); return }
        deferredInheritance = false
        guard self.base != base || self.donor != donor else {
            if detect, !busy {
                if needsDetection { self.detect(context) }
                else if let base, asset != nil || donorAsset != nil { readMetadata(base, context: context) }
            }
            return
        }
        stopAnalysis()
        let changedBase = self.base != base, changedDonor = self.donor != donor
        self.base = base; self.donor = donor
        sourceIssues = sourceIssues.filter { $0.key == base || $0.key == donor }
        invalidate(); detectedShift = nil
        if levelPreset != .custom, let levels = levelPreset.levels {
            options.levels = levels; levelsText = levels.map(String.init).joined(separator: ", ")
        }
        restoreShift(context.session, force: true)
        if changedDonor { donorAsset = nil; donorRPUState = .unknown }
        if changedBase {
            manualSubtitles = []; options.fps = ""
            asset = nil; tracks = []; defaultTracks = []; chapterOverride = nil; generationOptions.prores = nil; generationOptions.newProResID = nil; proresMovies = []
            baseRPUState = .unknown
            if base?.pathExtension.lowercased() == "mov" { generationOptions.cuts = .file(generationOptions.cuts.url) }
            clearL5Detection()
            if let base {
                options.remux = RemuxOptions(input: base, configuration: context.configuration); options.remux.filename += ".Hybrid"
                options.remux.workingFiles = remuxDefaults.workingFiles
                options.output = base.isRPU ? .rpu : defaults.output
            }
        }
        guard let base else { return }
        // Known metadata applies at once. Reading then only confirms it.
        applyCachedMetadata(context)
        if detect { readMetadata(base, context: context) }
    }
    func selectCuts(_ cuts: GenerateCutsSource) {
        automaticCutsFile = false
        generationOptions.cuts = cuts
    }
    private func updateAutomaticCuts() {
        guard let base else { return }
        let needsFile = base.pathExtension.lowercased() == "mov" || baseRPUState == .absent
        if generationOptions.cuts == .base, needsFile {
            generationOptions.cuts = .file(nil)
            automaticCutsFile = true
        } else if automaticCutsFile, !needsFile {
            generationOptions.cuts = .base
        }
    }
    private func applyCachedMetadata(_ context: RemuxModel) {
        guard let base, let tools = context.tools else { return }
        let inspector = context.inspectorFor(tools, temp: FileManager.default.temporaryDirectory)
        func read(_ source: URL?) -> (asset: MediaAsset?, subtitles: [Track]?) {
            guard let source, let cached = inspector.cached(source) else { return (nil, nil) }
            do {
                let subtitles = try Subtitles.discover(beside: source)
                sourceIssues.removeValue(forKey: source)
                return (cached, subtitles)
            } catch {
                sourceIssues[source] = error.localizedDescription
                return (nil, nil)
            }
        }
        let first = read(base), second = read(donor)
        applyMetadata(first.asset, donor: second.asset, nearbyBase: first.subtitles, nearbyDonor: second.subtitles, context: context)
        if sourceIssues.isEmpty, !needsDetection {
            status = localized("Metadata ready. Configure processing and output.")
        }
    }
    func detect(_ context: RemuxModel, source: URL? = nil, completion: (() -> Void)? = nil) {
        guard !busy, let base, source == nil || source == base || source == donor else { return }
        for input in source.map({ [$0] }) ?? [base, donor].compactMap({ $0 }) { context.analysis.retry(input, context: context) }
        deferredInheritance = false
        stopAnalysis(); prepared = nil
        if !base.isRPU || donor != nil { readMetadata(base, context: context, completion: completion) }
        else { completion?() }
    }
    private func readMetadata(_ base: URL, context: RemuxModel, completion: (() -> Void)? = nil) {
        guard let tools = context.tools else { return }
        deferredInheritance = false
        let id = UUID(), runner = ToolRunner(), donor = donor
        let inclusion = context.session.sourceInclusion(base)
        self.runner = runner; context.lightRunners[id] = runner; context.lightInputs[id] = [base] + [donor].compactMap { $0 }
        readingMetadata = true; busy = true; error = nil
        Task {
            var completed = false
            defer {
                context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id)
                if self.runner === runner {
                    busy = false; readingMetadata = false; self.runner = nil
                    synchronizeSources(context)
                    if self.base == base, context.session.inputs.contains(base), context.session.sourceInclusion(base) !== inclusion {
                        deferredInheritance = true
                    }
                    if completed, self.base == base, self.donor == donor,
                       context.session.inputs.contains(base), context.session.sourceInclusion(base) === inclusion { completion?() }
                }
            }
            do {
                func read(_ source: URL?) async -> Result<(MediaAsset?, [Track]), Error> {
                    guard let source else { return .success((nil, [])) }
                    do {
                        let metadata = try await context.analysis.read(source, context: context, runner: runner)
                        guard let asset = metadata.asset else { return .success((nil, [])) }
                        let subtitles = try await Task.detached { try Subtitles.discover(beside: source) }.value
                        return .success((asset, subtitles))
                    } catch { return .failure(error) }
                }
                let firstRead = await read(base)
                try runner.checkCancellation()
                let result = (firstRead, await read(donor))
                try runner.checkCancellation()
                guard tools === context.tools, self.base == base, self.donor == donor,
                      resolveBase(in: context.session) == base,
                      context.session.donor == donor, context.session.sourceInclusion(base) === inclusion else { return }
                var issues: [URL: String] = [:]
                for (source, value) in [(Optional(base), result.0), (donor, result.1)] {
                    if let source, case .failure(let failure) = value { issues[source] = failure.localizedDescription }
                }
                sourceIssues = issues
                let first = try? result.0.get(), second = try? result.1.get()
                applyMetadata(first?.0, donor: second?.0, nearbyBase: first?.1, nearbyDonor: second?.1, context: context)
                status = sourceIssues.isEmpty ? localized("Metadata ready. Configure processing and output.") : localized("Review source analysis.")
                completed = sourceIssues.isEmpty
            } catch is CancellationError {
                if self.runner === runner { status = localized("Reading cancelled") }
            }
            catch { if self.runner === runner { self.error = error.localizedDescription } }
        }
    }
    func chooseSubtitles(_ session: SourceSession) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")!]
        if panel.runModal() == .OK { _ = addSubtitles(panel.urls, session: session) }
    }
    @discardableResult func addSubtitles(_ urls: [URL], session: SourceSession) -> Bool {
        guard base != nil, canEditSources, !urls.isEmpty,
              urls.allSatisfy({ $0.pathExtension.lowercased() == "srt" }) else { return false }
        do {
            let added = try urls.map { url -> Track in
                let track = Subtitles.track(at: url)
                guard (try track.source.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                    throw DoviRemuxerError(localized("Not a subtitle file: \(url.lastPathComponent)"))
                }
                return track
            }
            for track in added {
                session.register(track.source)
                if !manualSubtitles.contains(where: { $0.id == track.id }) {
                    manualSubtitles.append(track)
                    defaultTracks.removeAll { $0.id == track.id }
                    defaultTracks.append(track)
                }
                donorSources.removeAll { $0 == track.source }
                if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    tracks[index].selected = true
                } else {
                    tracks.append(track)
                }
            }
            error = nil
        } catch { self.error = error.localizedDescription }
        return true
    }
    private func applyMetadata(_ base: MediaAsset?, donor: MediaAsset?, nearbyBase: [Track]? = nil, nearbyDonor: [Track]? = nil, context: RemuxModel) {
        var base = base
        if context.configuration.clearVideoTitle { base?.tracks.clearVideoTitles() }
        if let l5DetectionStamp, l5DetectionStamp != self.base.flatMap({ try? FileStamp($0) }) { clearL5Detection() }
        let previous = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previousDefaults = defaultTracks, defaultsByID = Dictionary(defaultTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func sourceTracks(_ loaded: MediaAsset?, previous: MediaAsset?, nearby: [Track]?, donor: Bool) -> [Track] {
            let retained = previous == nil ? [] : tracks.filter { donorSources.contains($0.source) == donor }
            let metadata = loaded ?? previous.flatMap { sourceIssues[$0.url] == nil ? $0 : nil }
            guard let metadata else { return retained.map { defaultsByID[$0.id] ?? $0 } }
            let subtitles = nearby ?? (try? Subtitles.discover(beside: metadata.url))
                ?? retained.filter { $0.source != metadata.url }
            return defaults.select(metadata.tracks + subtitles, donor: donor, skipCommentary: context.configuration.skipCommentary)
        }
        let manualIDs = Set(manualSubtitles.map(\.id))
        let baseTracks = sourceTracks(base, previous: asset, nearby: nearbyBase, donor: false)
            .filter { !manualIDs.contains($0.id) } + manualSubtitles
        let baseIDs = Set(baseTracks.map(\.id))
        let donorTracks = sourceTracks(donor, previous: donorAsset, nearby: nearbyDonor, donor: true)
            .filter { !baseIDs.contains($0.id) && $0.kind != .video }
        defaultTracks = baseTracks + donorTracks
        func isUnchanged(_ loaded: MediaAsset?, _ previous: MediaAsset?) -> Bool {
            guard let loaded, let previous, loaded.url == previous.url else { return false }
            let stamp = loaded.tracks.first?.sourceStamp
            return stamp != nil && stamp == previous.tracks.first?.sourceStamp || loaded.hasSameTracks(as: previous)
        }
        let sameBase = isUnchanged(base, asset), sameDonor = isUnchanged(donor, donorAsset)
        for (loaded, previous, same, attachments) in [(base, asset, sameBase, defaults.attachments != .none),
                                                      (donor, donorAsset, sameDonor, defaults.attachments == .both)] {
            guard let loaded, let previous, loaded.url == previous.url, !same,
                  tracks.filter({ $0.source == loaded.url }) != previousDefaults.filter({ $0.source == loaded.url })
                    || previous.attachments.contains(where: { $0.selected != attachments }) else { continue }
            choicesReset = true
            context.append(LogEvent(job: loaded.url.lastPathComponent, stage: LogStage.metadata, source: loaded.url, level: .warning, message: Self.choicesResetMessage))
        }
        let loaded = (baseTracks + donorTracks).map { track in
            guard var old = previous[track.id], old.sourceStamp == track.sourceStamp
                    || sameBase && track.source == base?.url || sameDonor && track.source == donor?.url else { return track }
            old.sourceStamp = track.sourceStamp
            return old
        }
        let byID = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let retained = tracks.compactMap { byID[$0.id] }
        let retainedIDs = Set(retained.map(\.id))
        tracks = retained + loaded.filter { !retainedIDs.contains($0.id) }
        func attachments(_ loaded: MediaAsset?, previous: MediaAsset?, unchanged: Bool, selected: Bool) -> MediaAsset? {
            guard var value = loaded else { return previous }
            for i in value.attachments.indices {
                value.attachments[i].selected = unchanged
                    ? previous?.attachments.first(where: { $0.id == value.attachments[i].id })?.selected ?? selected : selected
            }
            return value
        }
        asset = attachments(base, previous: asset, unchanged: sameBase, selected: defaults.attachments != .none)
        donorAsset = attachments(donor, previous: donorAsset, unchanged: sameDonor, selected: defaults.attachments == .both)
        donorSources = ([self.donor].compactMap { $0 } + donorTracks.map(\.source)).reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
        updateCapabilities(context)
    }
    func stopAnalysis() {
        runner?.cancel(); runner = nil
        if readingMetadata { readingMetadata = false; busy = false }
        analyzing = false; generation += 1; lastAutomaticKey = nil; previewCancelled = false
    }
    private func clearL5Detection() {
        l5Detection = nil; l5DetectionStamp = nil
        outputL5DetectionError = nil; analysisL5DetectionError = nil
        options.fix.detectionArea = nil; options.fix.detectionWarning = false
        generationOptions.analysisL5.detectionArea = nil; generationOptions.analysisL5.detectionWarning = false
    }
    func applyL5DetectionSettings(_ settings: L5DetectionSettings) {
        guard options.fix.detection != settings || generationOptions.analysisL5.detection != settings else { return }
        clearL5Detection()
        options.fix.detection = settings
        generationOptions.analysisL5.detection = settings
        invalidate()
    }
    func chooseJSON(l5: Bool) {
        let panel = NSOpenPanel(); panel.message = l5 ? localized("Variable L5 presets and edits (JSON)") : localized("dovi_tool editor configuration")
        if panel.runModal() == .OK, let url = panel.url {
            loadJSON(url, l5: l5)
        }
    }
    func loadJSON(_ url: URL, l5: Bool) {
        if l5 { options.fix.l5File = url; options.fix.l5Mode = .file }
        else { options.fix.editorFile = url }
        // The same path can hold corrected data.
        invalidate()
    }
    func saveJSON(_ data: Data, name: String) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = base.map { $0.lastPathComponent + "." + name } ?? name; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { do { try data.write(to: url, options: .atomic) } catch { self.error = error.localizedDescription } }
    }
    func chooseDirectory(temp: Bool) {
        if let url = NSOpenPanel.chooseDirectory() { if temp { tempPath = url.path } else { outputPath = url.path } }
    }
    var automaticKey: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let settings = (try? encoder.encode(options.previewOptions)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let generationSettings = (try? encoder.encode(generationOptions)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let effects = previewEffects
        return [String(describing: effectiveChapters), String(describing: detectedShift), String(describing: rpuSource), operation.rawValue, generationSettings,
                [base, donor].compactMap { $0?.path }.joined(separator: "|"), levelsText, settings, effects.output.rawValue, String(effects.timedDonor),
                tempPath, outputPath, String(createSubfolder)].joined(separator: "|")
    }
    @ObservationIgnored var lastAutomaticKey: String?
    var workingFolder: String?
    var folderChanged: Bool { workingFolder.map { $0 != outputSubfolder } ?? false }
    @ObservationIgnored var previewInputs: PreviewInputs?
    func refreshKey(_ context: RemuxModel) -> String {
        automaticKey + "|\(context.rpuRevision)|\(context.tempCleanupGeneration)|\(String(describing: context.configuration.l5Settings))"
    }
    func refreshIdentity(_ context: RemuxModel) -> [String] {
        [refreshKey(context), outputSubfolder, String(previewRevision)]
    }
    func refresh(context: RemuxModel, queue: JobQueue) async {
        applyL5DetectionSettings(context.configuration.l5Settings)
        guard rpuSource != nil, dualTrackIssue == nil, !busy, !analyzing, !reportChangedSources(), !needsDetection else { return }
        updateCapabilities(context)
        let key = refreshKey(context)
        let sameAnalysis = key == lastAutomaticKey
        guard !sameAnalysis || folderChanged else { return }
        let previous = previewInputs
        guard await refreshWorkingFiles(context: context), key == refreshKey(context), !busy, !analyzing else { return }
        lastAutomaticKey = key
        // The folder can change which original RPU or ProRes is discovered.
        if sameAnalysis, previous != nil, previous == previewInputs, prepared != nil || generationPrepared != nil { return }
        if canResume { return }
        refreshFullShift(context: context)
        prepare(context: context, queue: queue)
    }
    func rpuExtractions() throws -> [RPUExtractionRequest] {
        guard let base else { return [] }
        let temp = try directories.workingDirectory
        let output = rpuOutputDirectory ?? base.deletingLastPathComponent()
        let sampling = operation.generates ? nil : try HybridPlan.rpuSampling(
            frameRate: asset?.tracks.video?.frameRate, hasDonor: donor != nil,
            donorTimingForMux: donorMuxTimingNeeded, options: resolvedOptions()
        )
        var requests: [RPUExtractionRequest] = []
        if base.pathExtension.lowercased() != "mov" {
            let sample = sampling?.fullBase == true ? nil : sampling?.basePrefix
            requests.append(RPUExtractionRequest(source: base, sample: sample, temp: temp, outputDirectory: output))
        }
        if let donor {
            requests.append(RPUExtractionRequest(source: donor, sample: sampling?.donor, temp: temp, outputDirectory: output))
        }
        return requests
    }
    func extractRPU(side: Int? = nil, context: RemuxModel, queue: JobQueue) {
        guard !busy else { return }
        if let base, asset == nil, !base.isRPU {
            detect(context) { [weak self] in self?.extractRPU(side: side, context: context, queue: queue) }; return
        }
        do {
            let batchID = side == nil ? UUID() : nil
            for request in try rpuExtractions() where side == nil || request.source == (side == 0 ? base : donor) {
                if request.availability(context: context, queue: queue) == .available { continue }
                if operation.generates, request.source == base {
                    try extractGenerationBase(request, context: context, queue: queue, batchID: batchID)
                } else { try request.enqueue(context: context, queue: queue, batchID: batchID) }
            }
        } catch { self.error = error.localizedDescription }
    }
    func prepare(context: RemuxModel, queue: JobQueue) {
        guard sourceIssues.isEmpty else { return }
        if operation.generates { prepareGenerate(context: context); return }
        do {
            guard let tools = context.tools, !busy, !analyzing else { return }
            prepared = nil; l5PreparationError = nil; previewCancelled = false
            guard let plan = try? plan.get() else { lastAutomaticKey = nil; return }
            let snapshot = automaticKey, token = generation
            let revision = context.rpuRevision, cleanup = context.tempCleanupGeneration
            let service = context.rpuServiceFor(tools, temp: plan.options.remux.tempDirectory)
            let inputs = try plan.inputFiles(), shiftInputs = shiftSources
            let stamps = try inputs.map(FileStamp.init)
            let id = UUID(), runner = ToolRunner(timeout: 30)
            analyzing = true; error = nil; self.runner = runner; previewRunner = runner
            context.lightRunners[id] = runner; context.lightInputs[id] = inputs
            Task {
                let result = await Task.detached { Result { try plan.preview(service: service, runner: runner) { event in Task { @MainActor in context.append(event) } } } }.value
                if self.runner === runner { analyzing = false; self.runner = nil }
                context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id)
                guard generation == token, revision == context.rpuRevision, cleanup == context.tempCleanupGeneration,
                      automaticKey == snapshot else { return }
                do { try runner.checkCancellation() }
                catch { if !(error is CancellationError) { self.error = error.localizedDescription }; return }
                guard (try? plan.inputFiles().map(FileStamp.init)) == stamps else {
                    lastAutomaticKey = nil
                    if !reportChangedSources() { error = localized("Source changed while reading metadata. Retry to update it.") }
                    return
                }
                switch result {
                case .success(let value):
                    prepared = value
                    selectBaseHEVC(losesEL: value.losesEL)
                    status = localized("Preview") + " · " + value.profileName + " · " + outputFrameCount(value.frames)
                    donorMetadataShiftRequired = value.usesVariableDonorMetadata
                    if let shift = value.automaticShift {
                        rememberDetectedShift(shift, warning: value.shiftWarning, sources: shiftInputs, session: context.session)
                        // This preview already used the detected shift.
                        lastAutomaticKey = refreshKey(context)
                        if !folderChanged { await refreshWorkingFiles(context: context) }
                    }
                case .failure(let missing as RPUExtractionRequired): status = missing.localizedDescription
                case .failure(is VideoScanRequired): status = VideoScanRequired().localizedDescription
                case .failure(is CancellationError): break
                case .failure(let failure as L5ResolutionError): l5PreparationError = failure
                case .failure(let failure):
                    donorMetadataShiftRequired = (failure as? DonorShiftRequired)?.usesDonorMetadata == true
                    if !canResume { error = failure.localizedDescription }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    func cancel(context: RemuxModel) {
        // Stopping L5 Detect must not mark the current settings as already previewed.
        if analyzing, let runner, runner === previewRunner, prepared == nil, generationPrepared == nil {
            lastAutomaticKey = refreshKey(context); previewCancelled = true
        }
        runner?.cancel()
    }
    func retryPreview(context: RemuxModel, queue: JobQueue) async {
        previewCancelled = false; lastAutomaticKey = nil
        await refresh(context: context, queue: queue)
    }
    /// Lets a click made during a short read or preview wait for its result.
    func submitWhenReady(context: RemuxModel, queue: JobQueue) async {
        guard !submitting else { return }
        submitting = true; choicesReset = false
        defer { submitting = false }
        let end = ContinuousClock.now + .seconds(1)
        while busy || analyzing, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
        if choicesReset { error = Self.choicesResetMessage; return }
        submit(context: context, queue: queue)
    }
    func submit(context: RemuxModel, queue: JobQueue) {
        do {
            let planning = currentPlanning()
            guard canRun(context: context, planning: planning), let tools = context.tools else {
                // Committing the edited field restarts the analysis that Run waits for.
                if operation.generates, generationPrepared == nil, !canResume, !previewCancelled, planning.validationError == nil {
                    status = localized("Analysis in progress. Run again when it finishes.")
                }
                return
            }
            let service = context.rpuServiceFor(tools, temp: try directories.workingDirectory)
            let entries: [QueuedJob]
            if operation.generates {
                entries = try queue.enqueue([generatePlan.get().task(tools: tools, service: service, configuration: context.configuration)], tools: tools)
            } else {
                entries = try queue.enqueue([plan.get().task(tools: tools, service: service)], tools: tools)
            }
            if context.configuration.rememberOutputDirectory { directories.rememberOutput() }
            error = nil; status = ""
            queue.confirmSubmission(entries, in: .hybrid, message: localized("Hybrid added to queue"))
        } catch { self.error = error.localizedDescription }
    }
}
