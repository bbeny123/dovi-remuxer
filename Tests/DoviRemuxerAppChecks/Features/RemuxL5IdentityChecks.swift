import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxL5Identity(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), fm = FileManager.default
        let directory = root.appendingPathComponent("remux-l5-identity")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Movie.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        try await checkInspectionSlider(context: context, root: root)
        let original = try FileStamp(source), temp = try context.directories.info.workingDirectory
        let inspection = L5Inspection(video: source, temp: temp, result: nil, detectionStamp: nil)
        inspection.start(context: context)
        try await waitUntil { !inspection.busy }
        guard let frame = inspection.frame else { throw DoviRemuxerError(inspection.captureError ?? "Missing inspection frame") }
        let captures = context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count
        inspection.capture(context: context)
        try await waitUntil { !inspection.busy }
        try expect(inspection.frame?.image == frame.image && inspection.manualArea == inspection.area
                   && context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count == captures,
                   "Capture at the displayed keyframe reuses the image and its detected L5")
        let detection = L5Detection(video: frame.video, samples: [L5Sample(requestedSeconds: frame.seconds, frame: frame, area: inspection.area)])
        let adopted = L5Inspection(video: source, temp: temp, result: detection, detectionStamp: original)
        adopted.start(context: context)
        try expect(adopted.frame?.image == frame.image && adopted.canUse, "A current detection is available immediately without recapturing")

        try fm.removeItem(at: source)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        do { _ = try adopted.validatedArea(); throw DoviRemuxerError("Accepted stale L5") }
        catch { try expect(error.localizedDescription == localized("L5 source changed — capture or detect again."), "Use L5 rejects a replaced source") }
        let stale = L5Inspection(video: source, temp: temp, result: detection, detectionStamp: original)
        try expect(stale.result == nil && stale.frame == nil, "A stale detection is not adopted by a newly opened inspector")
        adopted.capture(context: context)
        try await waitUntil { !adopted.busy }
        try expect(adopted.result == nil && adopted.frame != nil && adopted.canUse, "A fresh manual capture clears old samples and permits the replacement source")

        let (gated, gate) = try gatedModel(configured, tool: "ffmpeg", root: directory.appendingPathComponent("during-capture"))
        defer { gate.release() }
        let changing = gate.entered.deletingLastPathComponent().appendingPathComponent("Movie.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: changing)
        let pending = L5Inspection(video: changing, temp: try gated.directories.info.workingDirectory, result: nil, detectionStamp: nil)
        let loadingWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        loadingWindow.isReleasedWhenClosed = false
        defer { loadingWindow.close() }
        loadingWindow.contentView = NSHostingView(rootView: L5InspectionView(inspection: pending, context: gated, apply: { _ in }))
        NSApp.activate(ignoringOtherApps: true); loadingWindow.makeKeyAndOrderFront(nil)
        pending.start(context: gated)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        try await waitUntil { controlElement(loadingWindow.contentView!, title: "Loading frame…") != nil }
        try expect(controlElement(loadingWindow.contentView!, title: "Loading frame…", role: .busyIndicator) != nil
                   && controlElement(loadingWindow.contentView!, title: "Choose a bright scene to check L5") == nil,
                   "Opening Inspect without detection shows a spinner and loading text instead of an actionable empty placeholder")
        try fm.removeItem(at: changing)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: changing)
        gate.release()
        try await waitUntil { !pending.busy }
        try expect(pending.frame == nil && pending.captureError != nil, "A source replaced during capture cannot publish an applicable frame")
        try await waitUntil { controlElement(loadingWindow.contentView!, title: "Choose a bright scene to check L5") != nil }
        try expect(controlElement(loadingWindow.contentView!, title: "Loading frame…") == nil,
                   "The frame selection placeholder appears only after capture fails")
    }

    @MainActor private static func checkInspectionSlider(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: root.appendingPathComponent("inspect-slider"))
        defer { gate.release() }
        let wrapper = try String(contentsOf: gate.wrapper, encoding: .utf8)
        try wrapper.replacingOccurrences(of: "os.execv(tool, [tool, *sys.argv[1:]])", with: "raise SystemExit('Capture failed by fixture')")
            .write(to: gate.wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
        let source = gate.wrapper.deletingLastPathComponent().appendingPathComponent("Video.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        context.session.add([source])
        _ = try await context.analysis.read(source, context: context)
        let inspection = L5Inspection(video: source, temp: root.appendingPathComponent("inspect-slider-frames"), result: nil, detectionStamp: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = NSHostingView(rootView: L5InspectionView(inspection: inspection, context: context, apply: { _ in }))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        try await waitUntil { controlElement(window.contentView!, title: "L5 sample position", role: .slider) != nil }
        func sliderEnabled() -> Bool? {
            controlElement(window.contentView!, title: "L5 sample position", role: .slider)
                .flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool }
        }
        try await waitUntil { sliderEnabled() == false }
        try expect(inspection.duration == 4 && inspection.busy,
                   "Inspect retains known shared duration and shows a disabled slider during the first capture")
        gate.release()
        try await waitUntil { !inspection.busy && sliderEnabled() == true }
        try expect(inspection.frame == nil && inspection.captureError != nil && inspection.duration == 4,
                   "A capture error preserves the known range and enables choosing another frame")
        let probes = context.logs.filter { $0.level == .command && $0.tool == "ffprobe" }
        try expect(probes.count == 1, "Showing the slider and recovering from capture failure reuse shared metadata")
        context.tools = nil
        let raw = L5Inspection(video: root.appendingPathComponent("replacement.HEVC"), temp: root, result: nil, detectionStamp: nil)
        window.contentView = NSHostingView(rootView: L5InspectionView(inspection: raw, context: context, apply: { _ in }))
        try await waitUntil { sliderEnabled() == false }
        try expect(raw.duration == nil, "An unknown raw HEVC range keeps its slider visible and disabled")
    }

    @MainActor static func checkRemuxL5Controls(context: RemuxModel, source: URL) async throws {
        let draft = modelCopy(context).remux
        draft.items = [RemuxSource(url: source)]; draft.rpu.enabled = true
        let binding = Binding(get: { draft.items[0] }, set: { draft.items[0] = $0 })
        var removed = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: VStack {
            RemuxSourceRPUView(source: binding, rules: draft.rules, detect: {}, chooseJSON: {}, saveExample: {})
            RemuxSourceCard(source: binding, rules: draft.rules, preview: nil, add: { _ in }, drop: { _ in false }, remove: { removed = true })
        }.padding(16))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        for rule in [RemuxRule.l5, .l6] {
            let title = "Use rules: \(rule.title) · \(source.lastPathComponent)"
            try await waitUntil { controlElement(window.contentView!, title: title) != nil }
            try expect(controlElement(window.contentView!, title: title).flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false,
                       "The inherited \(rule.title) rule keeps a visible disabled reset")
            draft.items[0].customRules.insert(rule)
            try await pressControl(title, in: window)
            try await waitUntil { !draft.items[0].customRules.contains(rule) }
        }
        guard let remove = controlElement(window.contentView!, title: "Remove \(source.lastPathComponent)") else {
            throw DoviRemuxerError("Missing source removal control")
        }
        let box = controlFrame(remove)
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: box.maxX - 2, y: box.midY)), throughApplication: true)
        try await waitUntil { removed }
        try expect(box.width >= 20 && box.height >= 20, "Source removal accepts clicks at the edge of its padded hit area")
    }
}
