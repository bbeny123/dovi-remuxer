import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkGenerate(_ generate: HybridModel, context: RemuxModel, queue: JobQueue, root: URL,
                                        window: NSWindow, navigation: CheckNavigation) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Generate test needs tools") }
        let fresh = HybridModel(configuration: context.configuration)
        try expect(fresh.rpuSource == nil && !fresh.canRun(context: context), "Hybrid waits for an explicit RPU source")
        generate.setDonor(nil, context: context, detect: false)
        generate.setOperation(.generateInject); generate.options.output = .rpu
        let movie = root.appendingPathComponent("generate.mov"), cuts = root.appendingPathComponent("generate.txt")
        try "0\n2\n4\n6\n".write(to: cuts, atomically: true, encoding: .utf8)
        try await checkGenerateOptionsUI(context: context, movie: movie)
        let secondary = root.appendingPathComponent("A.2024.mkv")
        context.session.clear(types: InfoModel.types)
        context.session.add([movie, secondary])
        generate.useAutomaticBase(context)
        generate.inherit(context)
        generate.detect(context)
        try await waitUntil { !generate.busy }
        try expect(generate.error == nil && generate.asset?.url == movie, "Generate inspects a ready ProRes MOV")
        try expect(context.session.inputs == [movie, secondary], "Generate inherits the main source without losing the comparison input")
        generate.generationOptions.mastering = .p3_1000; generate.generationOptions.cuts = .file(cuts)
        generate.options.fix.l5Mode = .manual; generate.options.fix.area = ActiveArea(top: 8, bottom: 8)
        generate.outputPath = root.appendingPathComponent("gui-generate").path
        try await select(.hybrid, window: window, navigation: navigation)
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !queue.hasWork && !generate.analyzing }
        try expect(generate.generationPrepared?.frames == 6 && generate.generationPrepared?.mastering == .p3_1000, "Generate metadata preparation reports full MOV and selected MDL: \(generate.error ?? generate.status)")
        try expect(generate.workingStatuses[.prores]?.state == .verified,
                   "An inspected ProRes MOV input is marked as verified reuse")
        generate.generationOptions.cuts = .file(nil)
        try expect(!generate.canRun(context: context) && generate.validationError == "Choose a cuts file (TXT or EDL)."
                   && generate.generationOptions.cuts == .file(nil),
                   "Removing the cuts file retains TXT/EDL and blocks Run with an explanation")
        generate.generationOptions.cuts = .file(cuts)
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.canRun(context: context) }
        try await Task.sleep(for: .milliseconds(200))
        let lastLog = context.logs.last { $0.job == movie.lastPathComponent }?.id
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        try expect(!generate.analyzing && context.logs.last { $0.job == movie.lastPathComponent }?.id == lastLog, "An unchanged Generate preview settles instead of repeatedly loading metadata: " + context.logs.suffix(5).map { $0.stage + ": " + $0.message }.joined(separator: "\n"))
        try await snapshot(window, name: "generate")
        let previous = queue.jobs.count
        generate.submit(context: context, queue: queue)
        generate.options.fix.area = ActiveArea(top: 4, bottom: 4)
        try await select(.info, window: window, navigation: navigation)
        try await waitUntil { !queue.hasWork }
        let job = queue.jobs.last!
        try expect(queue.jobs.count == previous + 1 && job.status == .done, "Generate runs in the queue while editing/navigating: \(job.error ?? job.status.rawValue)")
        guard let result = job.results.first else { throw DoviRemuxerError("No generated RPU") }
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        let area = try await Task.detached { try service.activeArea(result, runner: ToolRunner()).segments(frames: 6)[0].area }.value
        try expect(area.top == 8 && context.session.history.contains { $0.url == result }, "Generate job is immutable and adds its output to session history")
        try await select(.hybrid, window: window, navigation: navigation)
        try expect(generate.options.fix.area.top == 4 && generate.base == movie, "Generate form survives navigation")

        let input = root.appendingPathComponent("Reusable ProRes.hevc")
        var config = context.configuration
        config.workingFiles.prores.location = .source
        var options = GenerateOptions(input: input, configuration: config)
        options.encoder = .software; options.profile = 0
        options.cuts = .file(cuts); options.mastering = .p3_1000; options.fix.l5Mode = .manual
        let originalOptions = options
        let rendered = try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", movie.path, "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc", input.path]), job: "fixture", stage: "fixture")
            let plan = try GeneratePlan(source: input, options: originalOptions)
            _ = try plan.task(tools: tools, service: service, configuration: config).run(runner, { _ in })
            guard let movie = try plan.availableProRes(service: service, runner: runner).first else {
                throw DoviRemuxerError("Generate did not retain a reusable ProRes checkpoint")
            }
            return movie.url
        }.value
        let stamp = try FileStamp(rendered)
        let renderEncoder = generate.generationOptions.encoder, renderProfile = generate.generationOptions.profile
        generate.setBase(input, context: context)
        try await waitUntil { !generate.busy }
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.selectedProRes != nil }
        try expect(generate.selectedProRes?.stamp == stamp && generate.selectedProRes?.encoder == .software && generate.selectedProRes?.profile == 0
                   && generate.generationOptions.prores == nil,
                   "Generate displays an automatic MOV without pinning it before full RPU extraction")
        try expect(generate.workingStatuses[.prores]?.state == .verified,
                   "A compatible rendered ProRes with provenance has verified reuse styling")
        try await snapshot(window, name: "generate-reused-prores")
        generate.selectProRes(nil)
        let token = generate.generationOptions.newProResID
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing }
        try expect(token != nil && generate.generationOptions.newProResID == token && generate.selectedProRes == nil
                   && generate.generationOptions.encoder == renderEncoder && generate.generationOptions.profile == renderProfile,
                   "Render new returns to the session encoder and profile and retains a resumable render identity")
        try expect(generate.proresMovies.contains { $0.stamp == stamp },
                   "Render new keeps previous ProRes files available in the selector")
        try expect(generate.workingStatuses[.prores] == nil,
                   "Requesting a fresh render restores the ordinary needed ProRes state")
        generate.selectProRes(stamp)
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.selectedProRes != nil }
        options.profile = 1; options.newProResID = UUID()
        options.remux.outputDirectory = root.appendingPathComponent("alternative-generation")
        let alternativeOptions = options, configSnapshot = config
        let alternative = try await Task.detached {
            let plan = try GeneratePlan(source: input, options: alternativeOptions), runner = ToolRunner(timeout: 30)
            _ = try plan.task(tools: tools, service: service, configuration: configSnapshot).run(runner, { _ in })
            guard let movie = try plan.availableProRes(service: service, runner: runner).first(where: { $0.profile == 1 }) else {
                throw DoviRemuxerError("Generate did not retain the alternative ProRes checkpoint")
            }
            return movie.url
        }.value
        generate.prepare(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.proresMovies.count == 2 }
        generate.selectProRes(try FileStamp(alternative))
        try expect(generate.selectedProRes?.encoder == .software && generate.selectedProRes?.profile == 1
                   && generate.generationOptions.encoder == renderEncoder && generate.generationOptions.profile == renderProfile
                   && !generate.generationOptions.reconstructFEL && generate.generationOptions.newProResID == nil,
                   "Choosing a recorded ProRes shows its parameters and keeps the render preferences available")
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.selectedProRes?.url == alternative }
        try await Task.sleep(for: .milliseconds(300))
        let last = context.logs.last?.id
        await generate.refresh(context: context, queue: queue)
        try await Task.sleep(for: .milliseconds(200))
        try expect(!generate.analyzing && context.logs.last?.id == last && generate.selectedProRes?.profile == 1 && (try FileStamp(rendered)) == stamp,
                   "manual MOV selection persists, automatic preview settles and no original render is modified")
        try FileManager.default.removeItem(at: alternative)
        context.tempCleanupGeneration += 1
        await generate.refresh(context: context, queue: queue)
        try await waitUntil { !generate.analyzing && generate.selectedProRes?.url == rendered }
        try expect(generate.error == nil, "removing a selected checkpoint unlocks discovery instead of leaving Generate pinned to a deleted MOV")
        try expect(generate.generationOptions.prores == nil, "rediscovery after a deleted pin remains automatic")
        try await checkProResSelection(generate, context: context, queue: queue, root: root, source: input, movie: rendered)
        let invalid = root.appendingPathComponent("Unreadable donor.hevc")
        try Data("not a video".utf8).write(to: invalid)
        generate.setDonor(invalid, context: context)
        try await waitUntil { !generate.busy }
        try expect(generate.asset != nil && generate.sourceIssues[invalid] != nil && generate.error == nil && !generate.canRun(context: context),
                   "Donor analysis errors stay on their source and retain valid Base metadata")
        generate.setDonor(nil, context: context)
        try await waitUntil { !generate.busy }
        try expect(generate.sourceIssues.isEmpty, "Removing a failed Donor clears its source error")
        print("PASS: merged Generate queue snapshots, ProRes reuse, settings persistence and source errors")
    }

    @MainActor private static func checkGenerateOptionsUI(context: RemuxModel, movie: URL) async throws {
        let model = HybridModel(configuration: context.configuration)
        let host = NSHostingView(rootView: HybridGenerateOptionsView(hybrid: model, context: context, inspectL5: { _ in })
            .padding(20).frame(width: 340))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func popups(_ view: NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(popups)
        }
        try expect(popups(host).contains { $0.itemTitles == ["Render new"] },
                   "Generate offers Render new before discovering any ProRes movies")
        guard let cuts = popups(host).first(where: { $0.itemTitles == ["Base", "TXT / EDL"] }) else {
            throw DoviRemuxerError("Missing Cuts selector")
        }
        var openedPanel = false
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if let panel = NSApp.modalWindow as? NSOpenPanel { openedPanel = true; panel.cancel(nil) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        cuts.selectItem(at: 1); NSApp.sendAction(cuts.action!, to: cuts.target, from: cuts)
        try expect(!openedPanel && model.generationOptions.cuts == .file(nil),
                   "Choosing TXT/EDL reveals its required loader without opening a file dialog")
        try await waitUntil { controlElement(host, title: "Cuts file") != nil }
        model.loadProRes(movie)
        try await waitUntil { popups(host).contains { $0.titleOfSelectedItem == movie.lastPathComponent } }
        try expect(popups(host).allSatisfy { host.convert($0.bounds, from: $0).maxX <= host.bounds.maxX },
                   "Generate selectors fit the 340-point column, including an explicitly loaded ProRes filename")
        model.base = movie
        try await waitUntil { popups(host).contains { $0.titleOfSelectedItem == movie.lastPathComponent && !$0.isEnabled } }
        try expect(!popups(host).contains { $0.itemTitles.contains("Render new") },
                   "A Base that is already ProRes is shown in a fixed selector without an unsupported re-encode option")
    }
}
