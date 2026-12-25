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
    static let trackKinds: [ExportKind] = [.mp3, .srt, .topsubs]
    var trackIDs = Set<String>() {
        didSet {
            let changed = trackIDs.symmetricDifference(oldValue)
            customKinds = customKinds.filter { changed.isDisjoint(with: tracks(for: $0).map(\.id)) }
        }
    }
    /// Manual choices kept through filter edits, even when a partly typed filter happens to match them.
    private(set) var customKinds = Set<ExportKind>()
    var tracksExpanded = false
    var initialExpansionPending = false

    func tracks(for kind: ExportKind) -> [Track] { (asset?.tracks ?? []).filter(kind.accepts) }
    func filteredTrackIDs(_ options: ExportOptions, kind: ExportKind? = nil) -> Set<String> {
        Set((asset?.tracks ?? []).filter { track in
            kind?.accepts(track) != false && options.selects(track)
        }.map(\.id))
    }
    private func matchesFilters(_ options: ExportOptions, kind: ExportKind? = nil) -> Bool {
        let selected = kind.map { trackIDs.intersection(tracks(for: $0).map(\.id)) } ?? trackIDs
        return selected == filteredTrackIDs(options, kind: kind)
    }
    func followsFilters(_ options: ExportOptions, kind: ExportKind? = nil) -> Bool {
        (kind.map { !customKinds.contains($0) } ?? customKinds.isEmpty) && matchesFilters(options, kind: kind)
    }
    mutating func updateFilters(from old: ExportOptions, to new: ExportOptions) {
        for kind in Self.trackKinds {
            if followsFilters(old, kind: kind) { applyFilters(new, kind: kind) } else { customKinds.insert(kind) }
        }
    }
    mutating func applyFilters(_ options: ExportOptions, kind: ExportKind? = nil) {
        if let kind { trackIDs.subtract(tracks(for: kind).map(\.id)) }
        else { trackIDs.removeAll() }
        trackIDs.formUnion(filteredTrackIDs(options, kind: kind))
        if let kind { customKinds.remove(kind) } else { customKinds.removeAll() }
    }
}
