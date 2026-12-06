import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkReportFrameTransition(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), info = InfoModel(), queue = JobQueue()
        let reference = root.appendingPathComponent("Report Reference.bin")
        let first = root.appendingPathComponent("Report First.bin")
        let second = root.appendingPathComponent("Report Second.bin")
        let rpu = try Data(contentsOf: RPUFixtures.file("profile8.bin"))
        for source in [reference, first, second] { try rpu.write(to: source) }

        info.setInputs([reference, first], session: context.session)
        info.refresh(context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.reports.count == 2, "The original pair has two reports")

        info.removeComparisonInput(first, session: context.session)
        info.setInputs([second], session: context.session)
        info.selectAnalysisSource(second)
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        let reports = info.reports
        try expect(reports.count == 2 && info.analysisInputs == [reference, second], "The new pair has two reports")

        info.showingFrame = true
        info.frameIndex = 0
        info.setShift("0", session: context.session)
        info.refresh(context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.frameReports.count == 2 && info.reports == reports, "Opening Frame keeps the new pair's reports after automatic refresh")

        try rpu.write(to: second, options: .atomic)
        info.refresh(context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.frameReports.count == 2 && info.reports.isEmpty, "Replacing a file at the same path invalidates its old report")
        print("PASS: delayed automatic refresh preserves reports for the new pair and detects later file replacement")
    }

    @MainActor static func checkReportExtractionRace(root: URL, movie: URL) async throws {
        let context = RemuxModel(), info = InfoModel(), queue = JobQueue()
        var configuration = context.configuration
        configuration.tempDirectory = root.appendingPathComponent("report-cache-race").path
        configuration.findRPUAtSource = false; configuration.findRPUInOutput = false
        configuration.tools["mediainfo"] = root.appendingPathComponent("gate-mediainfo.py").path
        context.configuration = configuration; context.tools = try Tools(configuration: configuration)
        context.directories.info.workingPath = configuration.tempDirectory
        let hold = root.appendingPathComponent("report.hold"), started = root.appendingPathComponent("report.started")
        defer { try? FileManager.default.removeItem(at: hold); context.cancelLightOperations() }
        info.setInputs([movie], session: context.session); info.sampleSeconds = 0.2
        try Data().write(to: hold)
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { FileManager.default.fileExists(atPath: started.path) }
        let service = context.rpuServiceFor(context.tools!, temp: try context.directories.info.workingDirectory)
        _ = try await Task.detached { try service.extract(movie, sampleSeconds: 0.2, runner: ToolRunner()) }.value
        try FileManager.default.removeItem(at: hold)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.reports.first?.contains("Frames:") == true,
                   "A report picks up RPU that became available during MediaInfo without publishing a stale placeholder")
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.reports.first?.contains("Frames:") == true,
                   "RPU extracted during MediaInfo cannot poison the ready-RPU report cache with a missing-RPU placeholder")
        let commands = context.logs.filter { $0.level == .command }.count
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(context.logs.filter { $0.level == .command }.count == commands,
                   "A completed ready-RPU report is still reused without external commands")
        print("PASS: report cache stays valid when RPU extraction finishes during MediaInfo")
    }
}
