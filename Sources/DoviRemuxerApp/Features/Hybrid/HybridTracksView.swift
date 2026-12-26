import SwiftUI
import DoviRemuxerCore

struct HybridTracksView: View {
    @Bindable var hybrid: HybridModel
    let session: SourceSession
    var body: some View {
        let showDonor = hybrid.showsDonorTracks
        let donorSources = hybrid.donorSources
        VStack(alignment: .leading, spacing: 12) {
            ForEach([TrackKind.audio, .subtitles], id: \.self) { kind in
                HStack {
                    Text(kind == .audio ? localized("Audio") : localized("Subtitles")).font(.subheadline.bold())
                    HybridOutputResetButton(hybrid: hybrid, section: kind == .audio ? .audio : .subtitles)
                    Spacer()
                    if kind == .subtitles {
                        SourceAddButton(sources: session.availableHistory(excluding: hybrid.tracks.map(\.source), types: ["srt"]),
                            browse: { hybrid.chooseSubtitles(session) }, choose: { _ = hybrid.addSubtitles([$0], session: session) },
                            title: localized("Add / drop SRT…"))
                            .controlSize(.small).disabled(hybrid.base == nil).steadyDisabled(!hybrid.canEditSources)
                            .help(localized("Add subtitles to Base. Donor shift does not apply to these files."))
                    }
                }.frame(minHeight: 24)
                let group = hybrid.visibleTracks(kind)
                ForEach(group) { track in
                    let donor = donorSources.contains(track.source)
                    let color: Color = donor ? .purple : .blue
                    let source = donor ? localized("Donor") : localized("Base")
                    let badgeTitle = track.isExternal ? source : donor ? localized("Donor #\(track.index)") : localized("Base #\(track.index)")
                    let description = track.isExternal ? track.source.lastPathComponent : track.displayName
                    let selectionLabel = track.isExternal ? localized("\(source) subtitle \(description)")
                        : localized("\(source) track \(track.index), \(description)")
                    let binding = Binding(get: { hybrid.tracks.first { $0.id == track.id } ?? track }, set: { updated in if let i = hybrid.tracks.firstIndex(where: { $0.id == track.id }) { hybrid.tracks[i] = updated } })
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            Toggle(selectionLabel, isOn: binding.selected).labelsHidden().fixedSize()
                            if showDonor {
                                badge(badgeTitle, color: color, width: 78).help(source)
                            } else if !track.isExternal {
                                Text("#\(track.index)").inlineFont(.caption1).foregroundStyle(.secondary)
                            }
                            if track.isExternal { badge(localized("External"), color: .teal, width: 58) }
                            Text(description)
                                .inlineFont(.body)
                                .lineLimit(1).truncationMode(.tail)
                                .help(track.isExternal ? track.source.path : description)
                            Spacer(minLength: 0)
                            Toggle(localized("Default"), isOn: binding.isDefault).fixedSize().disabled(!track.selected)
                            if kind == .subtitles { Toggle(localized("Forced"), isOn: binding.forced).fixedSize().disabled(!track.selected) }
                            Button { hybrid.moveTrack(track, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).iconHover().disabled(track.id == group.first?.id)
                                .help(localized("Move up")).accessibilityLabel(localized("Move up"))
                            Button { hybrid.moveTrack(track, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).iconHover().disabled(track.id == group.last?.id)
                                .help(localized("Move down")).accessibilityLabel(localized("Move down"))
                        }.frame(minHeight: 18)
                        if track.selected {
                            HStack { DraftTextField(localized("Track title"), text: binding.title); TrackLanguageField(track: binding).frame(width: 65) }
                        }
                    }.padding(10).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            HStack {
                Text(localized("Chapters")).font(.subheadline.bold())
                Picker(localized("Chapters"), selection: Binding(get: { hybrid.effectiveChapters }, set: { hybrid.chapterOverride = $0 })) {
                    Text(localized("None")).tag(HybridChapterSource.none)
                    if hybrid.chapterSourceAvailable(.base) || hybrid.effectiveChapters == .base {
                        Text(localized("Base")).tag(HybridChapterSource.base).disabled(!hybrid.chapterSourceAvailable(.base))
                    }
                    if hybrid.chapterSourceAvailable(.donor) || hybrid.effectiveChapters == .donor {
                        Text(localized("Donor")).tag(HybridChapterSource.donor).disabled(!hybrid.chapterSourceAvailable(.donor))
                    }
                }.labelsHidden().fixedSize()
                HybridOutputResetButton(hybrid: hybrid, section: .chapters)
                Spacer(minLength: 0)
            }.frame(minHeight: 24)
            if hybrid.asset?.attachments.isEmpty == false || showDonor && hybrid.donorAsset?.attachments.isEmpty == false {
                HStack {
                    Text(localized("Attachments")).font(.subheadline.bold())
                    HybridOutputResetButton(hybrid: hybrid, section: .attachments)
                    Spacer(minLength: 0)
                }.frame(minHeight: 24)
                attachments($hybrid.asset, donor: false)
                if showDonor { attachments($hybrid.donorAsset, donor: true) }
            }
        }.font(.body)
            .dropDestination(for: URL.self) { urls, _ in hybrid.addSubtitles(urls, session: session) }
    }
    private func badge(_ title: String, color: Color, width: CGFloat) -> some View {
        Text(title).inlineFont(.caption1, weight: .medium).monospacedDigit().foregroundStyle(color)
            .lineLimit(1).frame(width: width, height: 17)
            .background(color.opacity(0.16), in: Capsule())
    }
    @ViewBuilder private func attachments(_ asset: Binding<MediaAsset?>, donor: Bool) -> some View {
        if let media = asset.wrappedValue {
            ForEach(media.attachments) { item in
                HStack(spacing: 8) {
                    Toggle(donor ? localized("Donor attachment \(item.name)") : localized("Base attachment \(item.name)"),
                           isOn: Binding(get: { asset.wrappedValue?.attachments.first { $0.id == item.id }?.selected ?? false }, set: { value in
                        if let i = asset.wrappedValue?.attachments.firstIndex(where: { $0.id == item.id }) { asset.wrappedValue?.attachments[i].selected = value }
                    })).labelsHidden().fixedSize()
                    if hybrid.showsDonorTracks { badge(donor ? localized("Donor") : localized("Base"), color: donor ? .purple : .blue, width: 78) }
                    Text(item.name).inlineFont(.body).lineLimit(1).truncationMode(.middle).help(item.name)
                    Spacer(minLength: 0)
                }.frame(minHeight: 18)
            }
        }
    }
}

struct HybridOutputResetButton: View {
    let hybrid: HybridModel
    let section: HybridOutputSection
    var body: some View {
        if !hybrid.outputMatchesDefaults(section) {
            Button { hybrid.resetOutput(section) } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 20, height: 20)
            }.buttonStyle(.plain).iconHover()
                .help(localized("Restore defaults for \(section.title). Other sections are preserved."))
                .accessibilityLabel(localized("Restore defaults for \(section.title)"))
        }
    }
}
