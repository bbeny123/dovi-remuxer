import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleEdits(root: URL) async throws {
        let files = ["Edits target.srt", "Edits reference.srt"].map { root.appendingPathComponent($0) }
        let text = "1\n00:00:01,000 --> 00:00:02,000\nOpening line\n\n2\n00:00:03,000 --> 00:00:04,000\nLast line\n"
        for file in files { try text.write(to: file, atomically: true, encoding: .utf8) }
        let model = SubtitleModel(), context = RemuxModel()
        try expect(model.acceptDrop(files, session: context.session), "Edits accepts two real SRT sources")
        try await waitUntil { !model.anyLoading && !model.busy && model.reference != nil }
        let target = model.target!, reference = model.reference!
        model.select(target)
        let host = NSHostingView(rootView: SubtitleView(model: model, context: context))
        let window = testWindow(850, 390, content: host)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        // Without user events nothing separates one edit from the next, so each gets its own undo group.
        func edit(_ source: SubtitleSource, _ change: () -> Void) {
            source.undoManager.groupsByEvent = false
            source.undoManager.beginUndoGrouping(); change(); source.undoManager.endUndoGrouping()
        }
        func showEditsEnabled() -> Bool? {
            host.layoutSubtreeIfNeeded()
            return isEnabled(windowControl(window, title: "Show edits", role: .button))
        }
        func editor() -> SubtitleTextView? { subtitleEditors(host).first { $0.source === target && $0.cueID == 0 } }
        func original() -> SubtitleTextView? { subtitleEditors(host).first { !$0.isEditable && $0.cueID == 0 } }

        try await waitUntil { showEditsEnabled() == false && editor() != nil && !model.busy }
        try expect(!model.showsEdits && windowControl(window, title: "Ignore italics", role: .button) == nil,
                   "Clean solo preview shows disabled Show edits in place of Ignore")
        let initialEditor = editor()!
        window.makeFirstResponder(initialEditor)
        edit(target) { initialEditor.insertText("", replacementRange: NSRange(location: 0, length: initialEditor.string.utf16.count)) }
        try await waitUntil { !model.busy && showEditsEnabled() == true && target.cues[0].text.isEmpty }
        try expect(!model.showsEdits && original() == nil && window.firstResponder === initialEditor && editor() === initialEditor,
                   "First edit enables Show edits without opening Original or disturbing the editor")

        model.select(reference)
        try await waitUntil { !model.busy && windowControl(window, title: "Ignore italics", role: .button) != nil }
        model.select(target)
        try await waitUntil { model.difference?.comparesOriginal == true && original()?.string == "Opening line" }
        try expect(model.showsEdits && editor()?.string == "" && model.left[0].id == model.right[0].id &&
                   model.difference?.removed == 1 && model.difference?.added == 0,
                   "Returning to the edited target automatically shows the original of the cleared cue")
        try expect(windowControl(window, title: "Align target") == nil &&
                   windowControl(window, title: "Select timestamp: \(target.url.lastPathComponent) · \(model.left[0].timeLabel)") == nil,
                   "Comparing with Original omits alignment controls and timestamp selection")
        try await pressControl("Next change", in: window, role: .button)
        try expect(windowControl(window, title: "Ignore italics", role: .button) != nil, "Comparing with Original offers the Ignore options")
        // SwiftUI keeps the views of filtered rows, but hides them.
        func shownCues() -> Set<Int> { Set(subtitleEditors(host).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.cueID)) }
        try expect(shownCues() == [0, 1], "The full comparison includes unedited cues")
        try await pressControl("Differences only", in: window, role: .button)
        try await waitUntil { shownCues() == [0] }
        let filteredEditor = editor()!
        window.makeFirstResponder(filteredEditor)
        edit(target) { filteredEditor.insertText("Opening line", replacementRange: NSRange(location: 0, length: filteredEditor.string.utf16.count)) }
        try await waitUntil { !model.busy && model.difference?.removed == 0 && model.difference?.added == 0 }
        try await Task.sleep(for: .milliseconds(50))
        try expect(shownCues() == [0] && window.firstResponder === filteredEditor && filteredEditor.window === window,
                   "Differences only keeps the cue being edited when its text matches the original again")
        window.makeFirstResponder(nil)
        try await waitUntil { shownCues().isEmpty }
        edit(target) { target.setText("", cueID: 0) }
        try await waitUntil { !model.busy && shownCues() == [0] }
        try await pressControl("Differences only", in: window, role: .button)
        try await waitUntil { shownCues() == [0, 1] }

        target.undoManager.undo()
        try await waitUntil { !model.busy && editor()?.string == "Opening line" }
        try expect(model.showsEdits && model.difference?.comparesOriginal == true && model.difference?.removed == 0 && showEditsEnabled() == true,
                   "Undoing the final edit keeps the open comparison and shows zero changes")
        model.tab = .timing
        model.tab = .compare
        try await waitUntil { !model.busy && showEditsEnabled() == false && original() == nil }
        try expect(!model.showsEdits, "Returning to a clean target clears and disables Show edits")

        model.select(reference)
        edit(target) { target.setText("Edited alongside Reference", cueID: 0) }
        try await waitUntil { !model.busy && model.reference === reference }
        model.select(target)
        try await waitUntil { model.difference?.comparesOriginal == true && showEditsEnabled() == true }
        try await pressControl("Show edits", in: window, role: .button)
        try await waitUntil { !model.busy && !model.showsEdits && original() == nil }
        model.select(reference)
        model.select(target)
        try await waitUntil { !model.busy && showEditsEnabled() == true }
        try expect(!model.showsEdits, "Manual opt-out is remembered after returning to an edited target")
        try await pressControl("Show edits", in: window, role: .button)
        try await waitUntil { model.difference?.comparesOriginal == true }
        edit(target) { target.setText("Opening line", cueID: 0) }
        try await waitUntil { !model.busy && model.difference?.removed == 0 && model.difference?.added == 0 }
        try await pressControl("Show edits", in: window, role: .button)
        try await waitUntil { !model.busy && showEditsEnabled() == false && original() == nil }
        try expect(!model.showsEdits, "Manually closing the empty comparison also disables Show edits")
        edit(target) { target.setText("Another edit", cueID: 0) }
        try await pressControl("Show edits", in: window, role: .button)
        model.select(reference)
        edit(target) { target.setText("Opening line", cueID: 0) }
        model.select(target)
        try await waitUntil { !model.busy && showEditsEnabled() == false }
        try expect(!model.showsEdits, "Reverting the final edit while a reference is selected keeps the clean target closed")

        // Three sources move the comparison into a native split pane.
        let third = root.appendingPathComponent("Edits third.srt")
        try text.replacingOccurrences(of: "line", with: "text").write(to: third, atomically: true, encoding: .utf8)
        model.select(reference)
        try expect(model.acceptDrop([third], session: context.session), "Edits accepts a third SRT source")
        try await waitUntil { model.sources.count == 3 && !model.anyLoading && !model.isGrouping && !model.busy }
        if model.reference == nil { model.select(model.sources.first { $0 !== model.target }!) }
        try await waitUntil { !model.busy && model.reference != nil && showEditsEnabled() == nil }
        let clean = model.target!
        model.select(clean)
        try await waitUntil { !model.busy && showEditsEnabled() != nil }
        try expect(!clean.modified && showEditsEnabled() == false, "Show edits stays disabled for a clean target in the source-list layout")
        edit(clean) { clean.setText("Edited", cueID: 0) }
        try await waitUntil { !model.busy && showEditsEnabled() == true }

        let unedited = model.sources.first { !$0.hasUnsavedEdits }!
        for title in ["Remove \(clean.url.lastPathComponent)", "Clear sources"] {
            let shown = SimulatedFocus.alertsShown
            SimulatedFocus.alertAnswer = .alertSecondButtonReturn
            try await pressControl(title, in: window, role: .button)
            try await waitUntil { SimulatedFocus.alertsShown == shown + 1 }
            try expect(model.sources.count == 3 && clean.hasUnsavedEdits, "Cancelling \(title) keeps unsaved subtitle edits")
        }
        let shown = SimulatedFocus.alertsShown
        SimulatedFocus.alertAnswer = .alertFirstButtonReturn
        defer { SimulatedFocus.alertAnswer = .alertSecondButtonReturn }
        try await pressControl("Clear sources", in: window, role: .button)
        try await waitUntil { model.sources.isEmpty }
        try expect(SimulatedFocus.alertsShown == shown + 1, "Discarding clears all sources after one question")
        try expect(model.acceptDrop([unedited.url], session: context.session), "Edits accepts a source again")
        try await waitUntil { !model.anyLoading && !model.busy }
        try await pressControl("Remove \(unedited.url.lastPathComponent)", in: window, role: .button)
        try await waitUntil { model.sources.isEmpty }
        try expect(SimulatedFocus.alertsShown == shown + 1, "An unedited source is removed without asking")
        print("PASS: Show edits starts on re-entry, compares cleared cues, keeps the editor on undo and remembers manual opt-outs")
    }
}
