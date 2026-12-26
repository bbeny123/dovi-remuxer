import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    /// Typing and replanning must not flicker, and Run must still see every edit.
    @MainActor static func checkSteadyState(context configured: RemuxModel, root: URL, movie: URL) async throws {
        let held = HeldValue<Int>()
        try expect(held(1, for: "a") == 1 && held(nil, for: "a") == 1, "A value stays while its replacement is prepared")
        try expect(held(nil, for: "b") == nil, "A value never describes another source")
        _ = held(2, for: "b"); _ = held(nil, for: "b")
        try await waitUntil { held(nil, for: "b") == nil }

        let model = modelCopy(configured)
        model.remux.tempPath = root.path
        try await drop(model, [movie])
        model.remux.items[0].expanded = true
        model.remux.items[0].title = "Draft"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: RemuxView(model: model))
        func fields(_ view: NSView) -> [NSTextField] { [view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(fields) }
        func title() -> NSTextField? { fields(window.contentView!).first { $0.isEditable && $0.stringValue.hasPrefix("Draft") } }
        try await waitUntil { title() != nil && model.remux.displayPlanning.commandsReady }
        func type(_ text: String) throws {
            let field = title()!
            try expect(window.makeFirstResponder(field), "The title accepts focus")
            let editor = window.firstResponder as! NSTextView
            editor.setSelectedRange(NSRange(location: field.stringValue.utf16.count, length: 0))
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        try type("1")
        try await waitUntil { model.remux.items[0].title == "Draft1" }
        try type("2")
        // Run ends editing the same way.
        window.makeFirstResponder(nil)
        try expect(model.remux.items[0].title == "Draft12", "Leaving a field applies its text at once")
        let display = model.remux.displayPlanning
        try expect(!display.commandsReady, "The edit still waits for its plan")
        try expect(!model.canRun(using: display) && model.canRun(using: display, planningPending: true), "Run stays available while an edit is planned")
        model.remux.items[0].title = "Draft from outside"
        try await waitUntil { title()?.stringValue == "Draft from outside" }
        // The field disappears before it can see the new value.
        model.remux.items[0].title = "Draft kept"
        window.contentView = NSView()
        try await Task.sleep(for: .milliseconds(300))
        try expect(model.remux.items[0].title == "Draft kept", "A closed field never restores its previous text")
        print("✓ Text fields apply edits after a pause or on leaving, and short states do not reach the window.")
    }
}
