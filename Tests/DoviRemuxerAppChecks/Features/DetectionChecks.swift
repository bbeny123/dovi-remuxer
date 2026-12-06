import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSourceExpansion(context: RemuxModel, root: URL) async throws {
        let model = RemuxModel(), queue = JobQueue(), navigation = CheckNavigation()
        var configuration = context.configuration
        configuration.tempDirectory = root.appendingPathComponent("expansion-temp").path
        model.configuration = configuration; model.tools = try Tools(configuration: configuration)
        model.remux = RemuxWorkspace(configuration: configuration)
        let export = ExportModel(configuration: configuration)
        export.options.kinds = [.mp3, .srt]
        navigation.section = .info
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AppView(model: model, queue: queue, section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), export: export))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await waitUntil { NSApp.isActive && window.isKeyWindow && windowControl(window, title: "Remux", role: .button) != nil }
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4")
        model.session.add([a])
        try await waitUntil { model.remux.items.count == 1 && export.items.count == 1 }
        try expect(!model.remux.items[0].expanded && !export.items[0].tracksExpanded,
                   "Adding a sole source in Info does not open inactive Remux or Export cards")
        try await waitUntil { model.remux.items[0].status == .ready && export.items[0].status == .ready }
        try await select(.remux, window: window, navigation: navigation)
        try await waitUntil { !model.busy }
        try expect(model.remux.items[0].expanded, "Shared metadata lets Remux open the sole source without Analyze")
        try await select(.export, window: window, navigation: navigation)
        try await waitUntil { !export.busy }
        try expect(export.items[0].tracksExpanded, "Shared metadata lets Export open the sole source without Analyze")

        try await select(.remux, window: window, navigation: navigation)
        model.remux.clear()
        try await waitUntil { export.items.isEmpty }
        try await drop(model, [a])
        try expect(model.remux.items[0].expanded, "A sole source added directly in active Remux opens its editor")
        try await select(.export, window: window, navigation: navigation)
        try await waitUntil { !export.busy }
        try expect(export.items[0].asset != nil && export.items[0].tracksExpanded,
                   "Export opens a sole inherited source when cached metadata is available")
        let commands = model.logs.filter { $0.level == .command }.count
        export.items[0].tracksExpanded = false
        try await select(.info, window: window, navigation: navigation)
        try await select(.export, window: window, navigation: navigation)
        try await waitUntil { !export.busy }
        try expect(!export.items[0].tracksExpanded && model.logs.filter { $0.level == .command }.count == commands,
                   "Revisiting Export preserves a manual collapse and reuses metadata")
        try await select(.remux, window: window, navigation: navigation)
        model.remux.items[0].expanded = false
        try await select(.info, window: window, navigation: navigation)
        try await select(.remux, window: window, navigation: navigation)
        try expect(!model.remux.items[0].expanded, "Revisiting Remux preserves a manual collapse")

        model.remux.clear()
        try await waitUntil { export.items.isEmpty }
        try await select(.export, window: window, navigation: navigation)
        try expect(export.add([b], context: model), "Active Export accepts a sole new source")
        try await waitUntil { !export.busy && model.remux.items.count == 1 }
        try expect(export.items[0].tracksExpanded && !model.remux.items[0].expanded,
                   "A direct Export add opens only Export while Remux is inactive")
        try await select(.remux, window: window, navigation: navigation)
        try await waitUntil { !model.busy }
        try expect(model.remux.items[0].asset != nil && model.remux.items[0].expanded,
                   "Remux opens an inherited source after reading cached metadata")

        for (section, source) in [(AppSection.remux, root.appendingPathComponent("C.2022.ts")), (.export, root.appendingPathComponent("one/Only.2024.mkv"))] {
            export.clear()
            try await waitUntil { model.remux.items.isEmpty }
            try await select(.info, window: window, navigation: navigation)
            model.session.add([source])
            try await waitUntil { model.remux.items.count == 1 && export.items.count == 1 }
            try await select(section, window: window, navigation: navigation)
            try await waitUntil { !model.busy && !export.busy }
            try expect(section == .remux ? model.remux.items[0].expanded && model.remux.items[0].asset != nil
                                        : export.items[0].tracksExpanded && export.items[0].asset != nil,
                       "Automatic detection opens the sole inherited source in \(section.title)")
        }
        export.clear()
        try await waitUntil { model.remux.items.isEmpty }
        try expect(export.add([a, b], context: model), "Export accepts multiple sources together")
        try await waitUntil { !export.busy && model.remux.items.count == 2 }
        try expect(export.items.allSatisfy { !$0.tracksExpanded }, "A fresh Export batch starts collapsed even with cached metadata")
        try await select(.remux, window: window, navigation: navigation)
        try await waitUntil { !model.busy }
        try expect(model.remux.items.allSatisfy { !$0.expanded }, "An inherited Remux batch stays collapsed after detection")
        print("PASS: active-workspace single-source expansion, collapsed pending inheritance, cached-ready expansion, preserved manual collapse")
    }

}
