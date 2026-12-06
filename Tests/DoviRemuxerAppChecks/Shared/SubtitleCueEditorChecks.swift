import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleEditorReuse(root: URL) async throws {
        let first = SubtitleSource(root.appendingPathComponent("Editor A.srt"))
        let second = SubtitleSource(root.appendingPathComponent("Editor B.srt"))
        first.loaded(data: nil, document: SRTDocument(cues: [SRTCue(id: 0, start: 0, end: 1000, text: "Original...")]), images: nil, encoding: .auto)
        second.loaded(data: nil, document: SRTDocument(cues: [0, 1].map { SRTCue(id: $0, start: 0, end: 1000, text: "") }), images: nil, encoding: .auto)
        let host = NSHostingView(rootView: SubtitleCueEditor(source: first, cueID: 0, normalization: SubtitleNormalization()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return subtitleEditors(host).first?.string == "Original..." }
        let editor = subtitleEditors(host)[0]
        try expect(window.makeFirstResponder(editor) && window.firstResponder === editor, "Native subtitle editor can hold focus without foreground activation")
        var normalization = SubtitleNormalization(); normalization.ellipsis = .character
        host.rootView = SubtitleCueEditor(source: first, cueID: 0, normalization: normalization)
        try await waitUntil { host.layoutSubtreeIfNeeded(); return editor.normalization == normalization }
        try expect(editor.string == "Original...", "A styling update keeps the same focused cue's raw typing buffer")
        for cueID in [0, 1] {
            host.rootView = SubtitleCueEditor(source: second, cueID: cueID, normalization: SubtitleNormalization())
            try await waitUntil { host.layoutSubtreeIfNeeded(); return editor.source === second && editor.cueID == cueID && editor.string.isEmpty }
            try expect(subtitleEditors(host).first === editor && window.firstResponder === editor,
                       "A reused focused editor replaces its previous source/cue buffer with an empty cue")
            second.undoManager.beginUndoGrouping()
            editor.insertText("Changed", replacementRange: NSRange(location: 0, length: 0))
            second.undoManager.endUndoGrouping()
            try expect(second.document?.cues[cueID].text == "Changed" && first.document?.cues[0].text == "Original...",
                       "Typing edits only the newly bound subtitle cue")
            editor.undo(nil)
            try expect(second.document?.cues[cueID].text == "", "Undo belongs to the new source and restores its empty cue")
            editor.redo(nil)
            try expect(second.document?.cues[cueID].text == "Changed", "Redo retains the new source/cue binding")
        }
        print("✓ Focused subtitle editor reuse clears empty source/cue buffers and preserves editing/undo ownership.")
    }
}
