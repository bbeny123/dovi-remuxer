import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxCommandList(root: URL) async throws {
        let model = RemuxModel()
        var configuration = model.configuration
        configuration.tools["mkvmerge"] = root.appendingPathComponent("gate-mkvmerge.py").path
        model.tools = try Tools(configuration: configuration)
        let delay = root.appendingPathComponent("identify.delay")
        try Data().write(to: delay)
        defer { try? FileManager.default.removeItem(at: delay) }
        let sources = ["A.2024.mkv", "B.2023.mp4", "C.2022.ts"].map { root.appendingPathComponent($0) }
        model.remux.format = .mkv
        model.remux.outputPath = root.appendingPathComponent("commands-output").path
        try await drop(model, sources)
        let host = NSHostingView(rootView: ScrollView { RemuxPreview(model: model, remux: model.remux).padding(16) })
        let window = testWindow(440, 480, styleMask: [.titled, .resizable], content: host)
        defer { window.close() }
        try expect(!model.logs.contains { $0.level == .command && $0.message.contains(" -J ") }, "Collapsed Commands does not identify any sources")
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        guard let scroll = views(NSScrollView.self, in: host).first, let document = scroll.documentView else { throw DoviRemuxerError("Missing command scroll view") }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document.bounds.height - scroll.contentSize.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await pressControl("Commands", in: window)
        func identifications(_ source: URL) -> Int {
            model.logs.count { $0.level == .command && $0.message.contains(" -J ") && $0.source == source }
        }
        func scrollThrough() async throws {
            for bottom in [true, false, true] {
                host.layoutSubtreeIfNeeded()
                scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom ? max(0, document.bounds.height - scroll.contentSize.height) : 0))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        // The last source is identified slowly, so this scrolls while its read is still running.
        try await waitUntil { identifications(sources[2]) > 0 }
        try await scrollThrough()
        try await waitUntil { controlElement(host, title: "Copy commands for C.2022.ts") != nil }
        try await scrollThrough()
        let counts = sources.map(identifications)
        try expect(counts == [1, 1, 1], "Opening Commands and scrolling identifies each unchanged source exactly once: \(counts)")
        let copy = "Copy commands for C.2022.ts"
        try await waitUntil { controlElement(host, title: copy) != nil }
        host.layoutSubtreeIfNeeded()
        guard let copyControl = controlElement(host, title: copy) else { throw DoviRemuxerError("Missing completed command copy control") }
        let copyRect = document.convert(window.convertFromScreen(controlFrame(copyControl)), from: nil)
        document.scrollToVisible(copyRect.insetBy(dx: 0, dy: -8))
        let changeCount = NSPasteboard.general.changeCount
        try await pressControl(copy, in: window, throughApplication: true)
        try await waitUntil { NSPasteboard.general.changeCount != changeCount }
        try expect(NSPasteboard.general.string(forType: .string)?.contains("--track-order") == true, "The completed preview copies the resolved MKV command")
        try expect(NSPasteboard.general.string(forType: .string)?.contains("writing-application=") == false,
                   "Copied command previews omit internal application tagging")
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let firstCopy = "Copy commands for A.2024.mkv"
        try await waitUntil { controlElement(host, title: firstCopy) != nil }
        host.layoutSubtreeIfNeeded()
        guard let allCopy = controlElement(host, title: "Copy all Remux commands"), let fileCopy = controlElement(host, title: firstCopy) else {
            throw DoviRemuxerError("Missing aligned command copy controls")
        }
        try expect(abs(controlFrame(allCopy).maxX - controlFrame(fileCopy).maxX) <= 1,
                   "Section and file copy controls share the right edge: \(controlFrame(allCopy)) vs \(controlFrame(fileCopy))")
        try await pressControl("Commands", in: window)
        try await waitUntil { controlElement(host, title: firstCopy) == nil }
        try await pressControl("Commands", in: window)
        try await waitUntil { controlElement(host, title: firstCopy) != nil }
        try expect(model.logs.filter { $0.level == .command && $0.message.contains(" -J ") }.count == 3, "Reopening Commands reuses the completed metadata")
        let track = model.remux.items[0].tracks.firstIndex { $0.selected }!
        model.remux.items[0].tracks[track].languageOverride = "invalid"
        try await waitUntil { controlElement(host, title: "Invalid language code: invalid") != nil }
        try expect(controlElement(host, title: sources[0].lastPathComponent) != nil, "An invalid Commands preview identifies its input above the error")
        model.remux.items[0].tracks[track].languageOverride = ""
        try await waitUntil { controlElement(host, title: firstCopy) != nil }
        model.remux.rpu.enabled = true; model.remux.useDetectedL5 = false // Raw HEVC cannot use Detection.
        try await drop(model, [root.appendingPathComponent("replacement.HEVC")], onto: sources[0])
        try await waitUntil { controlElement(host, title: "Only if RPU is unchanged") != nil }
        try await pressControl(firstCopy, in: window)
        let conditional = NSPasteboard.general.string(forType: .string) ?? ""
        try expect(conditional.contains("# Only if RPU changes:") && conditional.contains("# Only if RPU is unchanged") && conditional.contains("--track-order")
                   && conditional.contains("--attachments"),
                   "Fix RPU copies an honest conditional plan and resolved unchanged-video commands")
        try expect(!model.logs.contains { $0.level == .command && $0.tool == "dovi_tool" }, "Previewing the conditional plan never processes RPU")
        try await drop(model, [root.appendingPathComponent("Extra.pl.srt")], onto: sources[0])
        model.remux.sampleSeconds = 0.3
        let explanation = "Text subtitles are clipped to the sample at Run. Exact mux commands are available in the job log."
        try await waitUntil { controlElement(host, title: explanation) != nil }
        try await pressControl(firstCopy, in: window)
        let sample = NSPasteboard.general.string(forType: .string) ?? ""
        try expect(sample.contains(explanation) && !sample.contains("--track-order"),
                   "A sampled MKV with clipped subtitles copies the runtime step without a runnable mux command")
        try await pressControl("Copy all Remux commands", in: window)
        try await waitUntil {
            let text = NSPasteboard.general.string(forType: .string) ?? ""
            return text.contains(explanation) && text.contains("# C.2022.ts") && text.contains("--track-order")
        }
        model.remux.sampleSeconds = -1
        try await waitUntil { isEnabled(controlElement(host, title: "Copy all Remux commands")) == false }
        try expect(controlElement(host, title: firstCopy) == nil, "An invalid shared setting exposes no per-file commands")
        model.remux.sampleSeconds = nil
        try await waitUntil { isEnabled(controlElement(host, title: "Copy all Remux commands")) == true }
        model.tools = nil
        try await waitUntil { controlElement(host, title: "Check the tool paths in Settings.") != nil }
        try expect(sources.allSatisfy { controlElement(host, title: $0.lastPathComponent) == nil },
                   "Missing tools show one global command error instead of repeating it under every source")
        print("PASS: multi-source Remux commands survive asynchronous growth, scrolling and reopening")
    }

    @MainActor static func checkConversionCommands(context: RemuxModel, root: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Commands require tools") }
        let source = root.appendingPathComponent("Profile 7.mp4"), inspector = context.inspectorFor(tools, temp: context.configuration.tempURL)
        var asset = try await Task.detached {
            _ = try ToolRunner().run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", root.appendingPathComponent("replacement2.hevc").path, "-c", "copy", source.path]),
                                     job: "Profile 7", stage: "Fixture")
            return try inspector.inspect(source, runner: ToolRunner())
        }.value
        for i in asset.tracks.indices where asset.tracks[i].kind == .video {
            asset.tracks[i].dvProfile = 7; asset.tracks[i].enhancementLayer = "MEL"
        }
        var rules = BatchRules(configuration: context.configuration)
        rules.format = .mp4
        var request = rules.request(for: asset, subtitles: [])
        request.options.rpu.enabled = true; request.options.rpu.convertP7 = .all
        try expect(try request.plan().convertsP7, "The Profile 7 fixture is converted")
        var commands: Result<[String], Error>?
        try await context.readRemuxCommands([request], tools: tools, log: { _ in }) { commands = $1 }
        try expect(try commands?.get().isEmpty == true, "Commands accept a Profile 7 movie converted for MP4")
    }
}
