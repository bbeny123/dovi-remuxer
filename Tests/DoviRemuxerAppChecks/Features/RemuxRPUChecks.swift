import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    static func remuxL5Fixture(root: URL, tools: Tools) throws -> URL {
        let raw = root.appendingPathComponent("l5-bars.hevc")
        let injected = root.appendingPathComponent("l5-bars-dv.hevc")
        let movie = root.appendingPathComponent("Remux L5.mkv")
        let runner = ToolRunner(timeout: 30)
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=white:size=56x40:rate=24",
            "-vf", "pad=64:48:4:4:black", "-frames:v", "192", "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-x265-params",
            "pools=1:frame-threads=1:log-level=error:keyint=12:min-keyint=12:scenecut=0:bframes=0:lossless=1", raw.path]),
            job: "Remux L5 fixture", stage: "HEVC")
        let service = RPUService(tools: tools, temp: root)
        let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 192, shift: 0, runner: runner)
        try service.inject(rpu, into: raw, output: injected, source: raw, runner: runner)
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", movie.path, "--default-duration", "0:24fps", "=" + injected.path]),
                           job: "Remux L5 fixture", stage: "MKV")
        return movie
    }

    @MainActor static func checkRemuxRPU(_ model: RemuxModel, root: URL, movie: URL) async throws {
        let draft = model.remux
        draft.tempPath = root.path; draft.outputPath = root.appendingPathComponent("remux-rpu-output").path
        try expect(!draft.rpu.enabled && draft.rpu.saveRPU && draft.rpu.l5 == .keep, "Fix RPU is opt-in; save is on and L5 is preserved")
        let second = root.appendingPathComponent("Second source.mkv"), third = root.appendingPathComponent("Third source.mkv")
        try FileManager.default.copyItem(at: movie, to: second); try FileManager.default.copyItem(at: movie, to: third)
        try await drop(model, [movie, second, third])
        draft.rpu.enabled = true
        draft.items[1].rpu.l5 = .constant; draft.items[1].rpu.area = ActiveArea(top: 2, bottom: 2)
        draft.items[1].customRules.insert(.l5); draft.items[2].selected = false
        model.detectRemuxL5()
        try await waitUntil { !model.busy }
        try expect(draft.items[0].l5Detection?.consensus == ActiveArea(top: 4, bottom: 4, left: 4, right: 4), "Detect all finds the real source's four borders")
        try expect(draft.items[1].l5Detection == nil && draft.items[2].l5Detection == nil, "Detect all skips manual L5 and unchecked sources")
        try await checkRemuxInspectionSeek(model, root: root, movie: movie, source: draft.items[0])
        do {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.makeKeyAndOrderFront(nil)
            window.contentView = NSHostingView(rootView: ScrollView { RemuxRulesView(remux: draft, chooseDirectory: { _ in }).padding(16) }
                .background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
            try await snapshot(window, name: "remux-l5-rules-narrow")
            guard let rulePicker = controlElement(window.contentView!, title: "Shared L5 rule") ?? controlElement(window.contentView!, title: "Detection"),
                  let detect = controlElement(window.contentView!, title: "Detect"),
                  let l6Picker = controlElement(window.contentView!, title: "Shared L6 rule"),
                  let l5Label = controlElement(window.contentView!, title: "L5"),
                  let applyRule = controlElement(window.contentView!, title: "Apply L5 to all sources") else { throw DoviRemuxerError("Missing shared Detection controls") }
            let pickerFrame = controlFrame(rulePicker), detectFrame = controlFrame(detect), applyFrame = controlFrame(applyRule)
            try expect(abs(pickerFrame.midY - detectFrame.midY) <= 1 && abs(pickerFrame.height - detectFrame.height) <= 1,
                       "Detect matches its selector height and center: \(pickerFrame) vs \(detectFrame)")
            try expect(applyFrame.maxX <= pickerFrame.minX && pickerFrame.maxX <= detectFrame.minX && detectFrame.maxX <= window.frame.maxX,
                       "Shared Detection controls fit the narrow column without overlap")
            let labelFrame = controlFrame(l5Label)
            try expect(labelFrame.width >= 12 && labelFrame.maxX <= pickerFrame.minX,
                       "The L5 label stays visible beside Detection in a scrolling minimum-width column")
            let l6Frame = controlFrame(l6Picker)
            try expect(abs(pickerFrame.minX - l6Frame.minX) <= 1 && abs(pickerFrame.width - l6Frame.width) <= 1,
                       "Shared L5 and L6 selectors align at the same width: \(pickerFrame) vs \(l6Frame)")
            try expect(controlAttribute(rulePicker, "accessibilityValue") as? String == "Detected",
                       "Shared L5 displays Detected after explicit analysis")
            let detectedSource = draft.items[0]
            func scrollViews(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            window.setContentSize(NSSize(width: 340, height: 480))
            for pending in [true, false] {
                draft.items[0] = detectedSource
                if pending { draft.items[0].l5Detection = nil }
                for style in [NSScroller.Style.overlay, .legacy] {
                    guard let scroll = scrollViews(window.contentView!).first else { throw DoviRemuxerError("Missing rules scroll view") }
                    scroll.scrollerStyle = style
                    try await snapshot(window, name: "remux-l5-rules-\(pending ? "pending" : "detected")-\(style.rawValue)")
                    let host = window.contentView!
                    let scrollFrame = scroll.convert(scroll.bounds, to: host)
                    try expect(scrollFrame.minX >= host.bounds.minX && scrollFrame.maxX <= host.bounds.maxX + 1,
                               "The complete scroll view fits the 340 px column, including \(style) scrollbars (pending: \(pending)): \(scrollFrame), host \(host.bounds)")
                    let viewport = window.convertToScreen(host.convert(host.bounds, to: nil))
                    guard let apply = controlElement(window.contentView!, title: "Apply L5 to all sources") else { throw DoviRemuxerError("Missing L5 Apply") }
                    try expect(controlFrame(apply).maxX <= viewport.maxX - 15,
                               "L5 Apply retains its right padding without covering the scrollbar")
                }
            }
            draft.items[0] = detectedSource
            var customDetection = draft.items[0]
            customDetection.customRules.insert(.l5); customDetection.l5DetectionActive = true
            window.setContentSize(NSSize(width: 586, height: 700))
            window.contentView = NSHostingView(rootView: RemuxSourceRPUView(source: .constant(customDetection), rules: draft.rules,
                detect: {}, chooseJSON: {}, saveExample: {}).padding(16))
            try await snapshot(window, name: "remux-l5-source-narrow")
            guard let inspect = controlElement(window.contentView!, title: "Inspect L5"),
                  let useRules = controlElement(window.contentView!, title: "Use rules: L5 · \(customDetection.url.lastPathComponent)") else {
                throw DoviRemuxerError("Missing per-source L5 controls")
            }
            try expect(controlFrame(useRules).maxX <= controlFrame(inspect).minX && controlFrame(inspect).maxX <= window.frame.maxX - 15,
                       "Per-source Inspect and Use rules fit the minimum source column")
            // Returning to shared Constant must not reactivate an earlier individual Detection on edit.
            var inherited = customDetection, constantRules = draft.rules
            inherited.customRules.remove(.l5)
            constantRules.useDetectedL5 = false; constantRules.rpu.l5 = .constant
            let editorHost = NSHostingView(rootView: RemuxSourceRPUView(source: Binding(get: { inherited }, set: { inherited = $0 }),
                rules: constantRules, detect: {}, chooseJSON: {}, saveExample: {}).padding(16))
            window.contentView = editorHost
            try await waitUntil { controlElement(editorHost, title: "L5 Top") != nil }
            try await Task.sleep(for: .milliseconds(50))
            editorHost.layoutSubtreeIfNeeded()
            func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
            func field(_ label: String) -> NSTextField? {
                guard let element = controlElement(editorHost, title: label) else { return nil }
                let frame = controlFrame(element)
                return fields(editorHost).first { window.convertToScreen($0.convert($0.bounds, to: nil)).contains(NSPoint(x: frame.midX, y: frame.midY)) }
            }
            guard let offset = field("RPU offset in frames"), window.makeFirstResponder(offset),
                  let offsetEditor = window.firstResponder as? NSTextView else { throw DoviRemuxerError("Missing RPU offset field") }
            offsetEditor.selectAll(nil); offsetEditor.insertText("2", replacementRange: offsetEditor.selectedRange())
            offsetEditor.insertNewline(nil)
            try await waitUntil { inherited.effectiveRPU(rules: constantRules).offset == 2 }
            try expect(draft.items[1].effectiveRPU(rules: constantRules).offset == nil, "Offset stays local to the edited input")
            guard let field = field("L5 Top"),
                  window.makeFirstResponder(field), let editor = window.firstResponder as? NSTextView else {
                throw DoviRemuxerError("Constant margins must accept native editing")
            }
            try await waitUntil { offset.stringValue == "+2" }
            editor.selectAll(nil); editor.insertText("6", replacementRange: editor.selectedRange())
            editor.insertNewline(nil)
            try await waitUntil { inherited.effectiveRPU(rules: constantRules).area.top == 6 }
            try expect(!inherited.usesDetectedL5 && inherited.effectiveRPU(rules: constantRules).l5 == .constant,
                       "Editing inherited Constant uses the entered margin rather than an older detected result")
        }
        try expect(draft.useDetectedL5 && !draft.items[0].usesDetectedL5 && draft.items[0].usesDetectedL5(rules: draft.rules) && draft.items[0].effectiveRPU(rules: draft.rules).l5 == .constant
                   && draft.items[0].effectiveRPU(rules: draft.rules).area == ActiveArea(top: 4, bottom: 4, left: 4, right: 4)
                   && draft.rpu.l5 == .keep, "Detect all stores inherited Detection; jobs receive resolved values without an automatic detection mode")
        draft.useDetectedL5 = false
        try expect(draft.items[0].effectiveRPU(rules: draft.rules).l5 == .keep && draft.items[0].l5Detection != nil,
                   "Changing the shared mode hides Detection without discarding the stored result")
        let margins = draft.items[1].rpu.area
        draft.rpu.l5 = .constant; draft.rpu.area = ActiveArea(top: 9)
        draft.items[1].rpu.l5 = .keep
        model.detectRemuxL5()
        try await waitUntil { !model.busy }
        try expect(draft.useDetectedL5 && draft.rpu.area.top == 9 && draft.items[0].effectiveRPU(rules: draft.rules).area.top == 4,
                   "Detect replaces a shared Constant for inheriting sources and remembers its margins")
        try expect(draft.items[1].l5Detection == nil && draft.items[1].customRules.contains(.l5)
                   && draft.items[1].effectiveRPU(rules: draft.rules).l5 == .keep, "Detect never touches a source with its own Keep")
        draft.rpu.l5 = .keep; draft.rpu.area = ActiveArea()
        draft.items[1].rpu.l5 = .constant; draft.items[1].rpu.area = margins
        draft.items[0].useConstantL5(draft.items[0].detectedL5Area!)
        try expect(!draft.items[0].usesDetectedL5 && draft.items[0].rpu.area.top == 4 && draft.items[0].rpu.l5 == .constant,
                   "Edit makes the detected values editable as Constant")
        draft.items[2].selected = true; draft.items[2].rpu.l5 = .file; draft.items[2].customRules.insert(.l5)
        model.detectRemuxL5()
        try expect(!model.busy && draft.items[2].l5Detection == nil && draft.items[2].effectiveRPU(rules: draft.rules).l5 == .file,
                   "Detect all leaves JSON overrides untouched")
        draft.items[2].selected = false
        draft.items[0].rpu.enabled = false; draft.items[0].customRules.insert(.rpu)
        try expect(try draft.items[0].request(rules: draft.rules).plan().rpuOutput == nil, "A per-source opt-out suppresses all RPU processing and output")
        draft.rpu.firstCut = false; draft.items[1].rpu.fixL6 = false; draft.items[1].customRules.insert(.l6)
        try expect(!draft.items[1].effectiveRPU(rules: draft.rules).firstCut && !draft.items[1].effectiveRPU(rules: draft.rules).fixL6, "Independent shared rules and overrides combine")
        draft.applyToAll(.l5)
        try expect(draft.items[1].effectiveRPU(rules: draft.rules).l5 == .keep && draft.items[1].customRules.contains(.l6) && draft.items[0].customRules.contains(.rpu), "Apply L5 restores only its own inheritance, preserving source exclusion")
        draft.items[0].rpu.l5 = .file; draft.items[0].rpu.l5File = root.appendingPathComponent("custom.json")
        draft.items[0].customRules.insert(.l5)
        try expect(draft.items[0].effectiveRPU(rules: draft.rules).l5File == root.appendingPathComponent("custom.json") && draft.rpu.l5 == .keep, "L5 JSON stays per-source")
        draft.applyToAll(.rpu); draft.applyToAll(.l5)
        let host = NSHostingView(rootView: RemuxRulesView(remux: draft, chooseDirectory: { _ in }))
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 1100); host.layoutSubtreeIfNeeded()
        let rulesHeight = host.fittingSize.height, savedRules = draft.items[0].customRules
        draft.items[0].customRules = Set(RemuxRule.allCases)
        try await waitUntil { host.layoutSubtreeIfNeeded(); return controlElement(host, title: "Apply Audio to all sources") != nil }
        try expect(host.fittingSize.height == rulesHeight, "Restore buttons keep every shared rule row's height: \(rulesHeight) → \(host.fittingSize.height)")
        draft.items[0].customRules = savedRules
        let sourceHost = NSHostingView(rootView: RemuxSourceRPUView(source: Binding(get: { draft.items[0] }, set: { draft.items[0] = $0 }), rules: draft.rules, detect: {}, chooseJSON: {}, saveExample: {}))
        sourceHost.frame = NSRect(x: 0, y: 0, width: 640, height: 600); sourceHost.layoutSubtreeIfNeeded()
        let sourceHeight = sourceHost.fittingSize.height
        draft.items[0].customRules.formUnion([.firstCut, .lastCut, .edgeCuts, .saveRPU])
        try await waitUntil { sourceHost.layoutSubtreeIfNeeded(); return controlElement(sourceHost, title: "Use rules: \(RemuxRule.firstCut.title) · \(draft.items[0].url.lastPathComponent)") != nil }
        try expect(sourceHost.fittingSize.height == sourceHeight, "Reset buttons keep a source's rule row height: \(sourceHeight) → \(sourceHost.fittingSize.height)")
        draft.items[0].customRules = savedRules
        model.detectRemuxL5(source: second)
        try expect(draft.detectingL5 == second, "Only the second source owns the individual Detect state")
        try await waitUntil { !model.busy }
        try expect(draft.detectingL5 == nil, "Individual Detect releases the source without switching tabs")
        try expect(draft.items[1].l5Detection?.consensus != nil, "Per-source detection works independently")
        var constant = draft.items[1]
        constant.rpu.area = ActiveArea(top: 1)
        constant.setRPU(.l5, \.l5, to: .constant, rules: draft.rules)
        try expect(!constant.usesDetectedL5 && constant.rpu.l5 == .constant && constant.rpu.area == draft.items[1].detectedL5Area,
                   "Choosing Constant after a source's own Detect starts from the detected margins")
        try FileManager.default.removeItem(at: second)
        model.detectRemuxL5(source: second)
        try await waitUntil { !model.busy }
        try expect(draft.items[1].l5Detection == nil && draft.items[1].detectedL5Area == nil && draft.items[1].l5DetectionError != nil
                   && draft.items[1].usesDetectedL5, "A failed individual detection clears stale results but retains the custom Detection selection")
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect((try? draft.items[1].validateL5(rules: draft.rules)) == nil && (try? draft.previews[second]?.get()) == nil && !model.canRun,
                   "Unresolved individual Detection is invalid and blocks submission")
        if case .failure(let failure) = draft.previews[second] {
            let errorWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 810, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            errorWindow.isReleasedWhenClosed = false
            defer { errorWindow.close() }
            for expanded in [false, true] {
                draft.items[1].expanded = expanded
                let source = draft.items[1]
                let host = NSHostingView(rootView: RemuxSourceCard(source: .constant(source), rules: draft.rules,
                    preview: draft.previews[second], add: { _ in }, drop: { _ in false }, remove: {}).padding(16))
                errorWindow.contentView = host
                try await snapshot(errorWindow, name: "remux-l5-error-\(expanded ? "expanded" : "collapsed")")
                try expect(controlElement(host, title: failure.localizedDescription) != nil,
                           "The L5 error reason is visible on the \(expanded ? "expanded" : "collapsed") source card")
            }
        } else { throw DoviRemuxerError("Missing individual L5 error preview") }
        draft.items[1].customRules.remove(.l5)
        await draft.refreshPreviews()
        try expect((try? draft.items[1].validateL5(rules: draft.rules)) == nil && !model.canRun,
                   "An inherited unresolved Detection also blocks the selected batch")
        draft.items[1].customRules.insert(.l5)
        draft.items[1].l5DetectionActive = false
        await draft.refreshPreviews()
        try expect((try? draft.items[1].validateL5(rules: draft.rules)) != nil && draft.items[1].effectiveRPU(rules: draft.rules).l5 == .keep,
                   "An explicit per-file Keep clears the detection blocker")
        var otherVideo = Track(source: third, index: 0, kind: .video, codec: "hevc"); otherVideo.dvProfile = 8
        draft.items[0].tracks.append(otherVideo); draft.items[0].clearL5Detection()
        model.detectRemuxL5(source: movie)
        draft.items[0].selectVideo(otherVideo.id)
        try await waitUntil { !model.busy }
        try expect(draft.items[0].l5Detection == nil && draft.items[0].l5DetectionStamp == nil, "Changing the video while detection runs rejects the old result")
        var raw = Track(source: root.appendingPathComponent("raw.hevc"), index: 0, kind: .video, codec: "hevc"); raw.dvProfile = 8
        draft.items[0].tracks.append(raw); draft.items[0].selectVideo(raw.id)
        do { try draft.items[0].validateL5(rules: draft.rules); throw NSError(domain: "Raw HEVC accepted Detection", code: 1) }
        catch let error as RemuxL5Error {
            try expect(error.localizedDescription.contains("Raw HEVC") && !draft.items[0].canDetectL5(rules: draft.rules),
                       "Raw HEVC explains why Detection is unavailable before Run")
        }
        draft.items[0].useConstantL5(ActiveArea(top: 4))
        try draft.items[0].validateL5(rules: draft.rules)
        print("PASS: Remux Fix RPU inheritance, opt-out, selective L5 detection, narrow rules and source error rendering")
    }

    @MainActor private static func checkRemuxInspectionSeek(_ model: RemuxModel, root: URL, movie: URL, source: RemuxSource) async throws {
        let inspection = L5Inspection(video: movie, temp: root, result: source.l5Detection, detectionStamp: source.l5DetectionStamp)
        var approved: ActiveArea?
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: L5InspectionView(inspection: inspection, context: model) { approved = $0 })
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { inspection.frame != nil && inspection.canUse && !inspection.busy }
        let original = inspection.frameNumber
        try await snapshot(window, name: "remux-l5-first-sample")
        guard let slider = controlElement(window.contentView!, title: "L5 sample position") else { throw DoviRemuxerError("Missing L5 slider") }
        let frame = controlFrame(slider)
        let commands = model.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: frame.maxX - 8, y: frame.midY)), throughApplication: true)
        try await waitUntil {
            inspection.frameNumber != original && inspection.canUse && !inspection.busy
                && model.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count > commands
        }
        try await snapshot(window, name: "remux-l5-manual-seek")
        try await pressControl("Use L5", in: window)
        try expect(approved == ActiveArea(top: 4, bottom: 4, left: 4, right: 4), "Seeking with the native slider captures and applies the new frame's L5")
    }
}
