import AppKit
import Observation
import DoviRemuxerCore

@MainActor @Observable final class SubtitleSource: Identifiable {
    enum Edit { case timing, text }
    struct GroupMatch: Equatable, Sendable {
        let reference: URL
        let score: Double
        let sameText: Bool

        var percentage: Int { sameText ? 100 : min(99, Int((score * 100).rounded())) }
    }

    let id = UUID()
    let url: URL
    var fps = "23.976" { didSet { if oldValue != fps { onEdit?(.timing) } } }
    var usesCustomFPS = false
    private(set) var shift = ""
    @ObservationIgnored private(set) var lastValidShift: Int64 = 0
    var encoding = SubtitleEncoding.auto
    private(set) var detectedEncoding: SubtitleEncoding?
    private(set) var document: SRTDocument?
    private(set) var images: TopsubsIndex?
    private(set) var loading = true
    private(set) var failure: String?
    var group: Int?
    var groupMatch: GroupMatch?
    private var changedCues: Set<Int> = []
    @ObservationIgnored private var originalText: [Int: String] = [:]
    @ObservationIgnored private var savedDocument: SRTDocument?
    /// Undo without a focused editor starts here.
    private(set) static weak var lastEdited: SubtitleSource?
    @ObservationIgnored let undoManager = UndoManager()
    @ObservationIgnored var onEdit: ((Edit) -> Void)?
    @ObservationIgnored private(set) var data: Data?
    @ObservationIgnored private(set) var stamp: FileStamp?
    @ObservationIgnored private var previousEncoding: SubtitleEncoding?

    init(_ url: URL, textFPS: String = "23.976") {
        self.url = url
        if !url.hasDirectoryPath { fps = textFPS }
    }
    var isTopSubs: Bool { url.hasDirectoryPath }
    var isImages: Bool { images != nil }
    var cues: [SRTCue] { document?.cues ?? images?.images.map { SRTCue(id: $0.id, start: $0.milliseconds, end: $0.milliseconds + 1, text: $0.file) } ?? [] }
    var modified: Bool { !changedCues.isEmpty }
    var hasUnsavedEdits: Bool { modified && document != savedDocument }
    func markSaved() { savedDocument = document }
    var originalsOfEditedCues: [Int: String] {
        Dictionary(uniqueKeysWithValues: changedCues.compactMap { id in originalText[id].map { (id, $0) } })
    }
    var isReady: Bool { !loading && (document != nil || images != nil) }
    func textCue(id: Int) -> SRTCue? { document?.cues.first { $0.id == id } }
    func recordShift(_ text: String, milliseconds: Int64?) {
        shift = text
        if let milliseconds { lastValidShift = milliseconds }
    }
    func beginLoading(encoding: SubtitleEncoding? = nil) {
        if !loading { previousEncoding = self.encoding }
        if let encoding { self.encoding = encoding }
        loading = true; failure = nil
    }
    func loaded(data: Data?, document: SRTDocument?, images: TopsubsIndex?, encoding: SubtitleEncoding?, stamp: FileStamp? = nil) {
        self.data = data; self.stamp = stamp; self.document = document; self.images = images; detectedEncoding = encoding
        loading = false; failure = nil; previousEncoding = nil
        changedCues = []
        originalText = Dictionary(uniqueKeysWithValues: (document?.cues ?? []).map { ($0.id, $0.text) })
        undoManager.removeAllActions()
    }
    func failed(_ message: String) {
        loading = false; failure = message
        if let previousEncoding { encoding = previousEncoding }
        previousEncoding = nil
    }
    func setText(_ text: String, cueID: Int) {
        guard !loading, let index = document?.cues.firstIndex(where: { $0.id == cueID }), let old = document?.cues[index].text, old != text else { return }
        undoManager.registerUndo(withTarget: self) { source in source.setText(old, cueID: cueID) }
        undoManager.setActionName(localized("Edit subtitle"))
        document?.cues[index].text = text
        Self.lastEdited = self
        if text == originalText[cueID] { changedCues.remove(cueID) } else { changedCues.insert(cueID) }
        onEdit?(.text)
    }
    func toggleTopPlacement(cueID: Int) {
        guard !loading, let cue = textCue(id: cueID) else { return }
        let remove = cue.hasTopPlacement
        let pattern = remove ? #"\{[\\/]an8\}"# : #"\{[\\/]an[1-9]\}"#
        let text = cue.text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        setText(remove ? text : "{\\an8}" + text, cueID: cueID)
        undoManager.setActionName(remove ? localized("Remove top placement") : localized("Add top placement"))
    }

    func toggleItalics(cueID: Int) {
        guard !loading, let cue = textCue(id: cueID) else { return }
        let enabled = !SubtitleNormalization.isFullyItalic(cue.text)
        let text = SubtitleNormalization.settingItalics(enabled, in: cue.text)
        guard text != cue.text else { return }
        setText(text, cueID: cueID)
        undoManager.setActionName(enabled ? localized("Add italics") : localized("Remove italics"))
    }
}
