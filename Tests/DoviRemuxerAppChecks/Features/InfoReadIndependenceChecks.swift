import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfoReadIndependence(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default, queue = JobQueue()
        let reportFolder = root.appendingPathComponent("info-report-independence")
        let (reportContext, reportGate) = try gatedModel(configured, tool: "mediainfo", root: reportFolder)
        defer { reportGate.release() }
        let source = reportFolder.appendingPathComponent("Bars.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        let report = InfoModel()
        report.setInputs([source], session: reportContext.session)
        report.perform(.report, context: reportContext, queue: queue)
        try await waitUntil { fm.fileExists(atPath: reportGate.entered.path) }
        report.tab = .l5; report.captureIndex = 5
        reportGate.release()
        try await waitUntil { !report.busy }
        try expect(report.reports.count == 1 && report.error == nil, "Choosing an L5 frame keeps a report that is still loading")

        let l5Folder = root.appendingPathComponent("info-l5-independence")
        let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: l5Folder)
        defer { gate.release() }
        let video = l5Folder.appendingPathComponent("Bars.mkv")
        try fm.copyItem(at: source, to: video)
        let info = InfoModel()
        info.setInputs([video], session: context.session)
        info.tab = .l5; info.captureIndex = 10
        info.perform(.capture, context: context, queue: queue)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        info.rememberL5Preview(context: context)
        info.tab = .plots; info.plotTrim = 5; info.frameIndex = 3
        info.tab = .l5; info.prepareL5Preview(context: context)
        gate.release()
        try await waitUntil { !info.busy }
        try expect(info.captured?.seconds == 2 && info.captureError == nil, "Changing Info tabs and plot settings keeps an L5 frame that is still loading")

        // Another tab was open while the next frame finished loading.
        info.captureIndex = 0
        info.perform(.capture, context: context, queue: queue)
        try await waitUntil { !info.busy }
        info.prepareL5Preview(context: context)
        try expect(info.captured?.seconds == 0, "Returning to L5 shows the latest frame, not the previous one")

        info.captureDetected = false; info.area = ActiveArea(top: 9); info.rememberL5Preview(context: context)
        info.prepareL5Preview(context: context)
        try expect(info.area.top == 9 && !info.captureDetected, "Margins typed on an undetected frame survive a tab change")

        let raw = l5Folder.appendingPathComponent("Raw.hevc")
        try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: raw)
        info.setCaptureInput(raw, session: context.session)
        info.perform(.detectL5, context: context, queue: queue)
        try await waitUntil { !info.busy }
        let failed = info.visibleError
        info.tab = .cuts
        try expect(failed != nil && info.visibleError == nil, "An L5 error does not appear in other Info tabs")

        let session = SourceSession(), pair = InfoModel(), a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4")
        pair.setInputs([a, b], session: session)
        session.rememberManualShift(5, a: b, b: a); session.rememberShift(3, a: a, b: b)
        pair.swapInputs(session)
        try expect(session.manualShift(b, a) == nil && session.shift(b, a) == -3 && pair.shift.isEmpty,
                   "Swap inverts the detected shift instead of restoring an old manual shift")
        let (plotContext, plotGate) = try gatedModel(configured, tool: "dovi_tool", root: root.appendingPathComponent("info-plot-independence"))
        defer { plotGate.release() }
        let plots = InfoModel()
        plots.setInputs([try RPUFixtures.file("cmv40_full_rpu.bin")], session: plotContext.session)
        plots.tab = .plots; plots.plotTrim = 0; plots.refresh(context: plotContext, queue: queue)
        try await waitUntil { fm.fileExists(atPath: plotGate.entered.path) }
        plots.tab = .cuts
        plotGate.release()
        try await waitUntil { !plots.busy }
        plots.refresh(context: plotContext, queue: queue)
        try await waitUntil { !plots.busy }
        try expect(plots.plots.count == 1 && plots.cutResults.count == 1 && plots.error == nil, "Cuts opened while a plot is still loading are read once it finishes")
        print("PASS: Info L5 and other reads, errors, margins and shifts stay independent")
    }

    @MainActor static func checkGrowingSourceCheck(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), check = CheckModel(), folder = root.appendingPathComponent("check-growing")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Growing.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        check.retryDelay = 0.25
        let writer = Task.detached {
            let file = try FileHandle(forWritingTo: source)
            try file.seekToEnd()
            while !Task.isCancelled { try file.write(contentsOf: Data([0])); try await Task.sleep(for: .milliseconds(5)) }
        }
        defer { writer.cancel() }
        // AppView refreshes after every check in the same way.
        var checks = 0
        let end = Date().addingTimeInterval(1)
        while Date() < end {
            if !check.busy { check.refresh([source], context: context); if check.busy { checks += 1 } }
            try await Task.sleep(for: .milliseconds(5))
        }
        try expect((1...5).contains(checks), "A growing file is checked again only after a delay, not continuously: \(checks)")
        writer.cancel()
        try await waitUntil {
            if !check.busy { check.refresh([source], context: context) }
            guard case .report(let report) = check.outcomes[source] else { return false }
            return (try? FileStamp(source)) == report.stamp && !check.busy
        }
        print("PASS: Check waits before repeating a growing source and finishes once it is complete")
    }
}
