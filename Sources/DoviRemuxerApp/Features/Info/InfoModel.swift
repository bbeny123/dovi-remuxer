import AppKit
import Observation
import DoviRemuxerCore

enum InfoTab: String, CaseIterable {
    case information = "Report", plots = "Plots", cuts = "Cuts", levels = "Levels", l5 = "L5", check = "Check"
    var title: String {
        switch self {
        case .information: localized("Report")
        case .plots: localized("Plots")
        case .cuts: localized("Cuts")
        case .levels: localized("Levels")
        case .l5: localized("L5")
        case .check: localized("Check")
        }
    }
}
enum InfoAction: Sendable { case report, frame, cuts, plots, levels, checksums, capture, detectL5 }

struct InfoRPUAvailabilityRequest: Equatable {
    struct Scope: Equatable {
        let sample: RPUSample?
        let workingPath: String
        let output: URL?
        let tools: ObjectIdentifier
        let findAtSource: Bool
        let findInOutput: Bool
        let cleanup: Int
        let reimport: Int
    }

    let scope: Scope
    let sources: [URL]
    let selection: [URL]
    let tab: InfoTab
    let revision: Int
    let sourcesRevision: Int
}

@MainActor @Observable final class InfoModel {
    let check: CheckModel
    let isComparison: Bool
    let localSession: SourceSession
    nonisolated static let types: Set<String> = ["mkv", "mp4", "ts", "m2ts", "hevc", "bin", "rpu", "mov"]
    var inputs: [URL] = []
    private(set) var additional: [URL] = [] { didSet { if oldValue != additional { invalidateComparison() } } }
    private(set) var comparisonBase: URL? {
        didSet { if oldValue != comparisonBase { comparisonShifts = [:]; if let comparisonBase { comparisonInject.remove(comparisonBase) }; invalidateComparison() } }
    }
    var comparisonShifts: [URL: String] = [:] { didSet { if oldValue != comparisonShifts { invalidateComparison() } } }
    var comparisonInject: Set<URL> = [] { didSet { if oldValue != comparisonInject { invalidateComparison() } } }
    var injectPreset = RPUInjectPreset.cm40 { didSet { if oldValue != injectPreset { invalidateComparison() } } }
    var injectL4 = false { didSet { if oldValue != injectL4 { invalidateComparison() } } }
    var customInjectLevels = "1,2,3,8,9,10" { didSet { if oldValue != customInjectLevels { invalidateComparison() } } }
    var comparisonReference: URL? {
        didSet {
            if oldValue != comparisonReference {
                clearAnalysis()
                if comparedSource == comparisonReference { comparedSource = nil }
            }
        }
    }
    var tab = InfoTab.information {
        didSet {
            // A problem in one tab must not show in the next. Returning reads the tab again.
            if oldValue != tab, error != nil { error = nil; lastAutomaticKey = nil }
        }
    }
    @ObservationIgnored let sourceColumnSize: SplitPaneSize
    var fps = "" { didSet { if oldValue != fps { invalidate() } } }
    var sampleSeconds: Double? {
        didSet {
            guard oldValue != sampleSeconds else { return }
            invalidateRPU()
            resolvedAlignment = knownAnalysisShift.map { .init(shift: $0) }
        }
    }
    var sampleLength: Double
    private(set) var analysisReference: URL?
    private(set) var analysisSelected: URL?
    @ObservationIgnored private var sourceSelectionRevision = 0
    private(set) var reimportRevision = 0
    private var rpuAvailabilitySnapshot: (scope: InfoRPUAvailabilityRequest.Scope, service: RPUService, entries: [URL: RPUAvailabilityEntry], revision: Int)?
    private var analysisShifts: [URL: (text: String, savedShift: Int?)] = [:]
    var analysisInputs: [URL] {
        if isComparison {
            guard let reference = comparisonReference ?? comparisonSources.first else { return [] }
            let selected = comparedSource ?? comparisonSources.first { $0 != reference }
            return [reference] + (selected.flatMap { $0 == reference ? nil : [$0] } ?? [])
        }
        guard let reference = analysisReference else { return [] }
        if let selected = analysisSelected, selected != reference { return [reference, selected] }
        return [reference]
    }
    var usesSourceList: Bool { tab == .cuts || comparisonSources.count > 2 }
    var shift: String {
        analysisInputs.count == 2 ? analysisShifts[analysisInputs[1]]?.text ?? "" : ""
    }
    var warnings: [String] = []
    @ObservationIgnored private var analysisCache = InfoCache()
    @ObservationIgnored private var analysisTools: Tools?
    var resolvedAlignment: SceneCuts.Alignment?
    private var alignmentFailure: CutAlignmentError?
    var resolvedShift: Int? { resolvedAlignment?.shift }
    var frameIndex = 1000 { didSet { if oldValue != frameIndex { generation += 1; frameReports = [] } } }
    var comparisonTrim = 100 { didSet { if oldValue != comparisonTrim { invalidateComparison() } } }
    var plotTrim = 100 { didSet { if oldValue != plotTrim { invalidatePlots() } } }
    var plotType = RPUPlot.l1 {
        didSet {
            if oldValue != plotType {
                let targets = availablePlotTargets(plotType)
                if !targets.contains(plotTarget), let first = targets.first { plotTarget = first }
                invalidatePlots()
            }
        }
    }
    var plotTarget = 100 { didSet { if oldValue != plotTarget { invalidatePlots() } } }
    var selectedLevel = 1
    var levelErrors: [URL: String] = [:]
    var levelExports: [URL: [Int: RPUComparisonLevel]] = [:]
    var reports: [String] = []
    var showingFrame: Bool
    var frameReports: [String?] = []
    var cutResults: [InfoCuts] = []
    var plots: [URL?] = [] {
        didSet { if oldValue != plots { plotImages = plots.map { $0.flatMap(NSImage.init(contentsOf:)) } } }
    }
    private(set) var plotImages: [NSImage?] = []
    private(set) var plotSummaries: [RPUSummary] = []
    var plotTrimError: String? {
        if plotTrim < 0 { return localized("Trim frame counts must not be negative.") }
        guard let base = plotSummaries.first?.frames, let donor = plotSummaries.last?.frames, let shift = resolvedShift,
              (try? SceneCuts.commonRange(baseFrames: base, donorFrames: donor, shift: shift, trim: 0)) != nil else { return nil }
        do { _ = try SceneCuts.commonRange(baseFrames: base, donorFrames: donor, shift: shift, trim: plotTrim) }
        catch { return error.localizedDescription }
        return nil
    }
    var availablePlotTypes: [RPUPlot] { RPUPlot.allCases.filter { $0 == .l1 || !availablePlotTargets($0).isEmpty } }
    func availablePlotTargets(_ plot: RPUPlot) -> [Int] {
        Array(Set(plotSummaries.flatMap { $0.plotTargets(plot) })).sorted()
    }
    var plotCaption = ""
    var visiblePlot = 0
    var visibleWarnings: [String] {
        if isComparison { return comparison.filter(\.shiftFallback).map { $0.source.lastPathComponent + localized(": could not determine shift — using 0") } }
        return [.information, .cuts, .plots, .levels].contains(tab) ? warnings : []
    }
    private var processedComparison: [RPUComparisonItem] = []
    private var originalComparison: [RPUComparisonItem] = []
    var comparison: [RPUComparisonItem] {
        get { originals ? originalComparison : processedComparison }
        set { if originals { originalComparison = newValue } else { processedComparison = newValue } }
    }
    var originals = false {
        didSet { if oldValue != originals { clearAnalysis() } }
    }
    var previewFiles: [URL]? {
        guard isComparison else { return nil }
        let values = analysisInputs.compactMap(comparisonItem)
        return values.count == analysisInputs.count ? values.map(\.normalized) : nil
    }
    func comparisonItem(_ source: URL) -> RPUComparisonItem? {
        comparison.first { $0.source == source && $0.isCurrent }
    }
    /// Skips reading file details; every refresh and read discards stale results first.
    func loadedComparisonItem(_ source: URL) -> RPUComparisonItem? { comparison.first { $0.source == source } }
    var comparedSource: URL? { didSet { if oldValue != comparedSource { clearAnalysis() } } }
    var comparisonSources: [URL] { inputs + additional }
    var captured: CapturedFrame?
    var captureStamp: FileStamp?
    var captureDetected = false
    var captureIssue: String?
    var l5Detection: L5Detection?
    var automaticL5Detection: L5Detection?
    var selectedL5Sample: Int?
    var area = ActiveArea()
    var captureIndex = 1000 { didSet { if oldValue != captureIndex { captureGeneration += 1 } } }
    private(set) var captureChoice = SourceSelection()
    private(set) var captureSource: URL?
    var captureVideo: VideoDetails?
    var preparedL5Settings: L5DetectionSettings?
    nonisolated static let videoTypes = types.subtracting(["bin", "rpu"])
    func invalidateStaleL5() {
        guard let captureStamp, captureSource.flatMap({ try? FileStamp($0) }) != captureStamp else { return }
        clearL5()
    }
    func setCaptureInput(_ source: URL?, session: SourceSession) {
        if let source, !Self.videoTypes.contains(source.resolvingSymlinksInPath().pathExtension.lowercased()) {
            captureError = localized("L5 inspection requires a video source."); return
        }
        sourceSelectionRevision += 1
        if let source {
            session.add([source]); captureChoice.select(source)
        } else if let source = captureSource {
            session.remove([source]); captureChoice.select(nil)
        }
        inherit(session)
    }
    func useAutomaticCapture(_ session: SourceSession) {
        sourceSelectionRevision += 1
        captureChoice.select(nil); inherit(session)
    }
    func chooseCapture(_ session: SourceSession) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let source = panel.url, Self.videoTypes.contains(source.pathExtension.lowercased()) {
            setCaptureInput(source, session: session)
        }
    }

    var busy = false
    private(set) var scanning = false
    var error: String?
    // Kept separately, so an L5 problem neither shows in other tabs nor blocks their automatic reads.
    var captureError: String?
    var visibleError: String? { tab == .l5 ? captureError : error }
    var status = localized("Choose a source to inspect")
    @ObservationIgnored private var runner: ToolRunner?
    @ObservationIgnored private var inputScan: Task<(inputs: [URL], recursive: Bool), Error>?
    @ObservationIgnored private var comparisonSession: SourceSession?
    private let injectByDefault: Bool
    private var comparisonDonors: Set<URL> = []
    private var generation = 0
    // L5 reads and the other tabs do not invalidate each other.
    @ObservationIgnored var captureGeneration = 0
    private(set) var capturing = false
    private var comparisonGeneration = 0
    private var operationID: UUID?

    init(configuration: Configuration = Configuration(), comparison: Bool = false) {
        sampleLength = configuration.sampleLength
        localSession = SourceSession(configuration: configuration)
        isComparison = comparison
        if comparison { tab = .levels }
        sourceColumnSize = SplitPaneSize(comparison ? 390 : 350)
        showingFrame = comparison
        check = CheckModel()
        comparisonTrim = configuration.comparisonTrim
        plotTrim = configuration.plotTrim
        injectPreset = configuration.comparisonInjectPreset; injectL4 = configuration.comparisonInjectL4
        customInjectLevels = configuration.comparisonCustomInjectLevels
        injectByDefault = configuration.comparisonInjectDefault
    }

    var needsFPSOverride: Bool {
        if isComparison { return false }
        if tab == .l5 { return captureSource?.pathExtension.lowercased() == "hevc" }
        return tab == .cuts && analysisInputs.contains { $0.pathExtension.lowercased() == "hevc" }
    }
    var captureFPS: Double {
        if captureSource?.pathExtension.lowercased() == "hevc", !fps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let value = try? MediaTime.fps(fps) { return value }
        return captured?.video.fps ?? l5Detection?.video.fps ?? captureVideo?.fps ?? MediaTime.defaultFPS
    }

    func prepareComparison(context: RemuxModel, queue: JobQueue) {
        cancelledAutomaticKey = nil; lastAutomaticKey = nil
        cancelledComparisonWork.removeAll()
        refresh(context: context, queue: queue)
    }
    func inherit(_ session: SourceSession) {
        guard !isComparison else { comparisonSession = localSession; return }
        comparisonSession = session
        let sources = session.infoInputs.filter { Self.types.contains($0.pathExtension.lowercased()) }
        let capture = captureChoice.resolve(in: session.inputs, types: Self.videoTypes)
        if captureSource != capture { captureSource = capture; clearL5() }
        invalidateStaleL5()
        updateSources(sources)
        let reference = sources.first
        if analysisReference != reference {
            analysisReference = reference; analysisShifts = [:]; reconcileAnalysis(); clearAnalysis()
        }
        restoreShifts(session)
    }
    func setInputs(_ urls: [URL], session: SourceSession) {
        let previous = comparisonSources
        if isComparison {
            comparisonSession = localSession
            localSession.add(urls.filter { Self.types.contains($0.pathExtension.lowercased()) })
            for url in urls { session.register(url) }
            updateSources(localSession.inputs.filter { Self.types.contains($0.pathExtension.lowercased()) })
        } else {
            session.add(urls.filter { Self.types.contains($0.pathExtension.lowercased()) })
            inherit(session)
        }
        if !urls.isEmpty, comparisonSources == previous { reimportRevision += 1 }
    }
    private func updateSources(_ urls: [URL]) {
        guard comparisonSources != urls else { return }
        let oldCount = comparisonSources.count
        let oldSources = Set(comparisonSources)
        inputs = Array(urls.prefix(2)); additional = Array(urls.dropFirst(2))
        comparisonShifts = comparisonShifts.filter { urls.contains($0.key) }
        if isComparison { reconcileComparison() }
        reconcileAnalysis(preferPair: oldCount < 2)
        invalidateRPU()
        if oldSources.isDisjoint(with: urls) { fps = "" }
        if isComparison, oldCount == 0 { status = localized("Sources added: \(urls.count)") }
    }
    func setInput(_ url: URL?, side: Int, session: SourceSession) {
        if let url {
            setInputs([url], session: session)
            if side == 0 { setAnalysisReference(url, session: session) }
            else { selectAnalysisSource(url.resolvingSymlinksInPath()) }
        } else if inputs.indices.contains(side) { removeComparisonInput(inputs[side], session: session) }
    }
    private func reconcileComparison() {
        let sources = comparisonSources
        if comparisonBase == nil || !sources.contains(comparisonBase!) { comparisonBase = sources.first }
        comparisonShifts = comparisonShifts.filter { sources.contains($0.key) && $0.key != comparisonBase }
        if let base = comparisonBase, let session = comparisonSession {
            for source in sources where source != base && comparisonShifts[source] == nil {
                if let shift = session.manualShift(base, source) { comparisonShifts[source] = String(shift) }
            }
        }
        let donors = Set(sources.filter { $0 != comparisonBase })
        if injectByDefault { comparisonInject.formUnion(donors.subtracting(comparisonDonors)) }
        comparisonInject.formIntersection(donors)
        comparisonDonors = donors
        if comparisonReference == nil || !sources.contains(comparisonReference!) { comparisonReference = comparisonBase }
        if comparedSource == comparisonReference || comparedSource.map({ !sources.contains($0) }) == true { comparedSource = nil }
    }
    var allComparisonInjected: Bool {
        let donors = Set(comparisonSources.filter { $0 != comparisonBase })
        return !donors.isEmpty && donors.isSubset(of: comparisonInject)
    }
    func toggleAllComparisonInject() {
        let donors = Set(comparisonSources.filter { $0 != comparisonBase })
        if allComparisonInjected { comparisonInject.subtract(donors) } else { comparisonInject.formUnion(donors) }
    }
    func comparisonLevels() throws -> [Int] {
        try injectPreset.levels(l4: injectL4, custom: customInjectLevels)
    }
    func setComparisonBase(_ url: URL) {
        guard comparisonSources.contains(url) else { return }
        sourceSelectionRevision += 1
        comparisonBase = url
        reconcileComparison()
    }
    func selectComparisonSource(_ source: URL, asReference: Bool = false) {
        guard comparisonSources.contains(source) else { return }
        sourceSelectionRevision += 1
        if asReference { comparisonReference = source } else { comparedSource = source }
    }
    func setComparisonShift(_ text: String, source: URL) {
        guard let base = comparisonBase, source != base, comparisonSources.contains(source) else { return }
        comparisonShifts[source] = text
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || Int(value) != nil {
            comparisonSession?.rememberManualShift(Int(value), a: base, b: source)
        }
    }
    private var knownAnalysisShift: Int? {
        let text = shift.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return Int(text) }
        guard analysisInputs.count == 2 else { return nil }
        return comparisonSession?.shift(analysisInputs[0], analysisInputs[1])
    }
    func analysisShift(_ source: URL) -> String { analysisShifts[source]?.text ?? "" }
    func analysisShiftError(_ source: URL) -> String? {
        let value = analysisShift(source).trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && Int(value) == nil
            ? localized("Invalid shift. Enter a whole number of frames or leave blank for Auto.") : nil
    }
    func analysisShiftPlaceholder(_ source: URL) -> String {
        let value = source == analysisSelected ? resolvedShift : analysisReference.flatMap { comparisonSession?.shift($0, source) }
        return value.map { localized("Auto: \($0)") } ?? localized("Auto")
    }
    func analysisShiftUsesFallback(_ source: URL) -> Bool {
        source == analysisSelected && analysisShift(source).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && resolvedAlignment?.usedFallback == true
    }
    func analysisShiftWarning(_ source: URL) -> String? {
        if analysisShiftUsesFallback(source) { return localized("Auto alignment failed. Using shift 0.") }
        guard source == analysisSelected, analysisShift(source).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              knownAnalysisShift == nil else { return nil }
        return alignmentFailure?.localizedDescription
    }
    func setAnalysisShift(_ text: String, source: URL, session: SourceSession) {
        guard let base = analysisReference, source != base else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || Int(value) != nil { session.rememberManualShift(Int(value), a: base, b: source) }
        analysisShifts[source] = (text, session.manualShift(base, source))
        if source == analysisSelected { invalidateShift() }
    }
    func setShift(_ text: String, session: SourceSession) {
        if analysisInputs.count == 2 { setAnalysisShift(text, source: analysisInputs[1], session: session) }
    }
    func selectAnalysisSource(_ source: URL) {
        guard comparisonSources.contains(source) else { return }
        sourceSelectionRevision += 1
        guard source != analysisSelected else { return }
        analysisSelected = source; clearAnalysis()
    }
    func setAnalysisReference(_ source: URL, session: SourceSession) {
        guard comparisonSources.contains(source) else { return }
        sourceSelectionRevision += 1
        guard source != analysisReference else { return }
        if !isComparison { session.makeReference(source); inherit(session) }
        analysisReference = source; analysisShifts = [:]
        reconcileAnalysis(); restoreShifts(session); clearAnalysis()
    }
    private func reconcileAnalysis(preferPair: Bool = false) {
        let sources = comparisonSources
        if analysisReference == nil || !sources.contains(analysisReference!) { analysisReference = sources.first }
        if analysisSelected == nil || !sources.contains(analysisSelected!) || preferPair && sources.count > 1 {
            analysisSelected = sources.first { $0 != analysisReference } ?? analysisReference
        }
        analysisShifts = analysisShifts.filter { sources.contains($0.key) && $0.key != analysisReference }
        if sources.count <= 2, let reference = analysisReference, inputs.first != reference {
            inputs = [reference] + sources.filter { $0 != reference }; additional = []
        }
    }
    func swapInputs(_ session: SourceSession) {
        guard comparisonSources.count == 2 else { return }
        let a = inputs[0], b = inputs[1], comparing = analysisInputs.count == 2
        let manual = session.manualShift(a, b), detected = session.shift(a, b)
        if let value = manual ?? detected, value == Int.min { error = localized("Cannot invert a shift outside the integer range."); return }
        sourceSelectionRevision += 1
        // Also clears an older manual shift for the reversed pair.
        session.rememberManualShift(manual.map { -$0 }, a: b, b: a)
        if manual == nil, let detected { session.rememberShift(-detected, warning: session.shiftWarning(a, b), a: b, b: a) }
        inputs.swapAt(0, 1); analysisReference = b; analysisSelected = comparing ? a : b
        analysisShifts = [:]; restoreShifts(session); clearAnalysis(); session.makeReference(b); inherit(session)
    }
    func restoreShifts(_ session: SourceSession) {
        if let base = analysisReference {
            analysisShifts = Dictionary(uniqueKeysWithValues: comparisonSources.compactMap { source in
                guard source != base else { return nil }
                let saved = session.manualShift(base, source)
                if let draft = analysisShifts[source], draft.savedShift == saved {
                    let value = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty && Int(value) == nil { return (source, draft) }
                }
                return saved.map { (source, (text: String($0), savedShift: Optional($0))) }
            })
        }
        if let shift = knownAnalysisShift { resolvedAlignment = .init(shift: shift) }
        else if resolvedAlignment?.usedFallback != true, sampleSeconds == nil { resolvedAlignment = nil }
    }
    private func clearAnalysis() {
        generation += 1
        clearDisplayResults()
        resolvedAlignment = knownAnalysisShift.map { .init(shift: $0) }
        error = nil
    }
    private func clearDisplayResults() {
        lastAutomaticKey = nil
        alignmentFailure = nil
        reports = []
        levelExports = [:]
        levelErrors = [:]
        frameReports = []
        cutResults = []
        plots = []
        plotSummaries = []
        warnings = []
    }
    func removeComparisonInput(_ url: URL, session: SourceSession) {
        sourceSelectionRevision += 1
        if isComparison {
            localSession.remove([url]); updateSources(localSession.inputs)
        } else { session.remove([url]); inherit(session) }
    }
    func clearSources(_ session: SourceSession) {
        sourceSelectionRevision += 1
        if isComparison { localSession.clear(types: Self.types); updateSources(localSession.inputs) }
        else {
            session.clear(types: Self.types)
            if let donor = session.donor, Self.types.contains(donor.pathExtension.lowercased()) { session.setDonor(nil) }
            inherit(session)
        }
        error = nil; captureError = nil; status = localized("Choose a source to inspect")
    }
    func chooseComparisonInputs(_ session: SourceSession) {
        guard !scanning else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = tab == .check ? localized("Add videos, HEVC or RPU to check") : localized("Add videos, HEVC or RPU to compare")
        if panel.runModal() == .OK {
            _ = acceptDrop(panel.urls, session: session)
        }
    }
    @discardableResult private func scanFolders(_ urls: [URL], session: SourceSession, side: Int?) -> Bool {
        guard urls.contains(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else { return false }
        guard !scanning else { return true }
        let roots = urls.filter { $0.isFileURL && (Self.types.contains($0.pathExtension.lowercased()) || (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
        let explicit = Set(roots.map { $0.resolvingSymlinksInPath() })
        let previous = Set(isComparison ? localSession.inputs : session.infoInputs)
        let targetTab = tab
        let selectionRevision = sourceSelectionRevision
        func inheritedRoles() -> (URL?, URL?) {
            var capture = captureChoice
            return (session.infoInputs.first { Self.types.contains($0.pathExtension.lowercased()) },
                    capture.resolve(in: session.inputs, types: Self.videoTypes))
        }
        let roles = inheritedRoles()
        let recursive = session.recursive, types = targetTab == .l5 ? Self.videoTypes : Self.types
        let recursionRevision = session.recursionRevision
        let maxLevels = session.folderSearchLevels
        let searchDeeper = session.searchSubfoldersIfEmpty && (targetTab == .l5 ? captureSource == nil : comparisonSources.isEmpty)
        let scan = Task.detached {
            try Batch.discoverInputs(roots, recursive: recursive, searchSubfoldersIfEmpty: searchDeeper, extensions: types, maxLevels: maxLevels, checkCancellation: Task.checkCancellation)
        }
        inputScan = scan; scanning = true; error = nil; captureError = nil; status = localized("Finding inputs…")
        if targetTab == .check { check.error = nil }
        Task {
            defer { inputScan = nil; scanning = false }
            do {
                let result = try await scan.value
                guard !scan.isCancelled else { throw CancellationError() }
                session.updateRecursion(result.recursive, ifUnchangedSince: recursionRevision)
                let current = Set(isComparison ? localSession.inputs : session.infoInputs)
                let removed = previous.subtracting(current)
                let sources = result.inputs.filter { !removed.contains($0) || explicit.contains($0) }
                if sourceSelectionRevision == selectionRevision && (isComparison || inheritedRoles() == roles) {
                    selectImported(sources, session: session, side: side, tab: targetTab)
                } else {
                    // Retire removed manual choices before import, retaining a newer preview that still exists.
                    let selected = isComparison ? comparedSource : analysisSelected
                    if !isComparison { inherit(session) }
                    setInputs(sources, session: session)
                    if targetTab == .check { check.requestRPUChecks(sources) }
                    if let selected, current.contains(selected) {
                        if isComparison { selectComparisonSource(selected) }
                        else { selectAnalysisSource(selected) }
                    }
                }
                status = sources.isEmpty ? localized("No supported inputs found.") : localized("Sources added: \(sources.count)")
            } catch is CancellationError { status = localized("Reading cancelled") }
            catch {
                if targetTab == .check { check.error = error.localizedDescription }
                else if targetTab == .l5 { captureError = error.localizedDescription }
                else { self.error = error.localizedDescription }
            }
            if targetTab == .check { check.status = status }
        }
        return true
    }
    private func selectImported(_ urls: [URL], session: SourceSession, side: Int?, tab: InfoTab) {
        guard !urls.isEmpty else { return }
        let empty = comparisonSources.isEmpty
        setInputs(urls, session: session)
        if tab == .check { check.requestRPUChecks(urls) }
        if tab == .l5 {
            if let first = urls.first(where: { Self.videoTypes.contains($0.pathExtension.lowercased()) }) { setCaptureInput(first, session: session) }
        } else if isComparison {
            comparedSource = empty ? urls.dropFirst().first : urls.first
            if comparedSource == comparisonReference { comparedSource = nil }
        } else if side == 0 {
            setAnalysisReference(urls[0], session: session)
            if empty { selectAnalysisSource(urls.dropFirst().first ?? urls[0]) }
        } else { selectAnalysisSource(empty ? urls.dropFirst().first ?? urls[0] : urls[0]) }
    }
    func acceptDrop(_ urls: [URL], session: SourceSession, side: Int? = nil) -> Bool {
        guard !urls.isEmpty, !scanning else { return false }
        if scanFolders(urls, session: session, side: side) { return true }
        var seen = Set<URL>()
        let valid = urls.filter { $0.isFileURL && Self.types.contains($0.pathExtension.lowercased()) &&
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map { $0.resolvingSymlinksInPath() }.filter { seen.insert($0).inserted }
        guard !valid.isEmpty else { return false }
        selectImported(valid, session: session, side: side, tab: tab)
        return true
    }
    func invalidate() {
        invalidateRPU()
        clearL5()
    }
    private func invalidateRPU() {
        comparisonGeneration += 1
        generation += 1
        clearDisplayResults()
        processedComparison = []
        originalComparison = []
    }
    func invalidateTemporaryResults() {
        comparisonGeneration += 1
        analysisCache.clear()
        generation += 1
        levelExports = [:]
        levelErrors = [:]
        plots = []
        plotSummaries = []
        processedComparison = []
        originalComparison = []
        clearL5(keepingVideoDetails: true)
    }
    private func invalidatePlots() {
        generation += 1
        plots = []
    }
    private func invalidateComparison() {
        comparisonGeneration += 1
        generation += 1
        processedComparison = []
        clearAnalysis()
    }
    func invalidateShift() {
        generation += 1
        alignmentFailure = nil
        resolvedAlignment = knownAnalysisShift.map { .init(shift: $0) }
        frameReports = []
        cutResults = []
        plots = []
        warnings = []
    }
    func choose(side: Int, context: RemuxModel) {
        guard !scanning else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = localized("Video, HEVC or RPU; two files form a comparison pair")
        if panel.runModal() == .OK {
            _ = acceptDrop(panel.urls, session: context.session, side: side)
        }
    }
    func cancel() {
        cancelledAutomaticKey = automaticKey
        inputScan?.cancel()
        runner?.cancel()
    }
    var automaticKey: String {
        var values: [String] = [tab.rawValue, comparisonSources.map(\.path).joined(separator: "|"), analysisInputs.map(\.path).joined(separator: "|"),
                               String(showingFrame), String(frameIndex), String(describing: sampleSeconds), fps, shift,
                               comparisonReference?.path ?? "", comparedSource?.path ?? "", String(originals)]
        values += [String(plotTrim), plotType.rawValue, String(plotTarget), String(comparisonTrim), comparisonBase?.path ?? ""]
        values += [comparisonSources.map { comparisonShifts[$0] ?? "" }.joined(separator: "|"),
                   comparisonInject.map(\.path).sorted().joined(separator: "|"), injectPreset.rawValue, String(injectL4), customInjectLevels]
        return values.joined(separator: "\n")
    }
    func automaticReadTrigger(_ context: RemuxModel) -> String {
        automaticSettingsKey(context) + "|\(reimportRevision)|\(isComparison && previewFiles != nil)"
    }
    private struct AutomaticReadKey: Equatable {
        let settings: String
        let sources: [String]
    }
    private var lastAutomaticKey: AutomaticReadKey?
    private var cancelledAutomaticKey: String?
    private struct ComparisonWorkKey: Hashable {
        let sources: [FileStamp]
        let shift: Int?
        let inject: Bool
        let levels: [Int]
        let sample: Double?
        let trim: Int
        let fallback: Bool
        let working: URL
        let output: URL?
    }
    private var cancelledComparisonWork = Set<ComparisonWorkKey>()
    private func comparisonWorkKeys(_ inputs: [RPUComparisonInput], context: RemuxModel) throws -> [ComparisonWorkKey] {
        guard let base = inputs.first else { return [] }
        let baseStamp = try FileStamp(base.url), working = try context.directories.info.workingDirectory
        let levels = inputs.dropFirst().contains(where: \.inject) ? try comparisonLevels() : []
        return try inputs.dropFirst().map { donor in
            ComparisonWorkKey(sources: [baseStamp, try FileStamp(donor.url)], shift: donor.shift, inject: donor.inject,
                levels: donor.inject ? Set(levels).subtracting([5, 6]).sorted() : [], sample: sampleSeconds, trim: comparisonTrim,
                fallback: donor.shift == nil && context.configuration.comparisonAutoShiftFallback, working: working, output: context.directories.info.outputDirectory)
        }
    }
    private func automaticSettingsKey(_ context: RemuxModel) -> String {
        automaticKey + "|\(context.rpuRevision)|\(context.tempCleanupGeneration)|\(context.directories.info.outputPath)|\(context.directories.info.workingPath)|\(context.configuration.comparisonAutoShiftFallback)"
    }
    private func refreshKey(_ context: RemuxModel) -> AutomaticReadKey {
        let sources = (tab == .levels ? comparisonSources : extractionSources).map { (try? FileStamp($0).key) ?? $0.path + "|missing" }
        return AutomaticReadKey(settings: automaticSettingsKey(context), sources: sources)
    }
    private func discardDisallowedFallback(context: RemuxModel) {
        guard isComparison, !originals, !context.configuration.comparisonAutoShiftFallback,
              processedComparison.contains(where: \.shiftFallback) else { return }
        processedComparison.removeAll(where: \.shiftFallback)
        clearAnalysis()
    }
    func refresh(context: RemuxModel, queue: JobQueue) {
        discardDisallowedFallback(context: context)
        if isComparison { discardStaleComparisons(context: context) }
        guard !busy, !scanning, (!isComparison || !processing), tab != .l5 && tab != .check else { return }
        if isComparison, !reports.isEmpty || !frameReports.isEmpty || !cutResults.isEmpty || !plots.isEmpty || !levelExports.isEmpty,
           previewFiles == nil { clearAnalysis() }
        let key = refreshKey(context)
        guard key != lastAutomaticKey else { return }
        if let previous = lastAutomaticKey, previous.sources != key.sources {
            clearAnalysis()
            cancelledAutomaticKey = nil
        }
        lastAutomaticKey = key
        let cachedOnly = cancelledAutomaticKey == automaticKey
        let action: InfoAction
        switch tab {
        case .information: action = showingFrame ? .frame : .report
        case .plots: action = .plots
        case .cuts: action = .cuts
        case .levels: action = .levels
        default: return
        }
        if isComparison && comparisonSources.isEmpty { return }
        if isComparison || action != .report {
            let availability = rpuAvailability(extractionSources, context: context, queue: queue)
            guard extractionSources.allSatisfy({ availability[$0] == .available }) else { return }
        }
        var needed: [URL]?
        if isComparison {
            let sources = comparisonReadSources(context: context, queue: queue)
            needed = sources
            if !sources.allSatisfy({ loadedComparisonItem($0) != nil }) {
                let stopped = !originals && !cancelledComparisonWork.isEmpty && ((try? comparisonWorkKeys(comparisonRequests(sources), context: context)
                    .contains { cancelledComparisonWork.contains($0) }) == true)
                read(.checksums, sources: sources, context: context, queue: queue, cachedOnly: cachedOnly || stopped)
                return
            }
        }
        read(action, sources: action == .levels ? needed : nil, context: context, queue: queue, cachedOnly: cachedOnly)
    }
    func automaticReadPending(context: RemuxModel) -> Bool {
        cancelledAutomaticKey != automaticKey && error == nil && context.tools != nil
            && !analysisInputs.isEmpty && lastAutomaticKey != refreshKey(context)
    }
    private weak var processingQueue: JobQueue?
    private var processingJobIDs = Set<UUID>()
    var processing: Bool {
        processingQueue?.jobs.contains { processingJobIDs.contains($0.id) && ($0.status.active || $0.status == .waiting) } == true
    }
    private func comparisonReadSources(context: RemuxModel, queue: JobQueue) -> [URL] {
        guard tab == .levels else { return comparisonWorkSources(all: false) }
        let available = rpuAvailability(context: context, queue: queue)
        let pair = comparisonWorkSources(all: false)
        return comparisonWorkSources(all: true).filter {
            available[$0] == .available && (originals || pair.contains($0) || loadedComparisonItem($0) != nil)
        }
    }
    private func comparisonWorkSources(all: Bool) -> [URL] {
        let reference = comparisonReference ?? comparisonSources.first
        let selected = comparedSource ?? comparisonSources.first { $0 != reference }
        let needed = all ? comparisonSources : [reference, selected == reference ? nil : selected].compactMap { $0 }
        return originals ? needed : [comparisonBase].compactMap { $0 } + needed.filter { $0 != comparisonBase }
    }
    private func comparisonRequests(_ sources: [URL]) throws -> [RPUComparisonInput] {
        try sources.map { url in
            if originals { return RPUComparisonInput(url, shift: 0) }
            if url == comparisonBase { return RPUComparisonInput(url, shift: 0) }
            let text = (comparisonShifts[url] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.isEmpty || Int(text) != nil else { throw DoviRemuxerError(localized("Invalid shift for \(url.lastPathComponent). Leave blank for Auto.")) }
            return RPUComparisonInput(url, shift: Int(text), inject: comparisonInject.contains(url))
        }
    }
    @discardableResult
    private func discardStaleComparisons(context: RemuxModel, including incoming: [RPUComparisonItem] = []) -> [URL: FileStamp] {
        let sources = Set(comparisonSources).intersection((originalComparison + processedComparison + incoming).map(\.source))
        var stamps: [URL: FileStamp] = [:]
        if !sources.isEmpty, let tools = context.tools, let temp = try? context.directories.info.workingDirectory {
            let service = context.rpuServiceFor(tools, temp: temp)
            stamps = service.cachedExtractions(sources, sample: RPUSample(seconds: sampleSeconds),
                outputDirectory: context.directories.info.outputDirectory).compactMapValues { try? FileStamp($0) }
        }
        let count = comparison.count
        let current: (RPUComparisonItem) -> Bool = { $0.isCurrent && stamps[$0.source] == $0.originalStamp }
        originalComparison.removeAll { !current($0) }
        if let base = processedComparison.first(where: { $0.source == comparisonBase }), current(base) {
            processedComparison.removeAll { !current($0) }
        } else { processedComparison = [] }
        if comparison.count != count { clearAnalysis() }
        return stamps
    }
    private func mergeComparison(_ values: [RPUComparisonItem], context: RemuxModel, original: Bool? = nil) -> Bool {
        let original = original ?? originals
        let stamps = discardStaleComparisons(context: context, including: values)
        guard !values.isEmpty, values.allSatisfy({ $0.isCurrent && stamps[$0.source] == $0.originalStamp }),
              original || values.first?.source == comparisonBase else { return false }
        let updated = Set(values.map(\.source))
        let items = (original ? originalComparison : processedComparison).filter { !updated.contains($0.source) } + values
        let ordered = comparisonSources.compactMap { source in items.first { $0.source == source } }
        if original { originalComparison = ordered } else { processedComparison = ordered }
        return true
    }
    func processRPUs(context: RemuxModel, queue: JobQueue) {
        discardDisallowedFallback(context: context)
        discardStaleComparisons(context: context)
        if originals { extractRPU(comparisonSources, context: context, queue: queue); return }
        guard !processing, let tools = context.tools else { return }
        do {
            let inputs = try comparisonRequests(comparisonWorkSources(all: true))
            guard let base = inputs.first, inputs.count > 1 else {
                extractRPU(comparisonSources, context: context, queue: queue)
                prepareComparison(context: context, queue: queue)
                return
            }
            let service = context.rpuServiceFor(tools, temp: try context.directories.info.workingDirectory)
            let rate = MediaTime.defaultFPS
            let sample = sampleSeconds, trim = comparisonTrim, levels = comparisonInject.isEmpty ? [] : try comparisonLevels()
            let fallback = context.configuration.comparisonAutoShiftFallback, token = comparisonGeneration
            let output = context.directories.info.outputDirectory
            let keys = try comparisonWorkKeys(inputs, context: context)
            let entries = try zip(inputs.dropFirst(), keys).map { donor, key -> (task: JobTask, result: InfoCache, key: ComparisonWorkKey) in
                let result = InfoCache()
                let task = try JobTask(kind: "Process RPUs", input: donor.url, sources: [base.url, donor.url], outputs: [], temp: service.temp) { runner, log in
                    let values = try service.compare([base, donor], sampleSeconds: sample, fps: rate, trimStart: trim, trimEnd: trim,
                        allowZeroShiftFallback: fallback, levels: levels, outputDirectory: output, runner: runner, log: log)
                    result["result"] = .comparison(values)
                    return []
                }
                return (task, result, key)
            }
            let jobs = try queue.enqueue(entries.map(\.task), tools: tools)
            error = nil; cancelledAutomaticKey = nil
            cancelledComparisonWork.removeAll()
            processingQueue = queue
            processingJobIDs.formIntersection(queue.jobs.map(\.id))
            processingJobIDs.formUnion(jobs.map(\.id))
            let extractionSample = RPUSample(seconds: sample, fps: rate)
            // Install each callback before the queue can finish on the main actor.
            for (job, entry) in zip(jobs, entries) {
                let result = entry.result, key = entry.key
                job.completion = { [weak self, weak context] job in
                    guard let self, let context else { return }
                    // Track resumable jobs by ID without retaining removed Queue history.
                    if job.status == .done {
                        self.processingJobIDs.remove(job.id)
                        self.cancelledComparisonWork.remove(key)
                    }
                    if token == self.comparisonGeneration, context.matchesRPUSettings(service), fallback == context.configuration.comparisonAutoShiftFallback,
                       job.status == .done, case .comparison(let values) = result["result"] {
                        _ = self.mergeComparison(values, context: context, original: false)
                    }
                    context.rpuRevision += 1
                    if job.status == .stopped { self.cancelledComparisonWork.insert(key) }
                }
                context.registerRPUExtraction(job, sample: extractionSample, outputDirectory: output)
            }
        } catch { self.error = error.localizedDescription }
    }
    private func rawVideoRate(for sources: [URL]) throws -> String? {
        guard !isComparison, !fps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sources.contains(where: { $0.pathExtension.lowercased() == "hevc" }) else { return nil }
        return try MediaTime.fpsArgument(fps)
    }
    private func extractionSample(for sources: [URL]) throws -> RPUSample? {
        guard let sampleSeconds, tab != .check else { return nil }
        return .duration(sampleSeconds, videoRate: try rawVideoRate(for: sources))
    }
    func rpuAvailability(_ sources: [URL]? = nil, context: RemuxModel, queue: JobQueue) -> [URL: RPUAvailability] {
        let sources = sources ?? comparisonSources
        let output = context.directories.info.outputDirectory
        guard let temp = try? context.directories.info.workingDirectory,
              case .success(let sample) = Result(catching: { try extractionSample(for: comparisonSources) }) else { return [:] }
        return context.rpuAvailability(sources, sample: sample, temp: temp, outputDirectory: output, queue: queue)
    }
    func rpuAvailabilityRequest(_ context: RemuxModel) -> InfoRPUAvailabilityRequest? {
        let sources = comparisonSources
        guard tab != .l5, !sources.isEmpty, let tools = context.tools,
              case .success(let sample) = Result(catching: { try extractionSample(for: sources) }) else { return nil }
        let directories = context.directories.info
        let scope = InfoRPUAvailabilityRequest.Scope(sample: sample, workingPath: directories.workingPath,
            output: directories.outputDirectory, tools: ObjectIdentifier(tools), findAtSource: context.configuration.findRPUAtSource,
            findInOutput: context.configuration.findRPUInOutput, cleanup: context.tempCleanupGeneration, reimport: reimportRevision)
        let session = isComparison ? localSession : context.session
        let selection = tab == .check ? [check.selected].compactMap { $0 } : analysisInputs
        return InfoRPUAvailabilityRequest(scope: scope, sources: sources, selection: selection, tab: tab,
                                          revision: context.rpuRevision, sourcesRevision: session.sourcesRevision)
    }
    func visibleRPUAvailability(_ request: InfoRPUAvailabilityRequest?, queue: JobQueue) -> [URL: RPUAvailability] {
        guard let request, let snapshot = rpuAvailabilitySnapshot, snapshot.scope == request.scope else { return [:] }
        let sources = Set(request.sources)
        return queue.rpuAvailability(snapshot.entries.filter { sources.contains($0.key) }, outdated: snapshot.revision != request.revision)
    }
    func refreshRPUAvailability(_ request: InfoRPUAvailabilityRequest?, context: RemuxModel) async {
        guard let request, !Task.isCancelled, request == rpuAvailabilityRequest(context) else { return }
        guard let tools = context.tools, let temp = try? context.directories.info.workingDirectory else {
            rpuAvailabilitySnapshot = nil
            return
        }
        let service = context.rpuServiceFor(tools, temp: temp)
        let entries = await Self.scanRPUAvailability(request.sources, service: service, sample: request.scope.sample, output: request.scope.output)
        guard !Task.isCancelled, request == rpuAvailabilityRequest(context) else { return }
        rpuAvailabilitySnapshot = (request.scope, service, entries, request.revision)
    }
    @concurrent private static func scanRPUAvailability(_ sources: [URL], service: RPUService, sample: RPUSample?, output: URL?) async -> [URL: RPUAvailabilityEntry] {
        RPUAvailabilityEntry.scan(sources, service: service, sample: sample, outputDirectory: output)
    }
    func referenceFrameCount(context: RemuxModel) -> Int? {
        guard let source = analysisInputs.first else { return nil }
        if isComparison { return comparisonItem(source)?.frames }
        guard let request = rpuAvailabilityRequest(context), let snapshot = rpuAvailabilitySnapshot, request.scope == snapshot.scope,
              case .available(let rpu)? = snapshot.entries[source] else { return nil }
        return snapshot.service.cachedSummary(rpu)?.frames
    }
    var extractionSources: [URL] { isComparison ? comparisonWorkSources(all: false) : analysisInputs }
    func extractRPU(_ sources: [URL]? = nil, context: RemuxModel, queue: JobQueue) {
        cancelledAutomaticKey = nil
        do {
            let output = context.directories.info.outputDirectory
            let sources = sources ?? extractionSources
            try context.extractRPU(sources, sample: try extractionSample(for: sources), temp: try context.directories.info.workingDirectory,
                                   outputDirectory: output, queue: queue)
        } catch { self.error = error.localizedDescription }
    }
    private func readRequest(_ action: InfoAction, sources: [URL], context: RemuxModel) throws -> (InfoRead, RPUService) {
        guard let tools = context.tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings.")) }
        let shiftText = shift.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesShift = !isComparison && sources.count > 1 && [.frame, .cuts, .plots].contains(action)
        if usesShift, let source = analysisInputs.last, let issue = analysisShiftError(source) { throw DoviRemuxerError(issue) }
        let sample = action == .capture || action == .detectL5 ? nil : try extractionSample(for: sources)
        let overrideFPS = action == .capture || action == .cuts
            ? try rawVideoRate(for: sources).map(MediaTime.fps) : nil
        let service = context.rpuServiceFor(tools, temp: try context.directories.info.workingDirectory)
        let inspector = context.inspectorFor(tools, temp: service.temp)
        if analysisTools !== tools {
            // In-flight reads keep their old cache when the tool session is replaced.
            analysisCache = InfoCache(); analysisTools = tools
        }
        let output = context.directories.info.outputDirectory
        let comparisonInputs = try comparisonRequests(action == .checksums ? sources : [])
        let levels = comparisonInputs.contains(where: \.inject) ? try comparisonLevels() : []
        let detectedShift = usesShift && shiftText.isEmpty ? comparisonSession?.shift(sources[0], sources[1]) : nil
        let files: [URL]?
        if action == .levels {
            files = try sources.map { source in
                guard let item = loadedComparisonItem(source) else { throw DoviRemuxerError(localized("RPU changed during comparison.")) }
                return item.normalized
            }
        } else { files = action == .checksums ? nil : previewFiles }
        let request = InfoRead(action: action, inputs: sources, sourceStamps: try sources.map(FileStamp.init), comparisonInputs: comparisonInputs, sample: sample, overrideFPS: overrideFPS,
                               shift: Int(shiftText), detectedShift: detectedShift, frame: frameIndex, comparisonTrim: comparisonTrim, plotTrim: plotTrim, plot: plotType, target: plotTarget,
                               injectLevels: levels,
                               captureIndex: captureIndex, l5Settings: context.configuration.l5Settings,
                               allowZeroFallback: context.configuration.comparisonAutoShiftFallback,
                               outputDirectory: output, inspector: inspector, cache: analysisCache,
                               previewFiles: files, previewStamps: try (files ?? []).map(FileStamp.init),
                               previewCounts: isComparison && action != .checksums ? analysisInputs.compactMap { source in comparison.first { $0.source == source }?.frames } : nil, rpuOnly: isComparison, originals: originals)
        return (request, service)
    }
    func perform(_ action: InfoAction, context: RemuxModel, queue: JobQueue, cachedOnly: Bool = false, addingL5Samples: Bool = false) {
        discardDisallowedFallback(context: context)
        if isComparison { discardStaleComparisons(context: context) }
        read(action, sources: action == .checksums ? comparisonWorkSources(all: true) : nil, context: context, queue: queue, cachedOnly: cachedOnly, addingL5Samples: addingL5Samples)
    }
    /// Expects stale comparisons to be discarded already, so one refresh checks the files once.
    private func read(_ action: InfoAction, sources requested: [URL]?, context: RemuxModel, queue: JobQueue, cachedOnly: Bool, addingL5Samples: Bool = false) {
        if !cachedOnly { cancelledAutomaticKey = nil }
        guard !busy, context.tools != nil else { return }
        if isComparison, action != .checksums, previewFiles == nil {
            read(.checksums, sources: nil, context: context, queue: queue, cachedOnly: cachedOnly)
            return
        }
        let capture = action == .capture || action == .detectL5
        if capture {
            if let preparedL5Settings, preparedL5Settings != context.configuration.l5Settings { clearL5(keepingVideoDetails: true) }
            preparedL5Settings = context.configuration.l5Settings
            invalidateStaleL5()
        }
        if action == .detectL5 && addingL5Samples && l5Detection?.hasSampleCapacity == false { return }
        do {
            let sources: [URL]
            if let requested { sources = requested }
            else if action == .levels || action == .checksums { sources = comparisonReadSources(context: context, queue: queue) }
            else if capture { sources = captureSource.map { [$0] } ?? [] }
            else { sources = analysisInputs }
            guard !sources.isEmpty else { return }
            let (request, service) = try readRequest(action, sources: sources, context: context)
            let cached = try request.cachedValue(service)
            if cachedOnly && cached == nil { return }
            let token = capture ? captureGeneration : generation
            let id = UUID(); operationID = id
            busy = true; capturing = capture
            if capture { captureError = nil } else { error = nil; warnings = []; alignmentFailure = nil }
            if [.frame, .cuts, .plots].contains(action), !isComparison {
                resolvedAlignment = knownAnalysisShift.map { .init(shift: $0) }
            }
            if let cached {
                finish(.success(cached), request: request, service: service, token: token, id: id, context: context, addingL5Samples: addingL5Samples)
            } else {
                status = localized("Analyzing…")
                let runner = ToolRunner(timeout: 30); self.runner = runner; context.lightRunners[id] = runner; context.lightInputs[id] = sources
                Task {
                    let result = await Task.detached { Result { try request.read(service, runner: runner) { event in Task { @MainActor in context.append(event) } } } }.value
                    context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id); self.runner = nil
                    finish(result, request: request, service: service, token: token, id: id, context: context, addingL5Samples: addingL5Samples)
                }
            }
        } catch {
            busy = false; capturing = false; operationID = nil
            if capture { captureError = error.localizedDescription }
            else { self.error = error.localizedDescription; alignmentFailure = error as? CutAlignmentError }
        }
    }
    private func finish(_ result: Result<InfoResult, Error>, request: InfoRead, service: RPUService, token: Int, id: UUID, context: RemuxModel, addingL5Samples: Bool) {
        guard operationID == id else { return }
        let capture = capturing
        busy = false; capturing = false; operationID = nil
        guard token == (capture ? captureGeneration : generation) else {
            if !comparisonSources.isEmpty || captureSource != nil { status = localized("Settings changed — read again") }
            if !capture { lastAutomaticKey = nil }
            else if request.inputs.first != captureSource {
                // The new source could not restore its preview or position during this read.
                captureVideo = nil
                prepareL5Preview(context: context)
            }
            return
        }
        if capture, request.l5Settings != context.configuration.l5Settings {
            status = localized("Settings changed — read again"); return
        }
        guard context.matchesRPUSettings(service) else {
            status = localized("Settings changed — read again"); lastAutomaticKey = nil; return
        }
        guard !isComparison || request.originals || request.allowZeroFallback == context.configuration.comparisonAutoShiftFallback else {
            status = localized("Settings changed — read again"); lastAutomaticKey = nil; return
        }
        do { try request.validateSources() }
        catch {
            invalidateRPU(); clearL5()
            if capture { captureError = error.localizedDescription } else { self.error = error.localizedDescription }
            status = localized("Analysis failed")
            return
        }
        switch result {
        case .failure(is CancellationError): status = localized("Analysis cancelled")
        case .failure(let missing as RPUExtractionRequired): status = missing.localizedDescription
        case .failure(let failure):
            if capture { captureError = failure.localizedDescription }
            else { error = failure.localizedDescription; alignmentFailure = failure as? CutAlignmentError }
            status = localized("Analysis failed")
        case .success(let value):
            status = sampleSeconds.map { localized("Ready · sample \($0.formatted()) s") } ?? localized("Ready · full range")
            var pairShift: SceneCuts.Alignment?
            switch value {
            case .levels(let values, let errors):
                levelExports = values
                levelErrors = errors
                error = analysisInputs.compactMap { source in
                    errors[source].map { "\(source.lastPathComponent): \($0)" }
                }.first
                if error != nil { status = localized("Analysis failed") }
            case .reports(let text): reports = text
            case .frames(let text, let shift): frameReports = text; resolvedAlignment = shift; pairShift = shift; status = localized("Ready · selected RPU frame")
            case .cuts(let cuts, let shift): cutResults = cuts; resolvedAlignment = shift; pairShift = shift
            case .plots(let result):
                plotType = result.type; plotSummaries = result.summaries
                plots = result.files; plotCaption = result.caption; visiblePlot = plots.firstIndex { $0 != nil } ?? 0
                resolvedAlignment = result.alignment; pairShift = result.alignment
                error = result.error; alignmentFailure = result.alignmentFailure
                if error != nil { status = localized("Analysis failed") }
                lastAutomaticKey = refreshKey(context)
            case .comparison(let values):
                guard mergeComparison(values, context: context) else {
                    status = localized("Settings changed — read again"); lastAutomaticKey = nil; return
                }
                let reference = values.first { $0.source == comparisonReference }
                frameIndex = min(max(0, frameIndex), (reference ?? values[0]).frames - 1); lastAutomaticKey = nil
                if let reference, comparedSource == nil {
                    comparedSource = (values.first { $0.checksum != reference.checksum } ?? values.first { $0.source != reference.source } ?? reference).source
                }
            case .capture(let frame, let proposal, let issue):
                captureStamp = request.sourceStamps.first
                captureIssue = issue
                captured = frame; area = proposal ?? ActiveArea(); captureDetected = proposal != nil
                captureIndex = Int((frame.seconds * frame.video.fps).rounded())
                status = proposal == nil ? localized("L5 not detected. Try another frame or enter margins") : localized("Ready · one keyframe")
                if l5Detection != nil { status = l5Status }
                rememberL5Preview(context: context)
            case .l5Detection(let result):
                automaticL5Detection = result
                captureStamp = request.sourceStamps.first
                let samples = addingL5Samples ? l5Detection?.addingSamples(from: result) ?? result : result
                l5Detection = samples
                context.l5Preview.remember(samples, source: request.inputs[0], settings: request.l5Settings)
                selectL5Sample(samples.samples.indices.first(where: { samples.issue(at: $0) != nil }) ?? 0)
                status = l5Status
                rememberL5Preview(context: context)
            }
            if !isComparison, request.sourceStamps.count == 2, let pairShift {
                if pairShift.usedFallback { warnings = [request.inputs[1].lastPathComponent + localized(": could not determine shift — using 0")] }
                // A shift found in a sample may not fit the full videos.
                else if request.sample == nil { comparisonSession?.rememberShift(pairShift.shift, warning: pairShift.warning, a: request.sourceStamps[0], b: request.sourceStamps[1]) }
            }
        }
    }
    func exportCuts(_ result: InfoCuts, edl: Bool) {
        do {
            let text = try edl ? result.edl() : result.cuts.txt
            let source = result.source
            let panel = NSSavePanel(); panel.nameFieldStringValue = source.lastPathComponent + (edl ? ".cuts.edl" : ".cuts.txt")
            panel.directoryURL = source.deletingLastPathComponent()
            if panel.runModal() == .OK, let url = panel.url {
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch { self.error = error.localizedDescription }
    }
}
