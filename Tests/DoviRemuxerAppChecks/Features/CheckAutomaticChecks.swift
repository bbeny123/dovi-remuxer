import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAutomaticChecks(context configured: RemuxModel, root: URL, source: URL) async throws {
        try await checkBackgroundChecks(context: configured, root: root, source: source)
        let context = auditContext(configured), info = InfoModel()
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        let raw = ["Inherited A.bin", "Inherited B.bin", "Direct.bin"].map { root.appendingPathComponent($0) }
        for file in raw { try FileManager.default.copyItem(at: fixture, to: file) }
        context.session.add(Array(raw.prefix(2))); info.inherit(context.session); info.tab = .check
        info.check.refresh(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy && info.check.outcomes.count == 2 }
        try expect(raw.prefix(2).allSatisfy { info.check.outcomes[$0]?.rpuUnchecked == true } && context.logs.allSatisfy { $0.level != .command },
                   "Inherited raw RPU is reported as unchecked without launching dovi_tool")
        if case .report(let report) = info.check.outcomes[raw[0]] {
            try expect(report.video.isEmpty && report.cm.isEmpty && report.audio.isEmpty && report.duration == nil,
                       "An uninspected raw RPU has only its known size, without placeholder metadata")
        }
        try await checkApplicableSections(info: info, context: context, source: raw[0], compact: [.audio, .subtitles, .names], pendingRPU: true)
        info.check.selected = raw[1]
        try expect(info.acceptDrop([raw[0]], session: context.session), "An already shared source can be explicitly added in Check")
        info.check.refresh(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy }
        try expect(info.check.outcomes[raw[0]]?.rpuUnchecked == false && info.check.outcomes[raw[1]]?.rpuUnchecked == true,
                   "Direct addition authorizes only that source's existing RPU, even when it was already on the list")
        let beforeSelection = context.logs.filter { $0.level == .command }.count
        info.check.selected = raw[1]; info.check.refresh(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy }
        try expect(context.logs.filter { $0.level == .command }.count == beforeSelection,
                   "Changing the Check preview cannot launch external RPU checks")
        let service = context.rpuServiceFor(context.tools!, temp: try context.directories.info.workingDirectory)
        _ = try service.summary(raw[1], runner: ToolRunner())
        _ = try service.exportMetadata(raw[1], types: RPUExport.allCases, runner: ToolRunner())
        info.check.refresh(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy && info.check.outcomes[raw[1]]?.rpuUnchecked == false }
        try expect(context.logs.filter { $0.level == .command }.count == beforeSelection,
                   "Metadata produced elsewhere completes pending checks from cache without a tool pass")
        try expect(info.acceptDrop([raw[2]], session: context.session), "Direct Check accepts new RPU inputs")
        info.check.refresh(info.comparisonSources, context: context)
        try await waitUntil { !info.check.busy && info.check.outcomes[raw[2]] != nil }
        try expect(info.check.outcomes[raw[2]]?.rpuUnchecked == false && !info.check.needsRPUCheck(raw[2]),
                   "A completed check with findings does not keep requesting RPU checks")
        let selected = info.check.selected
        info.check.perform([raw[0]], context: context)
        try await waitUntil { !info.check.busy }
        try expect(info.check.selected == selected, "Checking one source does not open its preview")

        let (queued, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("check-shared-queue"))
        defer { gate.release(); queued.analysis.cancel() }
        let videos = ["Check A.mkv", "Check B.mkv", "Check C.mkv"].map { root.appendingPathComponent($0) }
        for file in videos { try FileManager.default.copyItem(at: source, to: file) }
        queued.session.add(Array(videos.prefix(2)))
        queued.analysis.synchronize(queued, preferred: [], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        let check = CheckModel()
        check.refresh(Array(videos.prefix(2)), context: queued)
        queued.session.add([videos[2]])
        queued.analysis.synchronize(queued, preferred: [], loadAllReports: false)
        check.refresh(videos, context: queued)
        func probes() -> [LogEvent] { queued.logs.filter { $0.level == .command && $0.message.contains("-of json") } }
        try expect(probes().count == 1, "Check waits for shared acquisition instead of jumping the metadata queue")
        check.cancel()
        try await waitUntil { !check.busy }
        try expect(queued.analysis.busy, "Cancelling Check releases its waiter while shared analysis continues")
        gate.release()
        try await waitUntil { !queued.analysis.busy }
        check.refresh(videos, context: queued)
        try await waitUntil { !check.busy && check.outcomes.count == 3 }
        try expect(videos.allSatisfy { !check.queuedRPUCheck($0) }, "Automatic cached checks remain available after cancellation")
        check.perform(videos, context: queued)
        try await waitUntil { !check.busy && check.outcomes.count == 3 }
        try expect(probes().count == 3 && videos.allSatisfy {
            guard case .report(let report) = check.outcomes[$0] else { return false }
            return report.noRPU && !report.rpuUnchecked
        }, "All source checks reuse one shared ffprobe per source and confirm non-HEVC has no RPU")
        let containerInfo = InfoModel()
        containerInfo.inherit(queued.session)
        try await checkApplicableSections(info: containerInfo, context: queued, source: videos[0], compact: [])
        let prores = root.appendingPathComponent("generate.mov")
        queued.session.add([prores]); containerInfo.inherit(queued.session)
        try await checkApplicableSections(info: containerInfo, context: queued, source: prores, compact: [.subtitles])

        print("PASS: shared whole-list Check, cache-only navigation, direct imports, complete cached findings, cancellation and explicit retry")
    }

    @MainActor private static func checkApplicableSections(info: InfoModel, context: RemuxModel, source: URL, compact: Set<CheckGroup>, pendingRPU: Bool = false) async throws {
        info.check.selected = source
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = NSHostingView(rootView: CheckView(info: info, context: context, queue: JobQueue()))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return !info.check.busy && controlElement(window.contentView!, title: compact.contains(.audio) ? "No container tracks" : "No RPU in this source") != nil
        }
        for group in [CheckGroup.audio, .subtitles, .names] {
            let expandable = controlElement(window.contentView!, title: "Check section: " + group.title) != nil
            try expect(expandable != compact.contains(group), "Only sections that apply to the source type can expand: \(source.lastPathComponent), \(group)")
        }
        try expect((controlElement(window.contentView!, title: "Check section: Dolby Vision / RPU") != nil) == pendingRPU,
                   "Pending RPU checks stay expandable; confirmed non-DV sources retain their static summary")
        if compact.contains(.subtitles) {
            try expect(controlElement(window.contentView!, title: "Requires MKV / MP4") != nil
                       && controlElement(window.contentView!, title: "Refresh subtitles") == nil,
                       "Inapplicable sections explain their format requirement without exposing refresh actions")
        }
    }

    @MainActor private static func checkBackgroundChecks(context configured: RemuxModel, root: URL, source: URL) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("background-checks"))
        let info = InfoModel(), navigation = CheckNavigation(), queue = JobQueue()
        let first = root.appendingPathComponent("Background A.mkv"), second = root.appendingPathComponent("Background B.mkv")
        for input in [first, second] { try FileManager.default.copyItem(at: source, to: input) }
        let subtitle = root.appendingPathComponent("Background A.en.srt")
        try "1\n00:00:00,000 --> 00:00:00,300\n<i>Nearby subtitle</i>\n\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let raw = root.appendingPathComponent("Background.bin")
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        try FileManager.default.copyItem(at: fixture, to: raw)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { gate.release(); context.analysis.cancel(); info.check.cancel(); window.contentView = nil; window.close() }
        window.contentView = NSHostingView(rootView: AppView(model: context, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), info: info))
        context.session.add([first, raw])
        window.contentView?.layoutSubtreeIfNeeded()
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.session.add([second])
        gate.release()
        try await waitUntil { !context.analysis.busy && !info.check.busy && info.check.outcomes.count == 3 }
        guard case .report(let initial) = info.check.outcomes[first] else { throw DoviRemuxerError("Missing background Check report") }
        try expect(navigation.section == .remux && initial.externalSubtitles?.map(\.source) == [subtitle]
                   && initial.findings.contains { $0.rule == .subtitleSyntax && $0.status == .ok },
                   "Shared analysis checks container rules and nearby SRT while Remux is visible")
        try expect(info.check.outcomes[raw]?.rpuUnchecked == true && !context.logs.contains { $0.level == .command && $0.tool == "dovi_tool" },
                   "Background Check leaves an uncached RPU unchecked without launching dovi_tool")
        let probes = context.logs.filter { $0.level == .command && $0.tool == gate.wrapper.lastPathComponent }
        try expect(probes.count == 2, "Background Check shares one probe per movie, including sources appended during analysis; got \(probes.count)")
        for section in [AppSection.export, .hybrid] {
            navigation.section = section
            window.contentView?.layoutSubtreeIfNeeded()
            try await waitUntil { !context.analysis.busy && !info.check.busy }
        }
        let retry = root.appendingPathComponent("Background retry.hevc")
        try FileManager.default.copyItem(at: root.appendingPathComponent("replacement.HEVC"), to: retry)
        let wrapper = try String(contentsOf: gate.wrapper, encoding: .utf8)
        try "#!/bin/sh\nexit 2\n".write(to: gate.wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
        context.session.add([retry])
        try await waitUntil { if case .failure = info.check.outcomes[retry] { return !info.check.busy && !context.analysis.busy }; return false }
        try wrapper.write(to: gate.wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
        context.analysis.retry(retry, context: context)
        try await waitUntil { if case .report = info.check.outcomes[retry] { return !info.check.busy && !context.analysis.busy }; return false }
        context.configuration.check.setEnabled(.filename, false)
        try await waitUntil {
            guard case .report(let report) = info.check.outcomes[first] else { return false }
            return !info.check.busy && report.findings.contains { $0.rule == .filename && $0.status == .skipped }
        }
        guard case .report(let ready) = info.check.outcomes[first] else { throw DoviRemuxerError("Missing updated background Check report") }
        let commands = context.logs.filter { $0.level == .command }.count
        func checkTabVisible(_ view: NSView) -> Bool {
            if let picker = view as? NSSegmentedControl, picker.selectedSegment >= 0,
               picker.label(forSegment: picker.selectedSegment) == "Check" { return true }
            return view.subviews.contains(where: checkTabVisible)
        }
        info.tab = .check; navigation.section = .info
        try await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return checkTabVisible(window.contentView!) && !info.check.busy
        }
        guard case .report(let reused) = info.check.outcomes[first] else { throw DoviRemuxerError("Missing reused Check report") }
        try expect(reused.checkedAt == ready.checkedAt && context.logs.filter { $0.level == .command }.count == commands,
                   "Entering Check reuses the background report without running checks or tools again")
        print("PASS: background Check across Remux/Export/Hybrid, shared probes, SRT rules, queued additions and cached Check entry")
    }
}
