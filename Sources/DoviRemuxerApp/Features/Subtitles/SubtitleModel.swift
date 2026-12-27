import AppKit
import Observation
import UniformTypeIdentifiers
import DoviRemuxerCore

@MainActor @Observable final class SubtitleModel {
    nonisolated static let groupRange = 0..<26
    nonisolated static let groupThreshold = 80

    enum Tab: String, CaseIterable { case compare, timing
        var title: String { self == .compare ? localized("Compare") : localized("Timing & tags") }
    }
    enum Tag: Hashable {
        case italics, top, image
        var title: String {
            switch self {
            case .italics: "<i>"
            case .top: "an8"
            case .image: localized("Image")
            }
        }
        func matches(_ cue: SRTCue) -> Bool {
            switch self {
            case .italics: cue.hasItalics
            case .top: cue.hasTopPlacement
            case .image: true
            }
        }
        func ranges(in text: String) -> [NSRange] {
            let pattern: NSRegularExpression? = switch self {
            case .italics: SubtitleNormalization.italicTags
            case .top: SRTCue.topPlacementTag
            case .image: nil
            }
            return pattern?.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range) ?? []
        }
    }
    enum Side: Hashable {
        case target, reference
        var title: String { self == .target ? localized("Target") : localized("Reference") }
        var copyTitle: String { self == .target ? localized("Copy target text") : localized("Copy reference text") }
    }
    struct TimingCues {
        let cues: [SRTCue]
        let italicsCount: Int
        let topCount: Int
        let indicesByID: [Int: Int]

        init(cues: [SRTCue], isText: Bool) {
            self.cues = cues
            italicsCount = isText ? cues.count(where: Tag.italics.matches) : 0
            topCount = isText ? cues.count(where: Tag.top.matches) : 0
            indicesByID = Dictionary(uniqueKeysWithValues: cues.enumerated().map { ($0.element.id, $0.offset) })
        }

        func firstVisibleIndex(in visible: Set<Int>) -> Int? {
            visible.lazy.compactMap { indicesByID[$0] }.min()
        }
    }
    private(set) var sources: [SubtitleSource] = []
    private(set) var scanning = false
    @ObservationIgnored private var folderScan: Task<Void, Never>?
    private var requestedTarget: UUID?
    private var initialSelection: [UUID]?
    @ObservationIgnored private var selectionRevision = 0
    @ObservationIgnored let sourceColumnSize = SplitPaneSize(315)
    var tab = Tab.compare {
        didSet { if oldValue != tab { restoreEditsPreference() } }
    }
    private let defaultInputFPS: String
    var targetFPS: String { didSet { if oldValue != targetFPS { refresh() } } }
    var usesCustomTargetFPS = false
    var options: SubtitleCompareOptions { didSet { if oldValue != options { refresh() } } }
    private(set) var targetID: UUID?
    private(set) var selectedID: UUID?
    private(set) var difference: SubtitleDifference? {
        didSet { timingCache.removeAll() }
    }
    @ObservationIgnored private var timingCache: [Side: TimingCues] = [:]
    private(set) var showsEdits = false
    @ObservationIgnored private var hiddenEdits: Set<UUID> = []
    private(set) var busy = false
    var error: String?
    private(set) var status = localized("Add SRT, TXT or a TopSubs folder")
    private(set) var normalization = SubtitleNormalization()
    var offsetsFollowShift = true
    var anchors: [UUID: Int] = [:]
    private struct Pair: Hashable { let target: UUID; let reference: UUID }
    private var offsets: [Pair: String] = [:]
    var targetTagHighlights: Set<Tag> = []
    var referenceTagHighlights: Set<Tag> = []
    private(set) var targetScrollCue: Int?
    private(set) var referenceScrollCue: Int?
    @ObservationIgnored var visibleTargetCues: Set<Int> = []
    @ObservationIgnored var visibleReferenceCues: Set<Int> = []
    @ObservationIgnored private(set) var comparisonScroll = SubtitleScrollAnchor<String>()
    @ObservationIgnored private(set) var targetTimingScroll = SubtitleScrollAnchor<Int>()
    @ObservationIgnored private(set) var referenceTimingScroll = SubtitleScrollAnchor<Int>()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var imports: [UUID: Task<Void, Never>] = [:]
    private var grouping: Task<Void, Never>?
    @ObservationIgnored private var comparisonPair: [UUID] = []
    @ObservationIgnored private var reloadPreview: (generation: Int, difference: SubtitleDifference)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var groupGeneration = 0
    @ObservationIgnored private var groupRepresentatives: [Int: UUID] = [:]
    @ObservationIgnored private var updatingGroups: Set<Int>?
    private var requestedTargets: [Int: UUID] = [:]
    @ObservationIgnored private var groupTargets: [Int: UUID] = [:]
    @ObservationIgnored private var fingerprints: [UUID: SubtitleFingerprint] = [:]
    @ObservationIgnored private var pendingGroups: Set<UUID> = []

    init(configuration: Configuration = Configuration()) {
        defaultInputFPS = configuration.subtitleInputFPS
        targetFPS = configuration.subtitleTargetFPS
        options = configuration.subtitleComparison
    }

    var hasUnsavedEdits: Bool { sources.contains(where: \.hasUnsavedEdits) }
    var inputs: [URL] { sources.map(\.url) }
    var target: SubtitleSource? { sources.first { $0.id == targetID } }
    var selected: SubtitleSource? { sources.first { $0.id == selectedID } }
    var reference: SubtitleSource? { selectedID == targetID ? nil : selected }
    var left: [SRTCue] { difference?.rows.compactMap(\.left) ?? [] }
    var right: [SRTCue] { difference?.rows.compactMap(\.right) ?? [] }
    func timingCues(on side: Side) -> TimingCues {
        // Keep views subscribed to the prepared subtitles even when the counts are cached.
        _ = difference
        if let cached = timingCache[side] { return cached }
        let source = side == .target ? target : reference
        let cues = side == .target ? left : right
        let prepared = TimingCues(cues: cues, isText: source?.isImages == false)
        timingCache[side] = prepared
        return prepared
    }
    var anyLoading: Bool { sources.contains(where: \.loading) }
    var isGrouping: Bool { grouping != nil }
    var existingGroups: [Int] { Set(sources.compactMap(\.group)).sorted() }
    var canShowEdits: Bool {
        guard reference == nil, let target, target.isReady else { return false }
        return showsEdits || target.modified
    }

    func setShowEdits(_ visible: Bool) {
        guard let target, canShowEdits, showsEdits != visible else { return }
        if visible { hiddenEdits.remove(target.id) } else { hiddenEdits.insert(target.id) }
        showsEdits = visible
        refresh()
    }

    func restoreEditsPreference() {
        let visible = preferredEditsVisibility
        guard showsEdits != visible else { return }
        showsEdits = visible
        refresh()
    }

    private var preferredEditsVisibility: Bool {
        guard tab == .compare, reference == nil, let target else { return false }
        return target.modified && !hiddenEdits.contains(target.id)
    }

    func configure(_ value: SubtitleNormalization) {
        if normalization != value { normalization = value; refresh() }
    }
    @discardableResult func acceptDrop(_ urls: [URL], session: SourceSession, asTarget: Bool = false) -> Bool {
        guard !scanning else { return false }
        let roots = urls.filter { $0.isFileURL && (["srt", "txt"].contains($0.pathExtension.lowercased()) ||
            $0.lastPathComponent == TopsubsIndex.filename ||
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
            .map { Self.sourceURL($0.lastPathComponent == TopsubsIndex.filename ? $0.deletingLastPathComponent() : $0) }
        guard !roots.isEmpty else { return false }
        if !roots.contains(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !Self.isTopsubs($0) }) {
            importSources(roots, session: session, asTarget: asTarget); return true
        }
        let recursive = session.recursive, maxLevels = session.folderSearchLevels
        let recursionRevision = session.recursionRevision
        let selectionRevision = selectionRevision
        let sourcesAtStart = sources.map { (id: $0.id, path: $0.url.path) }
        let deeper = session.searchSubfoldersIfEmpty && sources.isEmpty
        scanning = true; error = nil; status = localized("Finding inputs…")
        folderScan = Task {
            defer { scanning = false; folderScan = nil }
            do {
                let scan = Task.detached {
                    try Batch.discoverInputs(roots, recursive: recursive, searchSubfoldersIfEmpty: deeper,
                                             extensions: ["srt", "txt"], maxLevels: maxLevels,
                                             sourceDirectory: Self.isTopsubs, checkCancellation: Task.checkCancellation)
                }
                let result = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
                try Task.checkCancellation()
                session.updateRecursion(result.recursive, ifUnchangedSince: recursionRevision)
                let currentIDs = Set(sources.map(\.id))
                let removed = Set(sourcesAtStart.filter { !currentIDs.contains($0.id) }.map(\.path))
                let inputs = result.inputs.filter { !removed.contains($0.path) }
                importSources(inputs, session: session, asTarget: asTarget, selectRoles: self.selectionRevision == selectionRevision)
                status = result.inputs.isEmpty ? localized("No supported inputs found.") : localized("Sources: \(sources.count)")
            } catch is CancellationError { status = localized("Reading cancelled") }
            catch { self.error = error.localizedDescription }
        }
        return true
    }
    nonisolated private static func isTopsubs(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
            FileManager.default.fileExists(atPath: url.appendingPathComponent(TopsubsIndex.filename).path)
    }
    nonisolated private static func sourceURL(_ url: URL) -> URL {
        let resolved = url.resolvingSymlinksInPath()
        return URL(fileURLWithPath: resolved.path, isDirectory: isTopsubs(resolved))
    }
    nonisolated private static func stamp(_ url: URL) throws -> FileStamp {
        try FileStamp(url.hasDirectoryPath ? url.appendingPathComponent(TopsubsIndex.filename) : url)
    }
    private func importSources(_ urls: [URL], session: SourceSession, asTarget: Bool, selectRoles: Bool = true) {
        let empty = sources.isEmpty
        var imported: [SubtitleSource] = [], fresh: [SubtitleSource] = []
        for url in urls {
            let url = Self.sourceURL(url)
            if let source = sources.first(where: { $0.url == url }) {
                if !imported.contains(where: { $0 === source }) {
                    imported.append(source)
                    if !source.loading, !source.isReady || (try? Self.stamp(url)) != source.stamp {
                        if source.modified { source.failed(localized("File changed on disk. Your edits were kept. Remove and add it again to reload it.")) }
                        else { fresh.append(source) }
                    }
                }
                continue
            }
            let source = SubtitleSource(url, textFPS: defaultInputFPS)
            source.onEdit = { [weak self, weak source] edit in
                guard let self else { return }
                if case .text = edit, let source {
                    invalidateGroupMatches(for: source)
                    if source.group != nil || pendingGroups.contains(source.id) { updateGroups(debounce: true) }
                }
                refresh()
            }
            sources.append(source); imported.append(source); fresh.append(source); session.register(url)
        }
        guard let first = imported.first else { return }
        if selectRoles {
            if asTarget, !empty {
                requestedTarget = imported.first(where: { !Self.isTopsubs($0.url) })?.id
            } else if empty { initialSelection = imported.map(\.id); selectedID = first.id }
            else {
                initialSelection = nil
                // The first text source will become Target; keep an existing image reference selected.
                if targetID != nil || first.isTopSubs || selected?.isTopSubs != true { select(first) }
            }
        }
        for source in fresh {
            if !source.isTopSubs { pendingGroups.insert(source.id) }
            load(source, rereading: true)
        }
        reconcileImportedRoles()
        if selectRoles && asTarget && fresh.isEmpty { updateGroupTarget() }
        refresh()
    }
    private func reconcileImportedRoles() {
        if let requestedTarget, let source = sources.first(where: { $0.id == requestedTarget }), !source.loading {
            self.requestedTarget = nil
            if source.document != nil { _ = assignTarget(source) }
        }
        if targetID == nil, let first = sources.first(where: { !$0.isImages && ($0.loading || $0.document != nil) }), first.document != nil { targetID = first.id }
        if let initialSelection, targetID != nil || !sources.contains(where: \.loading) {
            selectedID = initialSelection.first { $0 != targetID } ?? targetID
            self.initialSelection = nil
        }
        if reference?.isImages == true { tab = .timing }
    }
    func choose(session: SourceSession, asTarget: Bool = false) {
        let panel = NSOpenPanel(); panel.message = localized("Choose SRT, TXT or a Dovi Remuxer TopSubs folder")
        panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")!, UTType(filenameExtension: "txt")!, .json]
        guard panel.runModal() == .OK else { return }
        _ = acceptDrop(panel.urls, session: session, asTarget: asTarget)
    }
    static func confirmsDiscardingEdits(_ question: String = localized("Discard unsaved subtitle edits?"), action: String = localized("Discard")) -> Bool {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = localized("Edits made since the last SRT export will be lost.")
        alert.addButton(withTitle: action).hasDestructiveAction = true
        alert.addButton(withTitle: localized("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    func clearSources() {
        cancel()
        for source in sources { source.undoManager.removeAllActions(); source.onEdit = nil }
        selectionRevision += 1; groupGeneration += 1
        sources = []; initialSelection = nil; requestedTarget = nil; targetID = nil; selectedID = nil
        anchors = [:]; offsets = [:]; hiddenEdits = []; pendingGroups = []; fingerprints = [:]
        groupTargets = [:]; groupRepresentatives = [:]; updatingGroups = nil
        difference = nil; comparisonPair = []; error = nil; showsEdits = false
        status = localized("Add SRT, TXT or a TopSubs folder")
    }

    func remove(_ source: SubtitleSource) {
        selectionRevision += 1
        imports.removeValue(forKey: source.id)?.cancel(); source.undoManager.removeAllActions(); source.onEdit = nil
        sources.removeAll { $0.id == source.id }; anchors[source.id] = nil
        hiddenEdits.remove(source.id); pendingGroups.remove(source.id)
        if let group = source.group { forgetGroupTarget(source.id, in: group) }
        invalidateGroupMatches(for: source)
        initialSelection?.removeAll { $0 == source.id }
        if requestedTarget == source.id { requestedTarget = nil }
        offsets = offsets.filter { $0.key.target != source.id && $0.key.reference != source.id }
        if targetID == source.id { targetID = sources.first(where: { !$0.isImages && $0.document != nil })?.id }
        if selectedID == source.id { selectedID = sources.first(where: { $0.id != targetID })?.id ?? targetID }
        guard !sources.isEmpty || scanning else { clearSources(); return }
        reconcileImportedRoles(); updateGroups(); refresh()
    }
    func select(_ source: SubtitleSource) {
        selectionRevision += 1
        initialSelection = nil; requestedTarget = nil
        if source.isImages { tab = .timing }
        selectedID = source.id; refresh()
    }
    func setTarget(_ source: SubtitleSource) {
        let changed = assignTarget(source, explicit: true)
        updateGroupTarget()
        if changed { refresh() }
    }
    private func assignTarget(_ source: SubtitleSource, explicit: Bool = false) -> Bool {
        guard source.document != nil, sources.contains(where: { $0 === source }) else { return false }
        if explicit { selectionRevision += 1 }
        requestedTarget = nil; initialSelection = nil
        guard source.id != targetID else { return false }
        let old = targetID
        targetID = source.id
        if selectedID == source.id { selectedID = old ?? sources.first(where: { $0.id != source.id })?.id ?? source.id }
        return true
    }
    func offset(for source: SubtitleSource) -> String {
        guard let targetID else { return "" }
        return offsets[Pair(target: targetID, reference: source.id)] ?? ""
    }
    func setOffset(_ value: String, for source: SubtitleSource) {
        guard let targetID, source.id != targetID, offset(for: source) != value else { return }
        offsets[Pair(target: targetID, reference: source.id)] = value.isEmpty ? nil : value
        refresh()
    }
    func setShift(_ value: String, for source: SubtitleSource, keepingOffsetFor reference: UUID? = nil) {
        guard source.shift != value, sources.contains(where: { $0 === source }) else { return }
        let milliseconds = try? Self.parseShift(value)
        if offsetsFollowShift, let milliseconds, milliseconds != source.lastValidShift {
            let (delta, outOfRange) = milliseconds.subtractingReportingOverflow(source.lastValidShift)
            var adjustedOffsets = offsets
            for (pair, text) in offsets where pair.target == source.id && pair.reference != reference {
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty, let offset = try? Self.parseShift(text) else { continue }
                let (adjusted, offsetOutOfRange) = offset.addingReportingOverflow(delta)
                guard !outOfRange, !offsetOutOfRange else {
                    error = localized("Subtitle time is out of range.")
                    return
                }
                adjustedOffsets[pair] = String(adjusted)
            }
            offsets = adjustedOffsets
        }
        source.recordShift(value, milliseconds: milliseconds)
        refresh()
    }
    func reloadEncoding(_ source: SubtitleSource, encoding: SubtitleEncoding) {
        guard !source.modified else { error = localized("Encoding cannot be changed after editing. Remove and add this source again to reload it."); return }
        load(source, encoding: encoding)
    }
    private func load(_ source: SubtitleSource, encoding: SubtitleEncoding? = nil, rereading: Bool = false) {
        var previous = difference
        if previous == nil, reloadPreview?.generation == generation { previous = reloadPreview?.difference }
        if busy { previous = nil }
        imports[source.id]?.cancel(); source.beginLoading(encoding: encoding); refresh()
        if let previous, source.id == targetID || source.id == reference?.id {
            reloadPreview = (generation, previous)
        }
        let url = source.url, encoding = source.encoding, bytes = rereading ? nil : source.data
        imports[source.id] = Task { [weak self, weak source] in
            let result = await Self.read(url, data: bytes, encoding: encoding)
            guard let self, let source, !Task.isCancelled, sources.contains(where: { $0 === source }) else { return }
            imports[source.id] = nil
            switch result {
            case .success(let value):
                if source.document != nil { invalidateGroupMatches(for: source) }
                source.loaded(data: value.data, document: value.document, images: value.images, encoding: value.encoding,
                              stamp: value.stamp ?? source.stamp)
                reconcileImportedRoles()
                if source.isImages, selectedID == source.id { tab = .timing }
                updateGroups(); refresh()
            case .failure(let failure): source.failed(failure.localizedDescription); reconcileImportedRoles(); updateGroups(); refresh()
            }
        }
    }
    private struct Imported: Sendable {
        let data: Data?; let document: SRTDocument?; let images: TopsubsIndex?
        let encoding: SubtitleEncoding?; let stamp: FileStamp?
    }
    @concurrent private static func read(_ url: URL, data: Data?, encoding: SubtitleEncoding) async -> Result<Imported, Error> {
        Result {
            let stamp = try data == nil ? stamp(url) : nil
            if (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
                let images = try TopsubsIndex.read(url)
                guard !images.images.isEmpty else { throw DoviRemuxerError(localized("TopSubs folder contains no images.")) }
                return Imported(data: nil, document: nil, images: images, encoding: nil, stamp: stamp)
            }
            let data = try data ?? Data(contentsOf: url)
            let decoded = try SubtitleEncoding.decode(data, as: encoding), doc = try SRTDocument(decoded.text)
            return Imported(data: data, document: doc, images: nil, encoding: decoded.encoding, stamp: stamp)
        }
    }
    func cancel() {
        folderScan?.cancel()
        for (id, task) in imports {
            task.cancel()
            sources.first(where: { $0.id == id })?.failed(localized("Reading cancelled"))
        }
        imports.removeAll(); reconcileImportedRoles()
        grouping?.cancel(); grouping = nil
        for source in sources {
            if let group = source.group, requestedTargets[group] != nil { source.groupMatch = nil }
        }
        requestedTargets.removeAll()
        if let preview = reloadPreview, preview.generation == generation,
           [targetID, reference?.id].compactMap({ $0 }) == comparisonPair,
           target?.isReady != false, reference?.isReady != false {
            difference = preview.difference
        } else if busy || target?.isReady == false || reference?.isReady == false { difference = nil }
        reloadPreview = nil
        task?.cancel(); task = nil; generation += 1; busy = false; status = localized("Subtitle work cancelled")
    }
    func refresh() {
        reloadPreview = nil
        generation += 1; task?.cancel()
        let pair = [targetID, reference?.id].compactMap { $0 }
        if pair != comparisonPair {
            difference = nil; comparisonPair = pair
            showsEdits = preferredEditsVisibility
            visibleTargetCues.removeAll(); visibleReferenceCues.removeAll()
            targetScrollCue = nil; referenceScrollCue = nil
            comparisonScroll = SubtitleScrollAnchor()
            targetTimingScroll = SubtitleScrollAnchor()
            referenceTimingScroll = SubtitleScrollAnchor()
        }
        guard target != nil || reference != nil else {
            difference = nil; busy = false; return
        }
        let source = target, other = reference
        guard source == nil || source?.isReady == true, other == nil || other?.isReady == true else { difference = nil; busy = false; return }
        let a = source?.cues ?? [], b = other?.cues
        let originalText = showsEdits ? source?.originalsOfEditedCues : nil
        let imageReference = other?.isImages == true
        let inputFPS = source?.fps ?? "23.976", otherFPS = other?.fps
        let shift = source?.shift ?? "0", offset = other.map { self.offset(for: $0) } ?? "0"
        let target = targetFPS, normalization = normalization, options = options, token = generation
        busy = true
        task = Task { [weak self] in
            do {
                // Only typing over a visible preview waits.
                if self?.difference != nil { try await Task.sleep(for: .milliseconds(140)) }
                let result = try await Self.prepare(a: a, b: b, inputFPS: inputFPS, otherFPS: otherFPS, shift: shift, offset: offset, target: target,
                                                    normalization: normalization, imageReference: imageReference, options: options,
                                                    originalText: originalText)
                guard let self, !Task.isCancelled, generation == token else { return }
                difference = result; error = nil; busy = false
                status = sources.count == 1 ? localized("Ready · 1 source") : localized("Ready · \(sources.count) sources")
            } catch is CancellationError { }
            catch {
                guard let self, !Task.isCancelled, generation == token else { return }
                // Keep the last preview while a shift or FPS is only partly typed.
                self.error = error.localizedDescription; busy = false
            }
        }
    }
    @concurrent private static func prepare(a: [SRTCue], b: [SRTCue]?, inputFPS: String, otherFPS: String?, shift: String, offset: String, target: String,
        normalization: SubtitleNormalization, imageReference: Bool, options: SubtitleCompareOptions,
        originalText: [Int: String]?) async throws -> SubtitleDifference {
        let shift = try parseShift(shift), offset = try parseShift(offset)
        let target = try SRTDocument.frameRate(target)
        let left = try SRTDocument(cues: a).prepared(inputFPS: SRTDocument.frameRate(inputFPS), targetFPS: target, shift: shift, normalization: normalization, keepingEmptyCues: true)
        if let originalText {
            return try SubtitleDifference(edited: left.cues, originalText: originalText, normalization: normalization, options: options)
        }
        var referenceNormalization = normalization
        if imageReference {
            // Image cues carry indexed file paths, not subtitle text.
            referenceNormalization.ellipsis = .off
            referenceNormalization.italics = .off
        }
        let right = try b.map { try SRTDocument(cues: $0).prepared(inputFPS: SRTDocument.frameRate(otherFPS ?? "23.976"), targetFPS: target, shift: offset, normalization: referenceNormalization, keepingEmptyCues: true).cues }
        try Task.checkCancellation()
        return try SubtitleDifference(left: left.cues, right: right, options: options)
    }
    private func forgetGroupTarget(_ id: UUID, in group: Int) {
        if groupTargets[group] == id { groupTargets[group] = nil }
        if requestedTargets[group] == id { requestedTargets[group] = nil }
    }
    func isUpdatingMatch(for source: SubtitleSource) -> Bool {
        guard let group = source.group, let pending = requestedTargets[group] else { return false }
        return pending != source.id
    }

    private func updateGroupTarget() {
        guard let target, target.document != nil, let group = target.group,
              (requestedTargets[group] ?? groupTargets[group]) != target.id else { return }
        groupTargets[group] = nil
        requestedTargets[group] = target.id
        // Keep peer scores visible until the replacement scores are committed together.
        target.groupMatch = nil
        // Preserve other pending target changes or a full regroup already in progress.
        let groups: Set<Int>? = grouping == nil ? [group] : updatingGroups?.union([group])
        updateGroups(only: groups)
    }

    private func invalidateGroupMatches(for source: SubtitleSource) {
        fingerprints[source.id] = nil
        if source.groupMatch != nil { source.groupMatch = nil }
        for member in sources where member.groupMatch?.reference == source.url { member.groupMatch = nil }
    }

    private func updateGroups(debounce: Bool = false, only groups: Set<Int>? = nil) {
        updatingGroups = groups
        grouping?.cancel(); groupGeneration += 1
        guard !anyLoading, sources.contains(where: { $0.document != nil }) else { grouping = nil; return }
        let token = groupGeneration
        grouping = Task { [weak self] in
            defer { if let self, token == groupGeneration { grouping = nil } }
            if debounce {
                do { try await Task.sleep(for: .milliseconds(200)) }
                catch { return }
            }
            guard let self, !Task.isCancelled, !anyLoading else { return }
            let values = sources.compactMap { source -> GroupInput? in
                if let groups, source.group.map(groups.contains) != true { return nil }
                return source.document.map { GroupInput(id: source.id, url: source.url, cues: $0.cues, fingerprint: fingerprints[source.id], previous: source.group,
                                                 needsGroup: pendingGroups.contains(source.id)) }
            }
            let imageGroups = Set(sources.filter(\.isTopSubs).compactMap(\.group))
            let references = groupTargets.merging(requestedTargets) { _, latest in latest }
            guard let result = await Self.groups(values, previous: groupRepresentatives, references: references,
                                                 active: targetID, imageGroups: imageGroups),
                  !Task.isCancelled, token == groupGeneration else { return }
            if groups == nil { groupRepresentatives = result.representatives }
            groupTargets.merge(result.references) { _, latest in latest }
            requestedTargets.removeAll()
            fingerprints.merge(result.fingerprints) { _, new in new }
            let sourcesByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            for result in result.assignments {
                pendingGroups.remove(result.id)
                if let source = sourcesByID[result.id] {
                    if source.group != result.group { source.group = result.group }
                    if source.groupMatch != result.match { source.groupMatch = result.match }
                }
            }
        }
    }
    private struct GroupInput: Sendable {
        let id: UUID
        let url: URL
        let cues: [SRTCue]
        let fingerprint: SubtitleFingerprint?
        let previous: Int?
        let needsGroup: Bool
    }
    private struct GroupResult: Sendable {
        let id: UUID
        let group: Int?
        var match: SubtitleSource.GroupMatch?
    }
    @concurrent private static func groups(_ values: [GroupInput], previous: [Int: UUID], references: [Int: UUID], active: UUID?, imageGroups: Set<Int>)
        async -> (assignments: [GroupResult], representatives: [Int: UUID], references: [Int: UUID], fingerprints: [UUID: SubtitleFingerprint])? {
        typealias Member = (source: GroupInput, text: SubtitleFingerprint)
        var members: [Member] = []
        for source in values {
            if Task.isCancelled { return nil }
            members.append((source, source.fingerprint ?? SubtitleFingerprint(cues: source.cues)))
        }
        var representatives: [Int: Member] = [:]
        var groupOrder: [Int] = []
        var occupied = imageGroups
        for member in members {
            guard let group = member.source.previous, representatives[group] == nil else { continue }
            // A source moved into a group is compared with its existing representative.
            representatives[group] = members.first { $0.source.id == previous[group] && $0.source.previous == group }
                ?? member
            groupOrder.append(group)
            occupied.insert(group)
        }

        var results: [GroupResult] = []
        for member in members {
            if Task.isCancelled { return nil }
            let source = member.source
            let group = source.previous
            if !source.needsGroup {
                results.append(GroupResult(id: source.id, group: group, match: nil))
                continue
            }
            let best = groupOrder.compactMap { group in representatives[group].map { (group, groupMatch(member, $0)) } }
                .max { $0.1.score < $1.1.score }
            if let (group, match) = best, match.score >= Double(groupThreshold) / 100 {
                results.append(GroupResult(id: source.id, group: group, match: match))
                continue
            }
            let free = group.flatMap { occupied.contains($0) ? nil : $0 }
                ?? groupRange.first { !occupied.contains($0) }
            if let free {
                representatives[free] = member
                groupOrder.append(free)
                occupied.insert(free)
            }
            results.append(GroupResult(id: source.id, group: free, match: nil))
        }
        // A newly imported Target has no group until assignment is complete.
        var display = representatives
        for (result, member) in zip(results, members) {
            guard let group = result.group, result.id == active || references[group] == result.id else { continue }
            if display[group]?.source.id != active { display[group] = member }
        }
        for i in results.indices {
            if Task.isCancelled { return nil }
            guard let group = results[i].group, let ref = display[group] else { continue }
            if ref.source.id == results[i].id { results[i].match = nil }
            else if results[i].match?.reference != ref.source.url { results[i].match = groupMatch(members[i], ref) }
        }
        return (results, representatives.mapValues { $0.source.id }, display.mapValues { $0.source.id },
                Dictionary(uniqueKeysWithValues: members.map { ($0.source.id, $0.text) }))

        func groupMatch(_ source: Member, _ reference: Member) -> SubtitleSource.GroupMatch {
            SubtitleSource.GroupMatch(reference: reference.source.url, score: source.text.similarity(to: reference.text),
                                      sameText: source.text.text == reference.text.text)
        }
    }
    func setGroup(_ group: Int?, source: SubtitleSource) {
        guard group.map(Self.groupRange.contains) ?? source.isTopSubs, source.isReady, source.group != group,
              sources.contains(where: { $0 === source }) else { return }
        pendingGroups.remove(source.id)
        invalidateGroupMatches(for: source)
        if let old = source.group { forgetGroupTarget(source.id, in: old) }
        source.group = group
        updateGroups()
    }
    static func groupName(_ group: Int) -> String {
        String(UnicodeScalar(65 + group)!)
    }
    func setAnchor(_ cue: SRTCue?, source: SubtitleSource) { anchors[source.id] = cue?.id }
    var canAlign: Bool { targetID.flatMap { anchors[$0] } != nil && reference.flatMap { anchors[$0.id] } != nil }
    func alignAnchors(_ alignment: Side = .reference) {
        guard let source = target, let other = reference,
            let a = source.cues.first(where: { $0.id == anchors[source.id] }), let b = other.cues.first(where: { $0.id == anchors[other.id] }) else { return }
        do {
            let target = try SRTDocument.frameRate(targetFPS)
            let first = Double(a.start) * (try SRTDocument.frameRate(source.fps)) / target
            let second = Double(b.start) * (try SRTDocument.frameRate(other.fps)) / target
            let result: Double
            switch alignment {
            case .reference: result = max(0, first.rounded() + Double(try Self.parseShift(source.shift))) - second.rounded()
            case .target: result = max(0, second.rounded() + Double(try Self.parseShift(offset(for: other)))) - first.rounded()
            }
            guard let value = Int64(exactly: result) else { throw DoviRemuxerError(localized("Subtitle time is out of range.")) }
            switch alignment {
            case .reference: setOffset(String(value), for: other)
            case .target: setShift(String(value), for: source, keepingOffsetFor: other.id)
            }
        } catch { self.error = error.localizedDescription }
    }
    func clearScrollCue(on side: Side) {
        if side == .reference { referenceScrollCue = nil }
        else { targetScrollCue = nil }
    }

    @discardableResult func navigate(_ direction: Int, tag: Tag, from side: Side) -> Bool {
        let isReference = side == .reference
        guard let source = isReference ? reference : target, source.isImages == (tag == .image) else { return false }
        let timing = timingCues(on: side)
        let cues = timing.cues
        let visibleCues = isReference ? visibleReferenceCues : visibleTargetCues
        let lastRequest = isReference ? referenceScrollCue : targetScrollCue
        // A second click can arrive before SwiftUI reports the updated viewport.
        let current = lastRequest.flatMap { timing.indicesByID[$0] } ?? timing.firstVisibleIndex(in: visibleCues)
        func matches(_ index: Int) -> Bool { tag.matches(cues[index]) }
        let target: Int?
        if direction > 0 {
            let start = (current ?? -1) + 1
            target = (start..<cues.count).first(where: matches) ?? (0..<start).first(where: matches)
        } else {
            let end = current ?? cues.count
            target = (0..<end).last(where: matches) ?? (end..<cues.count).last(where: matches)
        }
        guard let target else { return false }
        let cue = cues[target]
        let otherCues = timingCues(on: isReference ? .target : .reference).cues
        let following = otherCues.firstIndex(where: { $0.end >= cue.start }) ?? otherCues.indices.last
        let otherCue = following.map { otherCues[max(0, $0 - 1)].id }
        targetScrollCue = isReference ? otherCue : cue.id
        referenceScrollCue = isReference ? cue.id : otherCue
        return true
    }
    nonisolated private static func parseShift(_ value: String) throws -> Int64 {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard let shift = Int64(value.isEmpty ? "0" : value) else { throw DoviRemuxerError(localized("Enter a whole-number shift in milliseconds.")) }
        return shift
    }
    func export(_ source: SubtitleSource) {
        guard !source.loading else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")!]
        // The save panel appends the extension for its selected type.
        panel.nameFieldStringValue = Subtitles.editedFilenameStem(for: source.url)
        panel.directoryURL = source.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try export(source, to: url, replacingExisting: true); error = nil; status = localized("Saved \(url.lastPathComponent)") }
        catch { self.error = error.localizedDescription }
    }
    func export(_ source: SubtitleSource, to url: URL, replacingExisting: Bool = false) throws {
        guard !source.loading else { throw DoviRemuxerError(localized("Wait for subtitle reading to finish.")) }
        guard let document = source.document else { throw DoviRemuxerError(localized("Choose an SRT source to export.")) }
        let destination = url.resolvingSymlinksInPath()
        let identity = (try? FileStamp(destination))?.identity
        let replacesSource = inputs.contains { input in
            input.resolvingSymlinksInPath() == destination || (identity != nil && (try? FileStamp(input))?.identity == identity)
        }
        guard !replacesSource else { throw DoviRemuxerError(localized("Export must not replace a source file.")) }
        let shift = try Self.parseShift(source.shift)
        let prepared = try document.prepared(inputFPS: SRTDocument.frameRate(source.fps), targetFPS: SRTDocument.frameRate(targetFPS), shift: shift, normalization: normalization)
        guard !prepared.cues.isEmpty else { throw DoviRemuxerError(localized("No subtitles to export after applying the shift and edits.")) }
        let output = Data(prepared.srt.utf8)
        if replacingExisting {
            try output.write(to: url, options: .atomic)
            source.markSaved()
            return
        }
        // Publish only a complete file; the sibling move also refuses an existing destination.
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: staging) }
        try output.write(to: staging, options: .withoutOverwriting)
        try FileManager.default.moveItem(at: staging, to: url)
        source.markSaved()
    }
}
