import AppKit
import Observation
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor @Observable private final class ControlLayoutState {
    var seconds: Double?
    var sampleLength = 15.0
    var rpu = RPUAvailability.missing
    var expanded = false
    var active = false
}

private struct ActivityLayoutFixture: View {
    let state: ControlLayoutState
    var body: some View {
        VStack {
            HStack {
                ActivityIndicator(active: state.active)
                TextField("Layout marker", text: .constant("Marker")).accessibilityLabel("Layout marker")
            }
            AnalysisPlaceholder(title: "Waiting", symbol: "doc", busy: state.active)
        }.padding(20).frame(width: 700, height: 650)
    }
}

private struct BadgeLayoutFixture: View {
    let state: ControlLayoutState
    let compact: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RPUAvailabilityBadge(state: state.rpu, extract: {}, compact: compact)
            TextField("Layout marker", text: .constant("Marker")).accessibilityLabel("Layout marker")
        }.padding(20)
    }
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkControlLayout(context: RemuxModel, root: URL, source: URL) async throws {
        let state = ControlLayoutState()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func markerY() throws -> CGFloat {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let marker = controlElement(window.contentView!, title: "Layout marker") else { throw DoviRemuxerError("Layout marker missing") }
            return controlFrame(marker).midY
        }
        for size in [ControlSize.regular, .small] {
            state.seconds = nil
            state.sampleLength = 15
            window.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                SampleControl(seconds: Binding(get: { state.seconds }, set: { state.seconds = $0 }),
                    sampleLength: Binding(get: { state.sampleLength }, set: { state.sampleLength = $0 }))
                TextField("Layout marker", text: .constant("Marker")).accessibilityLabel("Layout marker")
            }.controlSize(size).padding(20))
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(50))
            let before = try markerY()
            try await pressControl("Sample", in: window)
            try await waitUntil { state.seconds == 15 }
            try await Task.sleep(for: .milliseconds(50))
            try expect(abs(try markerY() - before) < 0.5, "Enabling Sample must not move the following row")
            try await pressControl("Sample length in seconds", in: window, role: .textField)
            guard let editor = window.firstResponder as? NSTextView else { throw DoviRemuxerError("Sample length editor missing") }
            editor.insertText("18", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            window.makeFirstResponder(nil)
            try await waitUntil { state.seconds == 18 }
            try await pressControl("Sample", in: window)
            try await waitUntil { state.seconds == nil }
            try await Task.sleep(for: .milliseconds(50))
            try expect(abs(try markerY() - before) < 0.5, "Disabling Sample must preserve row height")
            try await pressControl("Sample", in: window)
            try await waitUntil { state.seconds == 18 }
        }
        for compact in [true, false] {
            state.rpu = .missing
            window.contentView = NSHostingView(rootView: BadgeLayoutFixture(state: state, compact: compact))
            try await Task.sleep(for: .milliseconds(50))
            let before = try markerY()
            for status in [RPUAvailability.queued, .extracting, .available, .noDV] {
                state.rpu = status
                try await Task.sleep(for: .milliseconds(50))
                try expect(abs(try markerY() - before) < 0.5, "RPU badge state \(status) must not change row height")
            }
        }
        func progressCount(_ view: NSView) -> Int {
            (view is NSProgressIndicator ? 1 : 0) + view.subviews.reduce(0) { $0 + progressCount($1) }
        }
        window.contentView = NSHostingView(rootView: ActivityLayoutFixture(state: state))
        try await Task.sleep(for: .milliseconds(50))
        let beforeActivity = try markerY()
        state.active = true
        try await Task.sleep(for: .milliseconds(100))
        try expect(progressCount(window.contentView!) == 0, "Brief checks must not flash footer or placeholder spinners")
        state.active = false
        try await Task.sleep(for: .milliseconds(300))
        try expect(progressCount(window.contentView!) == 0, "Cancelled spinner delays must not appear after work finishes")
        state.active = true
        try await waitUntil { progressCount(window.contentView!) == 2 }
        try expect(abs(try markerY() - beforeActivity) < 0.5, "Showing a delayed spinner must not move adjacent controls")
        state.active = false
        try await waitUntil { progressCount(window.contentView!) == 0 }
        window.contentView = NSHostingView(rootView: VStack {
            DisclosureSection("Bound section", isExpanded: Binding(get: { state.expanded }, set: { state.expanded = $0 })) { Text("Bound content") }
            DisclosureSection("Local section") { Text("Local content") }
        }.padding(20))
        try await pressControl("Bound section", in: window)
        try await waitUntil { state.expanded }
        try await pressControl("Bound section", in: window)
        try await waitUntil { !state.expanded }
        try await pressControl("Local section", in: window)
        try await waitUntil { controlElement(window.contentView!, title: "Local content") != nil }
        try await pressControl("Local section", in: window)
        try await waitUntil { controlElement(window.contentView!, title: "Local content") == nil }

        let local = RemuxModel(), info = InfoModel(), queue = JobQueue()
        local.configuration = context.configuration
        local.configuration.tools["mediainfo"] = root.appendingPathComponent("gate-mediainfo.py").path
        local.tools = try Tools(configuration: local.configuration)
        local.session.add([source])
        let hold = root.appendingPathComponent("report.hold"), started = root.appendingPathComponent("report.started")
        try Data().write(to: hold)
        defer { try? FileManager.default.removeItem(at: hold); try? FileManager.default.removeItem(at: started) }
        window.contentView = NSHostingView(rootView: InfoView(info: info, context: local, queue: queue, openSubtitles: { _ in false })
            .frame(width: 1200, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        window.setContentSize(NSSize(width: 1200, height: 650))
        window.contentView?.appearance = NSAppearance(named: .darkAqua)
        func placeholderAction(_ node: Any) -> NSObject? {
            guard let node = node as? NSObject else { return nil }
            if controlAttribute(node, "accessibilityIdentifier") as? String == "analysis-placeholder-action" { return node }
            for child in controlAttribute(node, "accessibilityChildren") as? [Any] ?? [] {
                if let found = placeholderAction(child) { return found }
            }
            return nil
        }
        try await waitUntil { info.busy && FileManager.default.fileExists(atPath: started.path) }
        try await waitUntil { progressCount(window.contentView!) > 0 }
        try expect(placeholderAction(window.contentView!) == nil, "Automatic report loading shows a spinner without a read action")
        try await snapshot(window, name: "info-report-loading")
        try FileManager.default.removeItem(at: hold)
        try await waitUntil { !info.busy && !info.reports.isEmpty }
        try expect(placeholderAction(window.contentView!) == nil && queue.jobs.isEmpty, "Opening Info loads the report without queuing RPU extraction")
        window.contentView = NSHostingView(rootView: SharedLogPanel(model: local, queue: queue, selection: .constant(.inspection),
            collapsed: .constant(false), followLogs: .constant(false))
            .frame(width: 1200, height: 260).background(Color(nsColor: .windowBackgroundColor)))
        window.setContentSize(NSSize(width: 1200, height: 260))
        window.contentView?.appearance = NSAppearance(named: .darkAqua)
        try await snapshot(window, name: "report-log")
        print("PASS: stable controls, delayed/cancelled spinners, clickable disclosures and automatic report loading")
    }
}
