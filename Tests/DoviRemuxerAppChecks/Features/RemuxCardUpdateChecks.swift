import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    /// Cards skip updates of other sources, so each kind of change to their own content needs to reach them.
    @MainActor static func checkRemuxCardUpdates(context configured: RemuxModel, root: URL, movie: URL) async throws {
        let model = modelCopy(configured), json = root.appendingPathComponent("card-l5.json")
        model.remux.tempPath = root.path
        try await drop(model, [movie])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: RemuxView(model: model))
        let details = "Details: \(movie.lastPathComponent)"
        func shows(_ title: String) -> Bool { controlElement(window.contentView!, title: title) != nil }
        func write(margin: Int) throws -> String {
            try #"{"presets":[{"id":0,"top":\#(margin),"bottom":4,"left":4,"right":4}],"edits":{"all":0}}"#.write(to: json, atomically: true, encoding: .utf8)
            return try L5Configuration.read(json).rangeDescription
        }
        let original = try write(margin: 4)
        model.remux.items[0].expanded = true
        model.remux.items[0].rpu.enabled = true
        model.remux.items[0].rpu.l5 = .file; model.remux.items[0].rpu.l5File = json
        model.remux.items[0].customRules.formUnion([.rpu, .l5])
        try await waitUntil { shows(original) }
        // Let the plan settle, so that only the activation can update the card.
        try await Task.sleep(for: .milliseconds(800))
        let edited = try write(margin: 2)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await waitUntil { shows(edited) }

        let previous = model.remux
        let replacement = RemuxWorkspace(configuration: model.configuration, directories: model.directories.remux)
        replacement.items = previous.items
        model.remux = replacement
        try await Task.sleep(for: .milliseconds(100))
        try await pressControl(details, in: window)
        try await waitUntil { !replacement.items[0].expanded }
        try expect(previous.items[0].expanded, "A card edits the current workspace after a session reset, even when its source is the same")
        try await waitUntil { !shows(edited) }
        print("✓ Remux cards follow their own edits, external L5 JSON changes and a replaced workspace.")
    }
}
