import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAnalysisTextField() async throws {
        var value = 7, writes = 0, submitted: [Int] = []
        let host = NSHostingView(rootView: AnalysisTextField("Frame", value: Binding(get: { value }, set: { value = $0; writes += 1 })) {
            submitted.append(value)
        }.frame(width: 200, height: 50))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        @MainActor func field(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField { return field }
            for child in view.subviews { if let found = field(child) { return found } }
            return nil
        }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return field(host)?.stringValue == "7" }
        guard let input = field(host), let action = input.action else { throw DoviRemuxerError("Missing native analysis field action") }
        for (draft, expected) in [("42", 42), ("invalid", 42), ("0009", 9)] {
            let count = submitted.count
            input.stringValue = draft
            input.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: input))
            // Render typing before simulating the separate Return event.
            host.layoutSubtreeIfNeeded()
            _ = input.sendAction(action, to: input.target)
            try await waitUntil { submitted.count == count + 1 && input.stringValue == String(expected) }
            try expect(value == expected && submitted.last == expected,
                       "Return commits the accepted number before Capture and restores rejected or noncanonical drafts")
        }
        let count = submitted.count, before = writes
        _ = input.sendAction(action, to: input.target)
        try await waitUntil { submitted.count == count + 1 }
        try expect(writes == before, "Return without a change runs its action but does not reset results that depend on the value")
        print("✓ Native analysis field: Return commits before actions and restores rejected integer drafts.")
    }
}
