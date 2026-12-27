import Foundation
import DoviRemuxerCore

enum HybridOutputSection {
    case tracks, audio, subtitles, chapters, attachments, naming, workingFiles
    static let trackSections: [Self] = [.audio, .subtitles, .chapters, .attachments]
    var title: String {
        switch self {
        case .tracks: localized("Tracks")
        case .audio: localized("Audio")
        case .subtitles: localized("Subtitles")
        case .chapters: localized("Chapters")
        case .attachments: localized("Attachments")
        case .naming: localized("Output naming")
        case .workingFiles: localized("Working files")
        }
    }
}

extension HybridModel {
    private var defaultName: (title: String, filename: String) {
        base.map { MediaName($0).output(keepYear: options.remux.keepYear) } ?? ("", "")
    }
    private func defaultGroup(_ kind: TrackKind) -> [Track] {
        let ids = Set(tracks.filter { $0.kind == kind }.map(\.id))
        return defaultTracks.filter { ids.contains($0.id) }
    }
    func outputMatchesDefaults(_ section: HybridOutputSection) -> Bool {
        switch section {
        case .tracks: HybridOutputSection.trackSections.allSatisfy { outputMatchesDefaults($0) }
        case .audio: tracks.filter { $0.kind == .audio } == defaultGroup(.audio)
        case .subtitles: tracks.filter { $0.kind == .subtitles } == defaultGroup(.subtitles)
        case .chapters: effectiveChapters == defaultChapters
        case .attachments:
            (asset?.attachments.allSatisfy { $0.selected == (defaults.attachments != .none) } ?? true)
                && (donorAsset?.attachments.allSatisfy { $0.selected == (defaults.attachments == .both) } ?? true)
        case .naming: base == nil || options.remux.title == defaultName.title && options.remux.filename == defaultName.filename + ".Hybrid"
            && createSubfolder == remuxDefaults.createSubfolder
        case .workingFiles: workingKinds.allSatisfy { options.remux.workingFiles[$0].location == remuxDefaults.workingFiles[$0].location }
        }
    }
    func resetOutput(_ section: HybridOutputSection) {
        switch section {
        case .tracks: for section in HybridOutputSection.trackSections { resetOutput(section) }
        case .audio, .subtitles:
            let kind: TrackKind = section == .audio ? .audio : .subtitles
            var group = defaultGroup(kind).makeIterator()
            tracks = tracks.map { $0.kind == kind ? group.next() ?? $0 : $0 }
        case .chapters: chapterOverride = nil
        case .attachments:
            if let asset { self.asset?.attachments = asset.attachments.map { var item = $0; item.selected = defaults.attachments != .none; return item } }
            if let donorAsset { self.donorAsset?.attachments = donorAsset.attachments.map { var item = $0; item.selected = defaults.attachments == .both; return item } }
        case .naming:
            guard base != nil else { return }
            options.remux.title = defaultName.title; options.remux.filename = defaultName.filename + ".Hybrid"
            createSubfolder = remuxDefaults.createSubfolder
        case .workingFiles:
            for kind in workingKinds { options.remux.workingFiles[kind].location = remuxDefaults.workingFiles[kind].location }
        }
    }
}
