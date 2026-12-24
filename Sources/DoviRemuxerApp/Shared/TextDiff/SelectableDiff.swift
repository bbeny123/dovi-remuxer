import SwiftUI
import DoviRemuxerCore

struct DiffNavigationRequest: Equatable {
    let id = UUID()
    let forward: Bool
}

struct DiffPage {
    let start: Int
    let targets: () -> [Int]
    let destination: Int?
    let jump: (Int) -> Void
}

struct SelectableDiff: NSViewRepresentable {
    let rows: [TextDifference.Row]
    let columns: Int
    let wraps: Bool
    var navigation: DiffNavigationRequest?
    var appearance = DiffAppearance()
    var page: DiffPage?
    /// Empty space below the text, so the last rows can scroll clear of a floating toolbar.
    var bottomInset: CGFloat = 0

    func makeNSView(context: Context) -> DiffColumnsView { DiffColumnsView() }
    func updateNSView(_ view: DiffColumnsView, context: Context) {
        view.update(rows: rows, columns: columns, wraps: wraps, appearance: appearance, bottomInset: bottomInset)
        view.navigate(navigation, page: page)
    }
}

// Each side has one native text selection; gutters never enter the text storage.
@MainActor final class DiffColumnsView: NSView {
    private(set) var scrollViews: [NSScrollView] = []
    private(set) var textViews: [DiffTextView] = []
    private var gutters: [DiffGutter] = []
    private var rows: [TextDifference.Row] = []
    private var targets: [Int] = []
    private var navigationRequest: DiffNavigationRequest?
    private var lastNavigation: (block: Int, offset: CGFloat)?
    private var wraps = true
    private var diffAppearance = DiffAppearance()
    private var textLayoutDirty = true
    private var widths: [CGFloat] = []
    private var contentHeight: CGFloat = 0
    private var bottomInset: CGFloat = 0
    private var synchronizing = false
    override var isFlipped: Bool { true }

    func update(rows: [TextDifference.Row], columns: Int, wraps: Bool, appearance: DiffAppearance = DiffAppearance(), bottomInset: CGFloat = 0) {
        if bottomInset != self.bottomInset { self.bottomInset = bottomInset; needsLayout = true }
        guard rows != self.rows || columns != textViews.count || wraps != self.wraps || appearance != diffAppearance else { return }
        let contentChanged = rows != self.rows || columns != textViews.count
        let appearanceChanged = appearance != diffAppearance
        let jumpChanged = appearance.jumpByLine != diffAppearance.jumpByLine
        diffAppearance = appearance
        self.rows = rows
        self.wraps = wraps
        if contentChanged || jumpChanged {
            // Original row IDs preserve block boundaries when unchanged rows are filtered out.
            targets = rows.indices.filter {
                rows[$0].different && (appearance.jumpByLine || $0 == 0 || !rows[$0 - 1].different || rows[$0 - 1].id + 1 != rows[$0].id)
            }
            lastNavigation = nil
        }
        if columns != textViews.count { rebuildColumns(columns) }
        for side in textViews.indices {
            scrollViews[side].hasHorizontalScroller = !wraps
            if contentChanged || appearanceChanged {
                let selection = textViews[side].selectedRanges
                textViews[side].setRows(rows, side: side, comparison: columns > 1, appearance: appearance)
                if !contentChanged { textViews[side].selectedRanges = selection }
            }
        }
        textLayoutDirty = true
        needsLayout = true
    }

    private func rebuildColumns(_ columns: Int) {
        for scroll in scrollViews {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            scroll.removeFromSuperview()
        }
        for gutter in gutters { gutter.removeFromSuperview() }
        scrollViews = []
        textViews = []
        gutters = []
        for side in 0..<columns {
            let text = DiffTextView(usingTextLayoutManager: false)
            text.isEditable = false
            text.isSelectable = true
            text.isRichText = false
            // Column layout owns both the document frame and the wrapping width.
            text.isVerticallyResizable = false
            text.isHorizontallyResizable = false
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 8, height: 3)
            text.textContainer!.lineFragmentPadding = 0
            text.textContainer!.widthTracksTextView = false
            text.textContainer!.heightTracksTextView = false
            text.setAccessibilityLabel(columns == 1 ? localized("Report") : localized("Text \(side == 0 ? "A" : "B")"))
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = side == columns - 1
            scroll.autohidesScrollers = true
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentView.automaticallyAdjustsContentInsets = false
            scroll.verticalScrollElasticity = .none
            scroll.horizontalScrollElasticity = .none
            scroll.documentView = text
            let gutter = DiffGutter(text: text)
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            scrollViews.append(scroll)
            textViews.append(text)
            gutters.append(gutter)
            addSubview(scroll)
            addSubview(gutter)
        }
    }

    private var pendingScroll: (row: Int, block: Int)?
    func navigate(_ request: DiffNavigationRequest?, page: DiffPage? = nil) {
        guard let request, request != navigationRequest else { return }
        navigationRequest = request
        let starts = page?.targets() ?? targets
        let start = page?.start ?? 0
        guard !starts.isEmpty, let text = textViews.first, let scroll = scrollViews.first else { return }
        if let destination = page?.destination, let block = starts.firstIndex(of: destination) {
            pendingScroll = (destination - start, block)
            needsLayout = true
            return
        }
        layoutSubtreeIfNeeded()
        let offset = scroll.contentView.bounds.minY
        let index: Int
        if let lastNavigation, abs(lastNavigation.offset - offset) < 0.5 {
            index = (lastNavigation.block + (request.forward ? 1 : starts.count - 1)) % starts.count
        } else if request.forward {
            index = starts.firstIndex {
                $0 >= start && ($0 >= start + rows.count || text.lines[$0 - start].rect.minY > offset + 0.5)
            } ?? 0
        } else {
            index = starts.lastIndex {
                $0 < start + rows.count && ($0 < start || text.lines[$0 - start].rect.minY < offset - 0.5)
            } ?? starts.count - 1
        }
        let row = starts[index] - start
        if !rows.indices.contains(row) {
            page?.jump(starts[index])
            return
        }
        scrollToBlock(index, row: row)
    }

    private func scrollToBlock(_ index: Int, row: Int) {
        guard let text = textViews.first, text.lines.indices.contains(row), let scroll = scrollViews.first else { return }
        let clip = scroll.contentView
        let target = text.lines[row].rect.minY
        let limit = max(0, text.bounds.height - clip.bounds.height)
        synchronizing = true
        defer { synchronizing = false }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(limit, max(0, target))))
        scroll.reflectScrolledClipView(clip)
        synchronize(from: clip)
        lastNavigation = (index, clip.bounds.minY)
    }

    override func layout() {
        super.layout()
        guard !textViews.isEmpty else { return }
        synchronizing = true
        defer { synchronizing = false }
        let gutterWidth = textViews.map(\.gutterWidth).max() ?? 46
        for (index, scroll) in scrollViews.enumerated() {
            let width = bounds.width / CGFloat(scrollViews.count)
            gutters[index].frame = NSRect(x: CGFloat(index) * width, y: 0, width: gutterWidth, height: bounds.height)
            scroll.frame = NSRect(x: CGFloat(index) * width + gutterWidth, y: 0,
                                  width: max(0, width - gutterWidth), height: bounds.height)
            scroll.layoutSubtreeIfNeeded()
        }
        // Reserve scrollbar space in both columns, even while overlay/auto-hidden bars are absent.
        let newWidths = scrollViews.map {
            max(1, $0.bounds.width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
        }
        if textLayoutDirty || newWidths != widths {
            widths = newWidths
            for (index, text) in textViews.enumerated() { text.prepareLayout(width: widths[index], wraps: wraps) }
            let natural = textViews.map { $0.naturalRowHeights() }
            let heights = rows.indices.map { index in natural.map { $0[index] }.max()! }
            for (index, text) in textViews.enumerated() { text.alignRows(heights, natural: natural[index]) }
            contentHeight = heights.reduce(0, +) + 6
            textLayoutDirty = false
        }
        for (index, text) in textViews.enumerated() {
            let usedWidth = text.contentWidth + 16
            let viewportWidth = scrollViews[index].contentSize.width
            text.setFrameSize(NSSize(width: wraps ? viewportWidth : max(viewportWidth, ceil(usedWidth)),
                                     height: max(scrollViews[index].contentSize.height, ceil(contentHeight + bottomInset))))
            text.needsDisplay = true; gutters[index].needsDisplay = true
        }
        synchronize(from: scrollViews[0].contentView)
        if let pendingScroll, bounds.height > 0 {
            self.pendingScroll = nil
            scrollToBlock(pendingScroll.block, row: pendingScroll.row)
        }
    }

    @objc private func scrolled(_ notification: Notification) {
        guard !synchronizing, let clip = notification.object as? NSClipView else { return }
        synchronizing = true
        synchronize(from: clip)
        synchronizing = false
    }
    private func synchronize(from clip: NSClipView) {
        for scroll in scrollViews {
            if scroll.contentView !== clip {
                scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: clip.bounds.origin.y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        for gutter in gutters { gutter.needsDisplay = true }
    }
}

@MainActor final class DiffTextView: NSTextView {
    private(set) var baseFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private(set) var gutterWidth: CGFloat = 46
    struct Line {
        let range: NSRange
        let number: Int?
        let different: Bool
        var rect = NSRect.zero
    }
    private(set) var lines: [Line] = []
    private(set) var differenceColor = NSColor.systemRed
    private(set) var contentWidth: CGFloat = 0
    private let paragraph = NSMutableParagraphStyle()

    func setRows(_ rows: [TextDifference.Row], side: Int, comparison: Bool, appearance: DiffAppearance) {
        baseFont = NSFont.monospacedSystemFont(ofSize: CGFloat(appearance.fontSize), weight: .regular)
        font = baseFont
        var changedFont = NSFont.monospacedSystemFont(ofSize: CGFloat(appearance.fontSize), weight: appearance.bold ? .bold : .regular)
        if appearance.italic { changedFont = NSFontManager.shared.convert(changedFont, toHaveTrait: .italicFontMask) }
        differenceColor = side == 0 ? .systemRed : .systemGreen
        var highlight: [NSAttributedString.Key: Any] = [.font: changedFont]
        if appearance.colorText { highlight[.foregroundColor] = differenceColor }
        if appearance.background { highlight[.backgroundColor] = differenceColor.withAlphaComponent(0.2) }
        if appearance.underline { highlight[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        paragraph.paragraphSpacing = 6
        let value = NSMutableAttributedString(string: "")
        lines = []
        for (index, row) in rows.enumerated() {
            let line = side == 0 ? row.left : row.right
            let start = value.length
            value.append(NSAttributedString(string: (line?.text ?? "") + (index == rows.count - 1 ? "" : "\n"),
                                            attributes: [.font: baseFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]))
            lines.append(Line(range: NSRange(location: start, length: value.length - start), number: line?.number,
                              different: comparison && row.different))
            var inlineChanges = line?.changed ?? []
            if (side == 0 ? row.right : row.left) == nil {
                inlineChanges = []
            } else if let line, !inlineChanges.isEmpty {
                let unchanged = NSMutableString(string: line.text)
                for range in inlineChanges.reversed() { unchanged.deleteCharacters(in: range) }
                if (unchanged as String).trimmingCharacters(in: .whitespaces).isEmpty { inlineChanges = [] }
            }
            for range in inlineChanges {
                value.addAttributes(highlight, range: NSRange(location: start + range.location, length: range.length))
            }
        }
        textStorage!.setAttributedString(value)
        let lastNumber = lines.last(where: { $0.number != nil })?.number ?? 1
        gutterWidth = max(46, ceil((String(lastNumber) as NSString).size(withAttributes: [.font: baseFont]).width) + 16)
        setSelectedRange(NSRange(location: 0, length: 0))
    }

    func prepareLayout(width: CGFloat, wraps: Bool) {
        textContainer!.containerSize = NSSize(width: wraps ? max(1, width - 16) : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textStorage!.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: textStorage!.length))
        layoutManager!.ensureLayout(for: textContainer!)
        // A trailing newline makes usedRect include the unbounded container width.
        // Measure actual line contents once per text layout instead.
        var measuredWidth: CGFloat = 0
        layoutManager!.enumerateLineFragments(forGlyphRange: layoutManager!.glyphRange(for: textContainer!)) { _, used, _, _, _ in
            measuredWidth = max(measuredWidth, used.maxX)
        }
        contentWidth = measuredWidth
    }
    private func top(of line: Line) -> CGFloat {
        if line.range.location == textStorage!.length { return layoutManager!.extraLineFragmentRect.minY }
        let glyph = layoutManager!.glyphIndexForCharacter(at: line.range.location)
        return layoutManager!.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
    }
    func naturalRowHeights() -> [CGFloat] {
        let tops = lines.map { top(of: $0) }
        let bottom = max(layoutManager!.usedRect(for: textContainer!).maxY, layoutManager!.extraLineFragmentRect.maxY)
        return tops.indices.map { index in
            index + 1 < tops.count ? tops[index + 1] - tops[index] : max(layoutManager!.defaultLineHeight(for: baseFont), bottom - tops[index]) + 6
        }
    }
    func alignRows(_ heights: [CGFloat], natural: [CGFloat]) {
        textStorage!.beginEditing()
        for index in lines.indices where heights[index] > natural[index] && lines[index].range.length > 0 {
            let padded = paragraph.mutableCopy() as! NSMutableParagraphStyle
            padded.paragraphSpacing += heights[index] - natural[index]
            textStorage!.addAttribute(.paragraphStyle, value: padded, range: lines[index].range)
        }
        textStorage!.endEditing()
        layoutManager!.ensureLayout(for: textContainer!)
        for index in lines.indices {
            lines[index].rect = NSRect(x: 0, y: top(of: lines[index]), width: 0, height: heights[index])
        }
    }

    func visibleLines(in rect: NSRect) -> ArraySlice<Line> {
        guard rect.height > 0 else { return lines[0..<0] }
        var lower = 0, upper = lines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].rect.maxY <= rect.minY { lower = middle + 1 }
            else { upper = middle }
        }
        return lines[lower...].prefix { $0.rect.minY < rect.maxY }
    }
    // NSTextView shows the text cursor even under controls that float over it.
    override func mouseMoved(with event: NSEvent) {
        if isCovered(at: event) { NSCursor.arrow.set() } else { super.mouseMoved(with: event) }
    }
    override func cursorUpdate(with event: NSEvent) {
        if isCovered(at: event) { NSCursor.arrow.set() } else { super.cursorUpdate(with: event) }
    }
    private func isCovered(at event: NSEvent) -> Bool {
        guard let content = window?.contentView, let parent = content.superview,
              let hit = content.hitTest(parent.convert(event.locationInWindow, from: nil)) else { return false }
        return !hit.isDescendant(of: self)
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        differenceColor.withAlphaComponent(0.11).setFill()
        for line in visibleLines(in: rect) where line.different {
            let row = NSRect(x: 0, y: line.rect.minY, width: bounds.width, height: line.rect.height)
            if row.intersects(rect) { row.intersection(rect).fill() }
        }
    }
}

@MainActor private final class DiffGutter: NSView {
    private weak var text: DiffTextView?
    override var isFlipped: Bool { true }
    init(text: DiffTextView) {
        self.text = text
        super.init(frame: .zero)
        clipsToBounds = true
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func scrollWheel(with event: NSEvent) {
        text?.enclosingScrollView?.scrollWheel(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let text else { return }
        let style = NSMutableParagraphStyle(); style.alignment = .right
        for line in text.visibleLines(in: text.convert(dirtyRect, from: self)) {
            var rect = convert(line.rect, from: text)
            rect.origin.x = 0; rect.size.width = bounds.width
            if rect.minY > dirtyRect.maxY { break }
            guard rect.intersects(dirtyRect) else { continue }
            if line.different { text.differenceColor.withAlphaComponent(0.11).setFill(); rect.intersection(dirtyRect).fill() }
            if let number = line.number {
                NSString(string: String(number)).draw(in: NSRect(x: 0, y: rect.minY + 3, width: bounds.width - 8, height: rect.height),
                                                     withAttributes: [.font: text.baseFont, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: style])
            }
        }
    }
}
