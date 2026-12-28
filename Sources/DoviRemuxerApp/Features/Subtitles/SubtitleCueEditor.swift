import AppKit
import SwiftUI
import DoviRemuxerCore

struct SubtitleCueEditor: NSViewRepresentable {
    let source: SubtitleSource
    let cueID: Int
    let normalization: SubtitleNormalization
    var original: SRTCue?
    var changes: [NSRange] = []
    var different = false
    var right = false
    var wraps = true
    var minimumLines = 1
    var appearance = DiffAppearance()
    var highlightedTags: Set<SubtitleModel.Tag> = []
    var onHorizontalCaret: ((CGFloat?) -> Void)?
    var onEditing: ((Bool) -> Void)?

    func makeNSView(context: Context) -> SubtitleTextView {
        let view = SubtitleTextView()
        view.isRichText = false; view.allowsUndo = false; view.importsGraphics = false
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false; view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.drawsBackground = false; view.textContainerInset = NSSize(width: 8, height: 7)
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.minSize = .zero; view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.delegate = view
        bindCue(to: view)
        return view
    }
    func updateNSView(_ view: SubtitleTextView, context: Context) {
        guard let cue = original ?? source.document?.cues.first(where: { $0.id == cueID }) else { return }
        let changedCue = view.source !== (original == nil ? source : nil) || view.cueID != cueID
        if changedCue { bindCue(to: view) }
        view.normalization = normalization
        view.onHorizontalCaret = onHorizontalCaret
        view.onEditing = onEditing
        let text = original?.text ?? normalization.apply(cue.text)
        // Refresh highlighting in place. Never replace the active user's buffer just to normalize punctuation.
        if view.string != text, changedCue || view.window?.firstResponder !== view || view.committedText != cue.text {
            view.replaceDisplayedText(text)
        }
        view.committedText = cue.text
        view.style(appearance: appearance, changes: text == view.string ? changes : [], different: different, right: right,
                   wraps: wraps, highlightedTags: highlightedTags)
    }
    private func bindCue(to view: SubtitleTextView) {
        view.isEditable = original == nil
        view.source = original == nil ? source : nil
        view.cueID = cueID
        if original != nil {
            view.setAccessibilityIdentifier("subtitle-original-\(source.id)-\(cueID)")
            view.setAccessibilityLabel(localized("Original subtitle text · \(cueID + 1)"))
        } else {
            view.setAccessibilityIdentifier("subtitle-cue-\(source.id)-\(cueID)")
            view.setAccessibilityLabel(localized("Subtitle text · \(source.url.lastPathComponent) · \(cueID + 1)"))
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SubtitleTextView, context: Context) -> CGSize? {
        let width = max(40, proposal.width ?? 300)
        nsView.textContainer?.containerSize = NSSize(width: wraps ? max(1, width - 16) : .greatestFiniteMagnitude,
                                                     height: .greatestFiniteMagnitude)
        nsView.layoutManager?.ensureLayout(for: nsView.textContainer!)
        let height = nsView.layoutManager?.usedRect(for: nsView.textContainer!).height ?? 20
        let line = nsView.layoutManager?.defaultLineHeight(for: .monospacedSystemFont(ofSize: CGFloat(appearance.fontSize), weight: .regular)) ?? 0
        return CGSize(width: width, height: max(32, ceil(max(height, line * CGFloat(minimumLines))) + 14))
    }
}

@MainActor final class SubtitleTextView: NSTextView, NSTextViewDelegate {
    weak var source: SubtitleSource?
    var cueID = 0
    var committedText = ""
    var normalization = SubtitleNormalization()
    var onHorizontalCaret: ((CGFloat?) -> Void)?
    var onEditing: ((Bool) -> Void)?
    private var applyingStyle = false
    // AppKit can record typing even with allowsUndo off. Its text ranges go stale once the buffer is replaced.
    override var undoManager: UndoManager? { nil }

    func replaceDisplayedText(_ text: String) {
        let selected = selectedRange(), old = Array(string.utf16), new = Array(text.utf16)
        let common = zip(old, new).prefix(while: ==).count
        let location = selected.location > common ? max(common, selected.location + new.count - old.count) : selected.location
        applyingStyle = true; string = text
        setSelectedRange(NSRange(location: min(location, new.count), length: min(selected.length, max(0, new.count - location))))
        applyingStyle = false
        invalidateIntrinsicContentSize()
    }
    func style(appearance: DiffAppearance, changes: [NSRange], different: Bool, right: Bool, wraps: Bool,
               highlightedTags: Set<SubtitleModel.Tag>) {
        guard let storage = textStorage else { return }
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(appearance.fontSize), weight: .regular)
        var emphasis = NSFont.monospacedSystemFont(ofSize: CGFloat(appearance.fontSize), weight: appearance.bold ? .bold : .regular)
        if appearance.italic { emphasis = NSFontManager.shared.convert(emphasis, toHaveTrait: .italicFontMask) }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        typingAttributes = attributes
        applyingStyle = true; storage.beginEditing()
        storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
        let color = right ? NSColor.systemGreen : NSColor.systemRed
        var inline: [NSAttributedString.Key: Any] = [.font: emphasis]
        if appearance.colorText { inline[.foregroundColor] = color }
        if appearance.background { inline[.backgroundColor] = color.withAlphaComponent(0.23) }
        if appearance.underline { inline[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        let full = changes.reduce(0) { $0 + $1.length } >= storage.length
        for range in changes where range.location < storage.length && NSMaxRange(range) <= storage.length {
            let line = (storage.string as NSString).lineRange(for: range)
            if different { storage.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.09), range: line) }
            if !full { storage.addAttributes(inline, range: range) }
        }
        for tag in highlightedTags {
            for range in tag.ranges(in: storage.string) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: range)
            }
        }
        storage.endEditing(); applyingStyle = false
    }
    func textDidChange(_ notification: Notification) {
        guard isEditable, !applyingStyle else { return }
        onEditing?(true)
        committedText = string; source?.setText(string, cueID: cueID); invalidateIntrinsicContentSize()
        onHorizontalCaret?(nil)
        revealHorizontalCaret()
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        revealHorizontalCaret()
    }
    func textDidEndEditing(_ notification: Notification) {
        onEditing?(false)
        onHorizontalCaret?(nil)
        if let text = source?.document?.cues.first(where: { $0.id == cueID })?.text {
            let text = normalization.apply(text)
            if string != text { replaceDisplayedText(text) }
        }
    }
    private func revealHorizontalCaret() {
        guard !applyingStyle, let onHorizontalCaret, let window, window.firstResponder === self else { return }
        let insertion = selectedRange()
        guard insertion.length == 0 else { return }
        let caret = firstRect(forCharacterRange: insertion, actualRange: nil)
        if caret.height > 0 {
            onHorizontalCaret(convert(window.convertFromScreen(caret), from: nil).minX)
        } else if let x = insertionX(at: insertion.location) {
            onHorizontalCaret(x)
        }
    }
    private func insertionX(at index: Int) -> CGFloat? {
        guard let layoutManager, let length = textStorage?.length, length > 0, index <= length else { return nil }
        // The text input client returns no rect beyond the view frame, even when TextKit has laid out the line.
        let character = min(index, length - 1)
        let count = layoutManager.getLineFragmentInsertionPoints(forCharacterAt: character, alternatePositions: false,
                                                                  inDisplayOrder: false, positions: nil, characterIndexes: nil)
        guard count > 0 else { return nil }
        var positions = [CGFloat](repeating: 0, count: count)
        var indexes = [Int](repeating: 0, count: count)
        _ = layoutManager.getLineFragmentInsertionPoints(forCharacterAt: character, alternatePositions: false,
                                                          inDisplayOrder: false, positions: &positions, characterIndexes: &indexes)
        guard let insertion = indexes.firstIndex(of: index) else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: character)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return textContainerOrigin.x + line.minX + positions[insertion]
    }
    @objc func undo(_ sender: Any?) { source?.undoManager.undo() }
    @objc func redo(_ sender: Any?) { source?.undoManager.redo() }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return source?.undoManager.canUndo == true }
        if item.action == #selector(redo(_:)) { return source?.undoManager.canRedo == true }
        return super.validateUserInterfaceItem(item)
    }
    private func editingShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.contains(.command) || modifiers.contains(.control), let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "z" where isEditable: modifiers.contains(.shift) ? redo(nil) : undo(nil)
        case "c" where modifiers.contains(.control): copy(nil)
        case "v" where isEditable: pasteAsPlainText(nil)
        case "x" where isEditable && modifiers.contains(.control): cut(nil)
        case "a" where modifiers.contains(.control): selectAll(nil)
        default: return false
        }
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // AppKit offers shortcuts to every editor in the window, starting with the first one rather than the focused one.
        let focused = window?.firstResponder
        return (focused === self ? editingShortcut(event) : (focused as? NSTextView)?.isEditable != true && undoesLastEdit(event))
            || super.performKeyEquivalent(with: event)
    }
    /// Without focus, undoes the last edited file first, then this editor's file.
    private func undoesLastEdit(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.isDisjoint(with: [.command, .control]), event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
        let managers = [SubtitleSource.lastEdited, source].compactMap { $0?.undoManager }
        if event.modifierFlags.contains(.shift) {
            guard let manager = managers.first(where: \.canRedo) else { return false }
            manager.redo()
        } else {
            guard let manager = managers.first(where: \.canUndo) else { return false }
            manager.undo()
        }
        return true
    }
    override func keyDown(with event: NSEvent) { if !editingShortcut(event) { super.keyDown(with: event) } }
}
