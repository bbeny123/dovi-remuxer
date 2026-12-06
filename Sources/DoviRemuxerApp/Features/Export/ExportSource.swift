import Foundation
import DoviRemuxerCore

struct ExportSource: Identifiable {
    let url: URL
    var id: URL { url }
    var inclusion = SourceInclusion()
    @MainActor var selected: Bool {
        get { inclusion.selected }
        nonmutating set { inclusion.selected = newValue }
    }
    var asset: MediaAsset?
    var stamp: FileStamp?
    var status = InputStatus.pending
    var needsAnalysis: Bool { status != .ready || stamp != (try? FileStamp(url)) }
    var error: String?
    var trackIDs = Set<String>()
    var tracksExpanded = false
    var initialExpansionPending = false

    func tracks(for kind: ExportKind) -> [Track] { (asset?.tracks ?? []).filter(kind.accepts) }
    func filteredTrackIDs(_ options: ExportOptions, kind: ExportKind? = nil) -> Set<String> {
        Set((asset?.tracks ?? []).filter { track in
            if let kind, !kind.accepts(track) { return false }
            if ExportKind.mp3.accepts(track) { return options.audioLanguages.matches(track) }
            if ExportKind.srt.accepts(track) { return options.srtLanguages.matches(track) }
            return ExportKind.topsubs.accepts(track) && options.topsubsLanguages.matches(track)
        }.map(\.id))
    }
    func matchesFilters(_ options: ExportOptions, kind: ExportKind? = nil) -> Bool {
        let selected = kind.map { trackIDs.intersection(tracks(for: $0).map(\.id)) } ?? trackIDs
        return selected == filteredTrackIDs(options, kind: kind)
    }
    mutating func applyFilters(_ options: ExportOptions, kind: ExportKind? = nil) {
        if let kind { trackIDs.subtract(tracks(for: kind).map(\.id)) }
        else { trackIDs.removeAll() }
        trackIDs.formUnion(filteredTrackIDs(options, kind: kind))
    }
}
