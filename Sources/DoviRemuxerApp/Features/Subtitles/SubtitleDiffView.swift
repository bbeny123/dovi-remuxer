import SwiftUI
import DoviRemuxerCore

struct SubtitleDiffView<Leading: View>: View {
    @Bindable var model: SubtitleModel
    let difference: SubtitleDifference
    @Bindable var preferences: TextDisplayPreferences
    let appearance: DiffAppearance
    @ViewBuilder let leading: () -> Leading
    @State private var visible = Set<String>()
    @State private var position: ScrollPosition
    private let verticalAnchor: SubtitleScrollAnchor<String>
    @State private var leftScroll = SubtitleHorizontalPosition()
    @State private var rightScroll = SubtitleHorizontalPosition()
    @State private var needsVerticalScroll = false
    @State private var editedCue: EditedCue?
    private var paired: Bool { model.reference != nil || difference.comparesOriginal }
    private var rightSource: SubtitleSource? { difference.comparesOriginal ? model.target : model.reference }
    private var rows: [SubtitleDifference.Row] {
        guard preferences.onlyDifferences && paired else { return difference.rows }
        return difference.rows.filter { $0.different || isEdited($0) }
    }
    // Text can match again halfway through an edit. Filtering the row out then would remove the editor in use.
    private func isEdited(_ row: SubtitleDifference.Row) -> Bool {
        guard let editedCue else { return false }
        return editedCue == EditedCue(source: model.target?.id, id: row.left?.id)
            || !difference.comparesOriginal && editedCue == EditedCue(source: model.reference?.id, id: row.right?.id)
    }

    init(model: SubtitleModel, difference: SubtitleDifference, preferences: TextDisplayPreferences, appearance: DiffAppearance,
         @ViewBuilder leading: @escaping () -> Leading) {
        self.model = model; self.difference = difference; self.preferences = preferences; self.appearance = appearance; self.leading = leading
        verticalAnchor = model.comparisonScroll
        _position = State(initialValue: verticalAnchor.position)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                leading()
                Spacer(minLength: 8)
                ActivityIndicator(active: model.busy || model.anyLoading)
                if paired {
                    TextComparisonToolbar(preferences: preferences, added: difference.added, removed: difference.removed,
                                          hideEdits: difference.comparesOriginal ? { model.setShowEdits(false) } : nil) {
                        navigate($0 ? 1 : -1)
                    }
                } else if model.target != nil {
                    ShowEditsButton(active: false) { model.setShowEdits(true) }
                        .disabled(!model.canShowEdits).textToolbarStyle()
                }
            }.frame(height: 28)
            panel
        }
    }

    private var panel: some View {
        GeometryReader { geometry in
            let displayed = rows
            let width = paired ? max(0, (geometry.size.width - 1) / 2) : geometry.size.width
            let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            // A legacy scroller adds to the document width. Make room without moving the header or split.
            let inset = needsVerticalScroll ? scrollerWidth : 0
            let leftViewport = paired ? width : max(0, width - inset)
            let rightViewport = max(0, width - inset)
            let leftWidth = contentWidth(leftViewport, position: leftScroll, cues: { displayed.compactMap(\.left) })
            let rightWidth = paired ? contentWidth(rightViewport, position: rightScroll, cues: { displayed.compactMap(\.right) }) : rightViewport
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    title(model.target, alignment: .target).frame(width: width)
                    if paired {
                        Color.clear.frame(width: 1)
                        title(rightSource, alignment: .reference).frame(width: width)
                    }
                }.frame(height: 38)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(displayed) { row in
                            HStack(alignment: .top, spacing: 0) {
                                cell(row.left, source: model.target, changes: row.leftChanges, different: row.different, right: false,
                                     width: leftViewport, textWidth: leftWidth, scroll: leftScroll)
                                if paired {
                                    Divider().frame(width: 1)
                                    cell(row.right, source: rightSource, changes: row.rightChanges, different: row.different, right: true,
                                         width: rightViewport, textWidth: rightWidth, scroll: rightScroll)
                                }
                            }.id(row.id)
                            Divider().opacity(0.35)
                        }
                    }.scrollTargetLayout().frame(width: max(0, geometry.size.width - inset))
                }
                .defaultScrollAnchor(.topLeading, for: .alignment)
                .scrollPosition($position)
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                    visible = Set(ids)
                    if let first = ids.first { verticalAnchor.id = first }
                }
                .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height > $0.containerSize.height } action: { _, overflows in
                    needsVerticalScroll = overflows
                }
                .frame(width: geometry.size.width, alignment: .leading)
                if leftWidth > leftViewport || rightWidth > rightViewport {
                    HStack(spacing: 0) {
                        scrollBar(leftScroll, width: leftViewport, textWidth: leftWidth, name: model.target?.url.lastPathComponent,
                                  panelHeight: geometry.size.height - 39)
                        if paired {
                            Color.clear.frame(width: 1)
                            scrollBar(rightScroll, width: rightViewport, textWidth: rightWidth,
                                      name: difference.comparesOriginal ? localized("Original") : rightSource?.url.lastPathComponent,
                                      panelHeight: geometry.size.height - 39)
                        }
                    }.frame(height: scrollerWidth).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .onChange(of: leftWidth - leftViewport) { _, range in leftScroll.offset = min(leftScroll.offset, range) }
            .onChange(of: rightWidth - rightViewport) { _, range in rightScroll.offset = min(rightScroll.offset, range) }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.65)).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func scrollBar(_ scroll: SubtitleHorizontalPosition, width: CGFloat, textWidth: CGFloat,
                                         name: String?, panelHeight: CGFloat) -> some View {
        Group {
            if textWidth > width {
                SubtitleHorizontalScroll(position: scroll, textWidth: textWidth, panelHeight: panelHeight, name: name)
            } else {
                Color.clear
            }
        }.frame(width: width)
    }
    private func title(_ source: SubtitleSource?, alignment: SubtitleModel.Side) -> some View {
        HStack(spacing: 8) {
            Text(difference.comparesOriginal && alignment == .reference ? localized("Original") : source?.url.lastPathComponent ?? "")
                .font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if model.reference != nil { SubtitleAlignmentButton(model: model, side: alignment) }
            else if !paired { TextWrapButton(wraps: $preferences.wraps) }
            SubtitleCopyButton(title: difference.comparesOriginal && alignment == .reference ? localized("Copy original text") : alignment.copyTitle) {
                alignment == .target ? model.left : model.right
            }
        }.padding(.horizontal, 10).frame(maxWidth: .infinity)
    }
    private func cell(_ cue: SRTCue?, source: SubtitleSource?, changes: [NSRange], different: Bool, right: Bool,
                      width: CGFloat, textWidth: CGFloat, scroll: SubtitleHorizontalPosition) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let cue, let source {
                HStack {
                    Text("\(cue.id + 1)").foregroundStyle(.tertiary)
                    if difference.comparesOriginal { Text(cue.timeLabel).foregroundStyle(.secondary) }
                    else { SubtitleTimestampButton(model: model, source: source, cue: cue) }
                    Spacer(minLength: 0)
                }.font(.system(size: 10, design: .monospaced)).padding(.horizontal, 8).padding(.top, 5)
                if source.isImages {
                    SubtitleImagePreview(url: source.url.appendingPathComponent(cue.text))
                } else {
                    SubtitleCueEditor(source: source, cueID: cue.id, normalization: model.normalization,
                        original: difference.comparesOriginal && right ? cue : nil, changes: changes,
                        different: different, right: difference.comparesOriginal ? !right : right, wraps: preferences.wraps, appearance: appearance,
                        onHorizontalCaret: preferences.wraps ? nil : { scroll.revealCaret($0, viewport: width) },
                        onEditing: { editedCue = $0 ? EditedCue(source: source.id, id: cue.id) : nil })
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(SubtitleHorizontalClip(position: scroll, width: width, textWidth: textWidth))
                }
            } else { Color.clear.frame(height: 40) }
        }.frame(width: width, alignment: .topLeading)
    }
    private func contentWidth(_ available: CGFloat, position: SubtitleHorizontalPosition, cues: () -> [SRTCue]) -> CGFloat {
        guard !preferences.wraps else { return available }
        let text = cues().map(\.text).joined(separator: "\n")
        return max(available, position.measure(text, fontSize: CGFloat(appearance.fontSize)), position.editingWidth)
    }
    private func navigate(_ direction: Int) {
        var starts: [String] = [], previousDifferent = false
        for row in difference.rows {
            if row.different && (appearance.jumpByLine || !previousDifferent) { starts.append(row.id) }
            previousDifferent = row.different
        }
        guard !starts.isEmpty else { return }
        let displayed = rows
        let positions = Dictionary(uniqueKeysWithValues: displayed.enumerated().map { ($0.element.id, $0.offset) })
        let last = position.isPositionedByUser ? nil : position.viewID(type: String.self).flatMap { positions[$0] }
        let top = last ?? displayed.firstIndex { visible.contains($0.id) } ?? 0
        let indices = starts.compactMap { id in positions[id].map { (id, $0) } }
        let destination = direction > 0
            ? indices.first(where: { $0.1 > top })?.0 ?? starts.first
            : indices.last(where: { $0.1 < top })?.0 ?? starts.last
        if let destination { position.scrollTo(id: destination, anchor: .top) }
    }
}

private struct EditedCue: Equatable {
    let source: UUID?
    let id: Int?
}

@MainActor @Observable private final class SubtitleHorizontalPosition {
    var offset: CGFloat = 0
    private(set) var editingWidth: CGFloat = 0
    @ObservationIgnored
    private var text: String?
    @ObservationIgnored
    private var fontSize: CGFloat = 0
    @ObservationIgnored
    private var width: CGFloat = 0

    func revealCaret(_ caret: CGFloat?, viewport: CGFloat) {
        guard let caret else {
            if editingWidth != 0 { editingWidth = 0 }
            return
        }
        let padding: CGFloat = 8
        let right = ceil(caret) + padding
        if right > viewport, editingWidth < right { editingWidth = right }
        if right > offset + viewport {
            offset = right - viewport
        } else if caret < offset + padding {
            offset = max(0, floor(caret) - padding)
        }
    }

    func measure(_ text: String, fontSize: CGFloat) -> CGFloat {
        if self.text != text || self.fontSize != fontSize {
            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 32
            self.text = text; self.fontSize = fontSize
        }
        return width
    }
}

private struct SubtitleHorizontalClip: ViewModifier {
    let position: SubtitleHorizontalPosition
    let width: CGFloat
    let textWidth: CGFloat

    func body(content: Content) -> some View {
        content.frame(width: textWidth)
            .offset(x: -min(position.offset, textWidth - width))
            .frame(width: width, alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
    }
}

private struct SubtitleHorizontalScroll: NSViewRepresentable {
    let position: SubtitleHorizontalPosition
    let textWidth: CGFloat
    let panelHeight: CGFloat
    let name: String?

    func makeNSView(context: Context) -> Bar {
        let bar = Bar()
        bar.scrollerStyle = .legacy
        bar.drawsBackground = false
        bar.hasHorizontalScroller = true
        bar.horizontalScrollElasticity = .none
        bar.documentView = NSView()
        bar.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(bar, selector: #selector(Bar.scrolled), name: NSView.boundsDidChangeNotification, object: bar.contentView)
        bar.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak bar] event in
            let handled = MainActor.assumeIsolated {
                guard let bar, let window = bar.window, event.window === window,
                      abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return false }
                let rail = bar.convert(bar.bounds, to: nil)
                let panel = NSRect(x: rail.minX, y: rail.minY, width: rail.width, height: bar.panelHeight)
                guard panel.contains(event.locationInWindow) else { return false }
                bar.scrollWheel(with: event)
                return true
            }
            return handled ? nil : event
        }
        return bar
    }

    func updateNSView(_ bar: Bar, context: Context) {
        bar.panelHeight = panelHeight
        bar.position = position
        bar.horizontalScroller?.setAccessibilityLabel(name)
        let offset = position.offset
        bar.updating = true
        defer { bar.updating = false }
        bar.documentView?.setFrameSize(NSSize(width: textWidth, height: 0))
        let clip = bar.contentView
        if clip.bounds.minX != offset {
            clip.scroll(to: NSPoint(x: offset, y: 0))
            bar.reflectScrolledClipView(clip)
        }
    }

    static func dismantleNSView(_ bar: Bar, coordinator: Void) {
        if let monitor = bar.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Bar: NSScrollView {
        var monitor: Any?
        var position: SubtitleHorizontalPosition?
        var panelHeight: CGFloat = 0
        var updating = false

        @objc func scrolled() {
            guard !updating, let position, position.offset != contentView.bounds.minX else { return }
            position.offset = contentView.bounds.minX
        }
    }
}
