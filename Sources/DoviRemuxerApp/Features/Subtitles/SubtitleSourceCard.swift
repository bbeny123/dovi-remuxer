import SwiftUI
import DoviRemuxerCore

struct SubtitleSourceCard: View {
    @Bindable var source: SubtitleSource
    @Bindable var model: SubtitleModel
    var dropInputs: (([URL], Bool) -> Bool)?
    var targetSlot: Bool? = nil
    private let encodingWidth: CGFloat = 48
    private var target: Bool { source.id == model.targetID }
    private var groupColor: Color {
        guard let group = source.group else { return .secondary }
        let colors: [Color] = [.teal, .orange, .purple, .mint, .pink, .indigo]
        return colors[group % colors.count]
    }
    private var title: String {
        if ["srt", "txt", "topsubs"].contains(source.url.pathExtension.lowercased()) {
            return source.url.deletingPathExtension().lastPathComponent
        }
        return source.url.lastPathComponent
    }

    var body: some View {
        let selected = source.id == model.selectedID
        let select = { model.select(source) }
        VStack(spacing: 5) {
            HStack(spacing: 7) {
                if targetSlot == nil {
                    Button { model.setTarget(source) } label: {
                        Image(systemName: target ? "largecircle.fill.circle" : "circle")
                            .frame(width: 16, height: 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(target ? Color.accentColor : .secondary)
                    .disabled(source.document == nil || source.loading)
                    .accessibilityLabel(localized("Target \(source.url.lastPathComponent)"))
                    .accessibilityValue(target ? localized("Selected") : localized("Not selected"))
                    .help(localized("Use on the left as the target for editing and export"))
                }
                groupMenu
                SourceSelectionButton(selected: selected, select: select) {
                    HStack(spacing: 5) {
                        Text(title).font(.callout.weight(.semibold)).lineLimit(targetSlot == nil ? 2 : 1).truncationMode(.middle).multilineTextAlignment(.leading)
                        if source.modified {
                            Circle().fill(Color.secondary).frame(width: 5, height: 5)
                                .help(localized("Edited in this session"))
                                .accessibilityLabel(localized("Edited in this session"))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 3) {
                    if source.loading { ActivityIndicator(active: true) }
                    if let failure = source.failure {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .fastHelp(failure).accessibilityLabel(failure)
                    }
                    if !source.loading, source.group != nil, source.document != nil {
                        similaritySlot.padding(.horizontal, 2)
                    }
                    RemoveSourceButton(url: source.url, color: .secondary, yOffset: -1) { model.remove(source) }
                }.fixedSize()
            }
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    if target || model.target != nil {
                        shiftField
                        Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    SubtitleFPSField(title: localized("FPS"), value: $source.fps, custom: $source.usesCustomFPS,
                                     fieldLabel: localized("Input FPS"))
                }
                .fixedSize()
                Spacer(minLength: 4)
                encoding
            }.font(.callout).frame(height: 26).contentShape(Rectangle()).onTapGesture { }
        }
        .padding(.horizontal, targetSlot == nil ? 10 : 12).padding(.vertical, targetSlot == nil ? 8 : 7)
        .frame(maxWidth: .infinity, minHeight: targetSlot == nil ? nil : AnalysisSourceField.standardHeight, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if source.group != nil {
                RoundedRectangle(cornerRadius: 2).fill(groupColor.opacity(0.65)).frame(width: 3).padding(.vertical, 9)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in dropInputs?(urls, targetSlot ?? target) ?? false }
        .contentShape(Rectangle()).onTapGesture(perform: select).help(source.url.path)
    }

    private var groupMenu: some View {
        let groups = model.existingGroups
        let name = source.group.map(SubtitleModel.groupName) ?? "–"
        let canUngroup = source.isTopSubs && source.group != nil
        let free = SubtitleModel.groupRange.first(where: { !groups.contains($0) })
        return Menu {
            ForEach(groups, id: \.self) { group in
                Button { model.setGroup(group, source: source) } label: {
                    if source.group == group { Label(SubtitleModel.groupName(group), systemImage: "checkmark") }
                    else { Text(SubtitleModel.groupName(group)) }
                }
            }
            if !groups.isEmpty && (canUngroup || free != nil) { Divider() }
            if canUngroup { Button(localized("Ungroup")) { model.setGroup(nil, source: source) } }
            if let free {
                Button(SubtitleModel.groupName(free)) { model.setGroup(free, source: source) }
            }
        } label: {
            Text(name).font(.caption.weight(.bold)).frame(width: 23, height: 17)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 23, height: 17)
        .iconHover(groupColor)
        .background(groupColor.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
        .disabled(!source.isReady)
        .accessibilityLabel(localized("Group \(name)"))
        .help(source.isTopSubs ? localized("Assign this TopSubs source to a group manually.")
              : localized("Text group; grouping ignores timing and formatting tags."))
    }

    private var similaritySlot: some View {
        Text("100%").hidden()
            .overlay {
                DelayedActivity(active: model.isUpdatingMatch(for: source)) { visible in
                    if visible { ProgressView().controlSize(.small) }
                    else if let match = source.groupMatch { similarity(match) }
                }
            }
            .font(.caption.weight(.medium)).monospacedDigit().fixedSize()
    }

    private func similarity(_ match: SubtitleSource.GroupMatch) -> some View {
        let reference = match.reference.lastPathComponent
        let percentage = match.percentage
        let color: Color = match.sameText ? .green : percentage >= SubtitleModel.groupThreshold ? .yellow : .red.opacity(0.85)
        return Text("\(percentage)%")
            .foregroundStyle(color)
            .help(match.sameText ? localized("100% text match with \(reference), ignoring timing and formatting tags.")
                  : localized("\(percentage)% similar to \(reference), ignoring timing and formatting tags."))
    }

    private var shiftField: some View {
        HStack(spacing: 4) {
            Text(target ? localized("Shift") : localized("Offset")).foregroundStyle(.secondary)
                .fixedSize().frame(width: 36, alignment: .leading)
            Group {
                if target {
                    AnalysisTextField("0 ms", text: Binding(get: { source.shift }, set: { model.setShift($0, for: source) }))
                        .accessibilityLabel(localized("Target shift"))
                        .help(model.offsetsFollowShift
                              ? localized("Milliseconds. Moves the target in the preview and exported SRT. Saved reference offsets follow.")
                              : localized("Milliseconds. Moves the target in the preview and exported SRT; the reference stays unchanged."))
                } else {
                    TextField("0 ms", text: Binding(get: { model.offset(for: source) }, set: { model.setOffset($0, for: source) }))
                        .accessibilityLabel(localized("Reference offset"))
                        .help(localized("Milliseconds. Moves only this reference preview; remembered for this target–reference pair."))
                }
            }.monospacedDigit().frame(width: 62)
        }.fixedSize()
    }

    @ViewBuilder private var encoding: some View {
        if source.isTopSubs {
            Text("PGS").foregroundStyle(Color.cyan.opacity(0.8)).frame(width: encodingWidth, alignment: .trailing)
        } else {
            let displayed = source.detectedEncoding ?? source.encoding
            Menu {
                ForEach(SubtitleEncoding.allCases, id: \.self) { mode in
                    Button { model.reloadEncoding(source, encoding: mode) } label: {
                        if source.encoding == mode { Label(mode.title, systemImage: "checkmark") }
                        else { Text(mode.title) }
                    }
                }
            } label: {
                Text(shortName(displayed)).lineLimit(1).fixedSize()
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: encodingWidth, alignment: .trailing)
            .iconHover(.secondary.opacity(0.85))
            .disabled(source.modified || source.loading)
            .accessibilityLabel(localized("Encoding")).accessibilityValue(displayed.title)
            .help(source.encoding == .auto && displayed != .auto ? localized("Detected encoding: \(displayed.title)")
                  : displayed.title)
        }
    }

    private func shortName(_ encoding: SubtitleEncoding) -> String {
        switch encoding {
        case .auto, .utf8: encoding.title
        case .utf16LE: "U16LE"
        case .utf16BE: "U16BE"
        case .utf32LE: "U32LE"
        case .utf32BE: "U32BE"
        case .windows1250: "CP1250"
        case .windows1251: "CP1251"
        case .windows1252: "CP1252"
        case .latin2: "Latin2"
        case .macRoman: "Mac"
        }
    }
}
