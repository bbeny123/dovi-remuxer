import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkCheckAvailabilityScope(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured)
        guard let tools = context.tools else { throw DoviRemuxerError("Missing fixture tools") }
        let source = root.appendingPathComponent("Check scope.hevc")
        try FileManager.default.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
        let service = context.rpuServiceFor(tools, temp: try context.directories.info.workingDirectory)
        try await Task.detached {
            do {
                _ = try service.extract(source, sampleSeconds: 0.2, runner: ToolRunner(timeout: 30))
                throw DoviRemuxerError("The Check scope fixture must not have RPU")
            } catch is NoRPUMetadata {}
        }.value
        let info = InfoModel(), queue = JobQueue()
        info.setInputs([source], session: context.session); info.sampleSeconds = 0.2; info.tab = .plots
        let sample = info.rpuAvailabilityRequest(context)
        await info.refreshRPUAvailability(sample, context: context)
        try expect(info.visibleRPUAvailability(sample, queue: queue)[source] == .noDV,
                   "Plots uses the selected sample's confirmed no-RPU result")
        info.tab = .check
        let full = info.rpuAvailabilityRequest(context)
        try expect(info.visibleRPUAvailability(full, queue: queue)[source] == nil,
                   "Changing from a sample to the full input hides the previous sample status")
        await info.refreshRPUAvailability(full, context: context)
        await info.refreshRPUAvailability(sample, context: context)
        try expect(info.visibleRPUAvailability(full, queue: queue)[source] == .missing,
                   "Check still offers full extraction when only a no-RPU sample exists")

        context.configuration.findRPUInOutput = true
        let destination = root.appendingPathComponent("check-scope-output")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let original = destination.appendingPathComponent(try TemporaryStorage.originalName(source))
        let fixture = try RPUFixtures.file("profile8.bin")
        context.directories.info.outputPath = destination.path
        let redirected = info.rpuAvailabilityRequest(context)
        await info.refreshRPUAvailability(redirected, context: context)
        try expect(info.visibleRPUAvailability(redirected, queue: queue)[source] == .missing,
                   "Changing the output directory invalidates the previous RPU scope")
        try FileManager.default.copyItem(at: fixture, to: original)
        info.extractRPU([source], context: context, queue: queue)
        let retried = info.rpuAvailabilityRequest(context)
        try expect(redirected != retried && queue.jobs.isEmpty,
                   "A newly available sidecar refreshes the UI without enqueuing a duplicate extraction")
        await info.refreshRPUAvailability(retried, context: context)
        try expect(info.visibleRPUAvailability(retried, queue: queue)[source] == .available,
                   "The new output directory exposes an RPU already on disk")

        let second = root.appendingPathComponent("replacement.HEVC")
        info.setInputs([second], session: context.session)
        await info.refreshRPUAvailability(info.rpuAvailabilityRequest(context), context: context)
        info.removeComparisonInput(source, session: context.session)
        let remaining = info.visibleRPUAvailability(info.rpuAvailabilityRequest(context), queue: queue)
        try expect(remaining.count == 1 && remaining[second] == .missing,
                   "The list drops removed sources from RPU counts before the next scan")
    }

    @MainActor static func checkCheckFreshness(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("check-freshness")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
        for file in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: file) }
        let check = CheckModel()
        check.perform([a, b], context: context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.configuration.check.requireMovieTitle.toggle()
        gate.release()
        try await waitUntil { !check.busy }
        let titleStatus: CheckStatus = context.configuration.check.requireMovieTitle ? .error : .skipped
        try expect(check.outcomes.count == 2 && check.outcomes.values.allSatisfy {
            guard case .report(let report) = $0 else { return false }
            return report.options == context.configuration.check && report.findings.first { $0.rule == .containerTitle }?.status == titleStatus
        }, "Checks awaiting shared metadata evaluate the current settings instead of relabelling older findings")
        check.perform([a, b], context: context)
        try await waitUntil { !check.busy }
        try expect(check.outcomes.count == 2, "Check keeps both reports, including its own no-RPU discoveries")
        context.rpuRevision += 1
        await check.refresh([a, b], context: context)?.value
        try expect(check.outcomes.count == 2 && !check.busy, "An unrelated RPU revision does not invalidate completed reports or trigger another check")
        context.configuration.findRPUAtSource = true
        let original = a.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(a))
        try FileManager.default.copyItem(at: RPUFixtures.file("profile8.bin"), to: original)
        check.selected = b
        await check.refresh([a, b], context: context, automatic: false)?.value
        try expect(check.staleOutcomes[a] != nil && check.staleOutcomes[b] == nil, "The previous report stays visible until the source is checked again")
        try expect(check.outcomes[a] == nil && check.outcomes[b] != nil,
                   "New full RPU invalidates only its source's unselected report, even when automatic checking is off")
        check.perform([a], context: context)
        try await waitUntil { !check.busy }
        guard case .report(let report) = check.outcomes[a] else { throw DoviRemuxerError("A new full RPU must produce a current report") }
        try expect(report.rpuStamp == (try FileStamp(original)) && !report.noRPU,
                   "A valid RPU takes precedence over an earlier no-RPU marker")
        context.configuration.check.requireMovieTitle.toggle()
        check.refresh([a, b], context: context, automatic: false)
        try expect(check.outcomes.isEmpty && check.staleOutcomes.count == 2,
                   "Check setting changes invalidate unselected outcomes without starting work, and the previous reports stay visible")
        let tools = context.tools
        context.tools = nil
        check.refresh([a, b], context: context)
        try expect(check.staleOutcomes.isEmpty, "Unavailable tools must not leave previous reports visible indefinitely")
        context.tools = tools

        for rule in CheckRule.allCases where rule.group == .rpu { context.configuration.check.setEnabled(rule, false) }
        check.refresh([a, b], context: context)
        try await waitUntil { !check.busy && check.outcomes.count == 2 }
        try FileManager.default.removeItem(at: original)
        await check.refresh([a, b], context: context, automatic: false)?.value
        try expect(check.outcomes.count == 2 && !check.busy,
                   "Changing an RPU sidecar leaves completed reports intact when the RPU rules are disabled")
    }
}
