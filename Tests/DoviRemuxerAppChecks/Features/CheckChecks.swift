import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkCheckWorkspace(_ info: InfoModel, context: RemuxModel, queue: JobQueue, root: URL,
                                              a: URL, b: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        try await checkAvailabilityAction()
        let invalid = root.appendingPathComponent("Invalid.bin")
        try Data("invalid RPU".utf8).write(to: invalid)
        let remuxLanguages = context.configuration.remux.srtLanguages, checkOptions = context.configuration.check
        context.configuration.remux.srtLanguages = ["jpn"]
        context.configuration.check.subtitleLanguages = ["pol", "eng"]
        defer { context.configuration.remux.srtLanguages = remuxLanguages; context.configuration.check = checkOptions }
        info.clearSources(context.session)
        info.setInputs([a, invalid], session: context.session)
        info.tab = .check
        try expect(info.acceptDrop([b, a], session: context.session) && info.comparisonSources == [a, invalid, b],
                   "Check shares the source list, accepts multiple drops, appends and deduplicates")
        try await select(.info, window: window, navigation: navigation)
        let jobs = queue.jobs.count
        try await waitUntil { !info.check.busy && [a, invalid, b].allSatisfy { info.check.outcomes[$0] != nil } }
        guard case .report(let initial) = info.check.outcomes[a] else { throw DoviRemuxerError("Automatic Check failed") }
        try expect(queue.jobs.count == jobs && initial.findings.contains { $0.rule == .cm && $0.status == .skipped },
                   "Automatic Check avoids the heavy queue and skips unavailable RPU checks")
        try expect(info.check.outcomes[invalid]?.rpuUnchecked == true && info.check.outcomes[b] != nil,
                   "Automatic Check visits the whole list and leaves unverified existing RPU pending")
        info.check.selected = b
        try await waitUntil { !info.check.busy && info.check.outcomes[b] != nil }
        try expect(info.check.outcomes[invalid]?.rpuUnchecked == true, "Selecting another tile cannot start external RPU checks")
        info.check.selected = a
        try await waitUntil { !info.check.busy }
        info.sampleSeconds = 0.1
        info.check.extractRPU([a], context: context, queue: queue)
        info.tab = .information
        try await waitUntil { !info.check.busy && !queue.hasWork }
        try expect(context.rpuAvailability([a], queue: queue)[a] == .noDV,
                   "Only confirmed absence is shown as no DV and is excluded from pending extraction")
        info.check.perform(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy }
        try expect(info.comparisonSources == [a, invalid, b], "Checking a subset preserves the complete source pool")
        guard case .report(let first) = info.check.outcomes[a], case .failure = info.check.outcomes[invalid], case .report = info.check.outcomes[b] else {
            throw DoviRemuxerError("Check must retain successful results and continue after an unreadable source")
        }
        try expect(first.findings.contains { $0.rule == .containerTitle && $0.status == .error }
                   && first.findings.contains { $0.rule == .lossless && $0.status == .info }, "GUI receives fixed severities for title and audio")
        try expect(first.options.subtitleLanguages == ["pol", "eng"], "Check uses its own required languages instead of Remux languages")
        info.tab = .check; info.check.selected = a
        window.setContentSize(NSSize(width: 1050, height: 800))
        try await snapshot(window, name: "info-check-small")
        try await waitUntil { controlElement(window.contentView!, title: "No RPU in this source") != nil }
        try expect(controlElement(window.contentView!, title: "Check section: Dolby Vision / RPU") == nil
                   && controlElement(window.contentView!, title: "Quick Check") == nil,
                   "Confirmed no RPU has one static section summary and the obsolete Quick Check action is gone")
        func clickSectionTitle() async throws {
            try await pressControl("Check section: " + CheckGroup.audio.title, in: window)
        }
        try await clickSectionTitle()
        try await waitUntil { info.check.collapsedGroups.contains(.audio) }
        try await snapshot(window, name: "info-check-collapsed")
        info.check.selected = b
        info.tab = .information
        try await waitUntil { controlElement(window.contentView!, title: "Check section: " + CheckGroup.audio.title) == nil }
        info.tab = .check
        try await waitUntil { controlElement(window.contentView!, title: "Check section: " + CheckGroup.audio.title) != nil }
        try expect(info.check.collapsedGroups.contains(.audio), "Check section expansion survives source and tab changes")
        info.check.selected = a
        window.contentView?.layoutSubtreeIfNeeded()
        try await clickSectionTitle()
        try await waitUntil { !info.check.collapsedGroups.contains(.audio) }
        info.check.selected = invalid
        try await snapshot(window, name: "info-check-error")
        info.removeComparisonInput(invalid, session: context.session)
        info.check.reconcile(info.comparisonSources)
        try expect(info.check.selected == a && info.check.outcomes[invalid] == nil && info.check.outcomes[a] != nil,
                   "Removing a Check source selects a remaining source and preserves its results")
        var savedOptions = context.configuration.check
        savedOptions.setEnabled(.italics, false); savedOptions.subtitleLanguages = ["pol"]
        context.configuration.check = savedOptions
        try expect(context.configuration.remux.srtLanguages == ["jpn"], "Editing Check languages leaves Remux languages unchanged")
        info.tab = .information
        info.tab = .check
        try expect(info.check.outcomes[a] != nil && info.comparisonSources == [a, b], "Switching Check and RPU preserves sources and results")
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        info.clearSources(context.session)
        info.setInputs([fixture], session: context.session); info.check.reconcile(info.comparisonSources)
        try await waitUntil { !info.check.busy }
        let lightJobs = queue.jobs.count
        info.check.perform(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy }
        guard case .report(let raw) = info.check.outcomes[fixture] else { throw DoviRemuxerError("Raw RPU Check failed") }
        try expect(queue.jobs.count == lightJobs && raw.findings.contains { $0.rule == .dv && $0.detail.contains("108 frames") }
                   && raw.findings.contains { $0.rule == .lossless && $0.status == .skipped },
                   "Raw RPU checks are lightweight, ignore sample mode and skip container checks")
        try await snapshot(window, name: "info-check-rpu")
        if let sample {
            let tools = context.tools!
            let movie = root.appendingPathComponent("check-dv.mkv")
            _ = try ToolRunner().run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", sample.path,
                "-t", "2", "-map", "0:v:0", "-c", "copy", movie.path]), job: "fixture", stage: "Check DV")
            info.clearSources(context.session)
            info.setInputs([a, movie], session: context.session)
            info.check.selected = movie
            try await waitUntil {
                guard !info.check.busy, case .report = info.check.outcomes[movie] else { return false }
                return true
            }
            guard case .report(let pending) = info.check.outcomes[movie] else { throw DoviRemuxerError("Missing automatic DV Check") }
            try expect(pending.findings.contains { $0.rule == .cm && $0.status == .skipped }, "DV headers do not trigger full extraction")
            let before = queue.jobs.count
            let checkOutput = context.remux.outputPath.isEmpty ? nil : URL(fileURLWithPath: (context.remux.outputPath as NSString).expandingTildeInPath)
            try expect(context.rpuAvailability([movie], outputDirectory: checkOutput, queue: queue)[movie] == .missing, "A container without extracted RPU is visibly pending")
            info.check.extractRPU([movie, movie], context: context, queue: queue)
            info.check.extractRPU([movie], context: context, queue: queue)
            try expect(queue.jobs.count == before + 1 && queue.jobs.last?.task.kind == "Extract RPU", "Repeated extraction requests share one sequential job")
            try expect(context.rpuAvailability([movie], outputDirectory: checkOutput, queue: queue)[movie] == .extracting,
                       "The active extraction is shown as running and excluded from the missing count")
            let cancelled = root.appendingPathComponent("cancelled-extraction.hevc")
            try Data("placeholder".utf8).write(to: cancelled)
            for _ in 0..<2 {
                try context.extractRPU([cancelled], queue: queue)
                guard let pending = queue.jobs.last, pending.status == .waiting else { throw DoviRemuxerError("Extraction must wait behind the active job") }
                try expect(context.rpuAvailability([cancelled], queue: queue)[cancelled] == .queued, "Waiting extraction is shown in the source list")
                queue.remove(pending)
                try expect(context.rpuAvailability([cancelled], queue: queue)[cancelled] == .missing, "Removing a pending job makes its source eligible for extraction again")
            }
            try expect(queue.jobs.count == before + 1, "Cancelling pending extraction removes it and allows a new request")
            try await waitUntil {
                guard !queue.hasWork, !info.check.busy, case .report(let report) = info.check.outcomes[movie] else { return false }
                return report.findings.contains { $0.rule == .cm && $0.status != .skipped }
            }
            let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
            guard let full = service.cachedExtraction(movie) else { throw DoviRemuxerError("Check did not extract full RPU") }
            let finished: [URL: RPUAvailabilityEntry] = [movie: .missing(queue.jobs.last { $0.status == .done && !$0.rpuExtractionKeys.isEmpty }?.rpuExtractionKeys.first ?? "")]
            try expect(queue.rpuAvailability(finished, outdated: true)[movie] == .extracting && queue.rpuAvailability(finished)[movie] == .missing,
                       "A finished extraction counts as running only until its files are scanned")
            try expect(context.rpuAvailability([movie], queue: queue)[movie] == .available, "A completed full extraction is shown as available")
            try expect(try service.summary(full, runner: ToolRunner()).frames > 5, "Check extracts full RPU even when the global sample is 0.1 seconds")
            info.check.extractRPU(info.comparisonSources, context: context, queue: queue)
            try expect(queue.jobs.count == before + 1 && info.check.outcomes[a] != nil, "Extract all reuses ready/no-DV sources while retaining all automatic source results")
        } else { print("SKIP: Check with real Dolby Vision media requires --sample") }
        window.setContentSize(NSSize(width: 1200, height: 900))
        print("PASS: availability button action/disabled states, whole-list automatic Check, explicit all-source checks, error continuation, full-RPU extraction, deduplication and automatic refresh")
    }

    @MainActor static func checkCheckExtractionScope(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), info = InfoModel()
        guard let tools = context.tools else { throw DoviRemuxerError("Missing extraction tools") }
        let queue = JobQueue(), check = info.check
        let source = root.appendingPathComponent("Check extraction scope.hevc")
        let removed = root.appendingPathComponent("Check removed during extraction.hevc")
        let temp = try context.directories.info.workingDirectory
        let output = context.directories.info.outputDirectory
        let service = context.rpuServiceFor(tools, temp: temp)
        let runner = ToolRunner(timeout: 30)
        let fixture = try RPUFixtures.file("profile8.bin")
        let metadata = try service.sync(fixture, baseFrames: 25, shift: 0, runner: runner)
        try service.inject(metadata, into: root.appendingPathComponent("replacement2.hevc"), output: source, source: source, runner: runner)
        try FileManager.default.copyItem(at: source, to: removed)
        info.setInputs([source, removed], session: context.session)
        check.reconcile(info.comparisonSources)
        try context.extractRPU([source], sample: .duration(0.1), temp: temp, outputDirectory: output, queue: queue)
        guard let sample = queue.jobs.first else { throw DoviRemuxerError("Missing sample extraction") }
        check.extractRPU([source, removed], context: context, queue: queue)
        try expect(queue.jobs.count == 3 && queue.jobs.dropFirst().allSatisfy { $0.status == .waiting }, "Full extractions wait for the sample")
        info.removeComparisonInput(removed, session: context.session)
        var checkedAfterSample: Bool?
        let previousCompletion = sample.completion
        sample.completion = { job in
            previousCompletion?(job)
            if job.status == .done { checkedAfterSample = check.checkingRPU(source) || check.queuedRPUCheck(source) }
        }
        try await waitUntil { !queue.hasWork && !check.busy }
        try expect(checkedAfterSample == false, "The sample finishing must not start a check of the pending full RPU")
        guard case .report(let report) = check.outcomes[source] else { throw DoviRemuxerError("Missing completed full RPU check") }
        try expect(!report.rpuUnchecked && report.rpuStamp != nil, "The full extraction triggers the requested RPU checks")
        try expect(service.cachedExtraction(removed, outputDirectory: output) != nil && check.outcomes[removed] == nil,
                   "Finishing a queued extraction preserves its RPU without starting checks for a removed source")
    }

    @MainActor private static func checkAvailabilityAction() async throws {
        var requests = 0
        let host = NSHostingView(rootView: RPUAvailabilityBadge(state: .missing, extract: { requests += 1 }))
        let window = testWindow(220, 60, content: host)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for state: RPUAvailability in [.missing, .queued, .extracting, .available, .noDV] {
            host.rootView = RPUAvailabilityBadge(state: state, extract: { requests += 1 })
            try await Task.sleep(for: .milliseconds(30)); host.layoutSubtreeIfNeeded()
            click(window, at: NSPoint(x: host.bounds.midX, y: host.bounds.midY))
            try expect(requests == 1, "Only an availability button requiring extraction submits its own source action")
        }
    }
}
