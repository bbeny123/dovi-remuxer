import SwiftUI
import DoviRemuxerCore

struct SubtitleTimingView: View {
    @Bindable var model: SubtitleModel
    let appearance: DiffAppearance
    private let targetAnchor: SubtitleScrollAnchor<Int>
    private let referenceAnchor: SubtitleScrollAnchor<Int>
    @State private var targetPosition: ScrollPosition
    @State private var referencePosition: ScrollPosition

    init(model: SubtitleModel, appearance: DiffAppearance) {
        self.model = model; self.appearance = appearance
        targetAnchor = model.targetTimingScroll
        referenceAnchor = model.referenceTimingScroll
        _targetPosition = State(initialValue: targetAnchor.position)
        _referencePosition = State(initialValue: referenceAnchor.position)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if let source = model.target { column(source, cues: model.left, side: .target) }
            if let source = model.reference { column(source, cues: model.right, side: .reference) }
        }.onDisappear {
            model.visibleTargetCues.removeAll()
            model.visibleReferenceCues.removeAll()
            if model.target?.isImages == true { model.clearScrollCue(on: .target) }
            if model.reference?.isImages == true { model.clearScrollCue(on: .reference) }
        }
    }
    private func column(_ source: SubtitleSource, cues: [SRTCue], side: SubtitleModel.Side) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                if side == .target || model.target == nil {
                    ActivityIndicator(active: model.busy || model.anyLoading)
                }
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    if source.isImages {
                        tagControls(.image, cues: cues, side: side)
                    } else {
                        tagControls(.italics, cues: cues, side: side)
                        Text("·").foregroundStyle(.tertiary)
                        tagControls(.top, cues: cues, side: side)
                    }
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                .fixedSize()
            }.frame(height: 28)
            panel(source, cues: cues, side: side)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func tagControls(_ tag: SubtitleModel.Tag, cues: [SRTCue], side: SubtitleModel.Side) -> some View {
        HStack(spacing: 4) {
            Text(tag.title).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            tagButton(forward: false, tag: tag, side: side)
            tagButton(forward: true, tag: tag, side: side)
        }.disabled(!cues.contains(where: tag.matches))
    }

    private func tagButton(forward: Bool, tag: SubtitleModel.Tag, side: SubtitleModel.Side) -> some View {
        let title = forward ? localized("Next \(tag.title) in \(side.title)") : localized("Previous \(tag.title) in \(side.title)")
        return Button {
            model.navigate(forward ? 1 : -1, tag: tag, from: side)
        } label: {
            Label(title, systemImage: forward ? "arrow.down" : "arrow.up")
                .labelStyle(.iconOnly).frame(width: 18, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).iconHover().help(title)
    }

    private func panel(_ source: SubtitleSource, cues: [SRTCue], side: SubtitleModel.Side) -> some View {
        let reference = side == .reference
        let position = reference ? $referencePosition : $targetPosition
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(source.url.lastPathComponent).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if model.reference != nil, model.target != nil { SubtitleAlignmentButton(model: model, side: side) }
                if !source.isImages { SubtitleCopyButton(title: side.copyTitle) { cues } }
            }.padding(.horizontal, 10).frame(height: 38)
            Divider()
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(cues) { cue in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(cue.id + 1, format: .number.grouping(.never))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    .fixedSize()
                                SubtitleTimestampButton(model: model, source: source, cue: cue)
                                    .lineLimit(1).minimumScaleFactor(0.75)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if !reference, let textCue = source.textCue(id: cue.id) {
                                    HStack(spacing: 2) {
                                        cueTagButton("<i>", title: localized("Toggle italics in cue \(cue.id + 1)"),
                                                     active: SubtitleNormalization.isFullyItalic(textCue.text)) {
                                            source.toggleItalics(cueID: cue.id)
                                        }
                                        cueTagButton("an8", title: localized("Toggle top placement in cue \(cue.id + 1)"),
                                                     active: textCue.hasTopPlacement) {
                                            source.toggleTopPlacement(cueID: cue.id)
                                        }
                                    }.fixedSize()
                                }
                            }.padding(.leading, 8).padding(.trailing, 6).padding(.top, 8)
                            if source.isImages { SubtitleImagePreview(url: source.url.appendingPathComponent(cue.text)).padding(8) }
                            else {
                                SubtitleCueEditor(source: source, cueID: cue.id, normalization: model.normalization, appearance: appearance)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                        .id(cue.id)
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 8).padding(.leading, 8).padding(.trailing, 4)
            }
            .scrollPosition(position)
            .onScrollPhaseChange { _, phase in
                if source.isImages && phase == .interacting { model.clearScrollCue(on: side) }
            }
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { visible in
                if let first = visible.first { (reference ? referenceAnchor : targetAnchor).id = first }
                if reference { model.visibleReferenceCues = Set(visible) }
                else { model.visibleTargetCues = Set(visible) }
            }
            .onChange(of: model.scrollRequest) { _, _ in
                if let id = reference ? model.referenceScrollCue : model.targetScrollCue {
                    position.wrappedValue.scrollTo(id: id, anchor: .top)
                }
            }
        }.id(source.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.65)).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func cueTagButton(_ label: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(.caption, design: .monospaced))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 26, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(active ? localized("Enabled") : localized("Disabled"))
        .help(title)
    }
}

struct SubtitleAlignmentButton: View {
    let model: SubtitleModel
    let side: SubtitleModel.Side

    var body: some View {
        let isTarget = side == .target
        let title = isTarget ? localized("Align target") : localized("Align reference")
        let help = isTarget
            ? localized("Move Target to match Reference. Changes the preview and the exported SRT.")
            : localized("Move Reference to match Target in the preview for this pair.")
        Button { model.alignAnchors(side) } label: {
            Label(title, systemImage: isTarget ? "arrow.right.to.line" : "arrow.left.to.line")
                .labelStyle(.iconOnly).frame(width: 18, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover().disabled(!model.canAlign)
        .accessibilityLabel(title)
        .help(model.canAlign ? help : localized("Select a timestamp in each column to align."))
    }
}

struct SubtitleCopyButton: View {
    let title: String
    let cues: () -> [SRTCue]

    var body: some View {
        Button {
            let text = cues().map(\.text).joined(separator: "\n\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Label(title, systemImage: "doc.on.doc").labelStyle(.iconOnly)
        }.buttonStyle(.plain).iconHover().help(title)
    }
}

struct SubtitleTimestampButton: View {
    @Bindable var model: SubtitleModel
    let source: SubtitleSource
    let cue: SRTCue
    var body: some View {
        let selected = model.anchors[source.id] == cue.id
        Button { model.setAnchor(selected ? nil : cue, source: source) } label: {
            Text(source.isImages ? SRTDocument.timestamp(cue.start) : cue.timeLabel)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
        }.font(.system(size: 11, design: .monospaced)).buttonStyle(.plain)
            .accessibilityLabel(localized("Select timestamp: \(source.url.lastPathComponent) · \(cue.timeLabel)"))
            .accessibilityValue(selected ? localized("Selected") : localized("Not selected"))
            .help(selected ? localized("Deselect this synchronization anchor") : localized("Select this timestamp as a synchronization anchor"))
    }
}

struct SubtitleImagePreview: View {
    let url: URL
    @State private var image: NSImage?
    @State private var failure = false
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 220) }
            else if failure { Label(localized("Cannot load image"), systemImage: "exclamationmark.triangle").frame(height: 60) }
            else { DelayedActivity(active: true) { visible in if visible { ProgressView() } else { Color.clear } }.frame(height: 60) }
        }
        .task(id: url) {
            let data = await readImage(url)
            guard !Task.isCancelled else { return }
            image = data.flatMap(NSImage.init(data:)); failure = image == nil
        }
    }
    @concurrent private func readImage(_ url: URL) async -> Data? { try? Data(contentsOf: url) }
}
