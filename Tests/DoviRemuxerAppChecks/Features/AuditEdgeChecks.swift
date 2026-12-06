import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkClippedSubtitleAnchors(context: RemuxModel, root: URL) async throws {
        let target = root.appendingPathComponent("Clipped target.srt"), reference = root.appendingPathComponent("Clipped reference.srt")
        try "1\n00:00:00,500 --> 00:00:02,000\nTarget\n".write(to: target, atomically: true, encoding: .utf8)
        try "1\n00:00:05,000 --> 00:00:05,200\nReference\n".write(to: reference, atomically: true, encoding: .utf8)
        let model = SubtitleModel()
        _ = model.acceptDrop([target, reference], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        let a = model.target!, b = model.reference!
        model.setShift("-1000", for: a)
        try await waitUntil { !model.busy }
        model.setAnchor(model.left[0], source: a); model.setAnchor(model.right[0], source: b)
        model.alignAnchors(.reference)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-5000" && model.left.first?.start == 0 && model.right.first?.start == 0,
                   "Reference alignment uses the visible clipped target time without dropping the selected cue")
        model.setOffset("-5100", for: b)
        try await waitUntil { !model.busy }
        model.alignAnchors(.target)
        try await waitUntil { !model.busy }
        try expect(a.shift == "-500" && model.left.first?.start == 0 && model.right.first?.start == 0,
                   "Target alignment uses the visible clipped reference time")
    }

    @MainActor static func checkCheckAvailabilityScope(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured)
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

    @MainActor static func checkComparisonShiftRestoration(context: RemuxModel, root: URL) throws {
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4")
        let info = InfoModel(comparison: true), session = info.localSession
        session.rememberShift(7, a: a, b: b)
        info.setInputs([a, b], session: session)
        info.setComparisonBase(b); info.setComparisonBase(a)
        try expect(info.comparisonShifts[b] == nil, "Returning to a comparison Base preserves Auto for calculated timing")
        info.setComparisonShift("9", source: b)
        info.setComparisonBase(b); info.setComparisonBase(a)
        try expect(info.comparisonShifts[b] == "9", "Returning to a comparison Base restores an explicit manual shift")
    }

    @MainActor static func checkCheckFreshness(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("check-freshness")
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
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
        try expect(check.outcomes[a] == nil && check.outcomes[b] != nil,
                   "New full RPU invalidates only its source's unselected report, even when automatic checking is off")
        check.perform([a], context: context)
        try await waitUntil { !check.busy }
        guard case .report(let report) = check.outcomes[a] else { throw DoviRemuxerError("A new full RPU must produce a current report") }
        try expect(report.rpuStamp == (try FileStamp(original)) && !report.noRPU,
                   "A valid RPU takes precedence over an earlier no-RPU marker")
        context.configuration.check.requireMovieTitle.toggle()
        check.refresh([a, b], context: context, automatic: false)
        try expect(check.outcomes.isEmpty, "Check setting changes invalidate unselected outcomes without starting work")

        for rule in CheckRule.allCases where rule.group == .rpu { context.configuration.check.setEnabled(rule, false) }
        check.refresh([a, b], context: context)
        try await waitUntil { !check.busy && check.outcomes.count == 2 }
        try FileManager.default.removeItem(at: original)
        await check.refresh([a, b], context: context, automatic: false)?.value
        try expect(check.outcomes.count == 2 && !check.busy,
                   "Changing an RPU sidecar leaves completed reports intact when the RPU rules are disabled")
    }

    @MainActor static func checkCancelledCheckScope(context configured: RemuxModel, root: URL) async throws {
        guard let tools = configured.tools else { throw DoviRemuxerError("Missing fixture tools") }
        let directory = root.appendingPathComponent("check-cancel-scope")
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
        for file in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: file) }
        let check = CheckModel()
        check.refresh([a, b], context: context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        // A no-DV discovery can arrive before Check publishes its report.
        let service = RPUService(tools: tools, temp: try context.directories.info.workingDirectory, configuration: context.configuration)
        try await Task.detached {
            do { _ = try service.extract(a, allowExtraction: false, runner: ToolRunner(timeout: 30)) }
            catch is NoRPUMetadata { return }
            throw DoviRemuxerError("Cancellation fixture unexpectedly has RPU")
        }.value
        check.cancel()
        try await waitUntil { !check.busy }
        gate.release()
        check.refresh([a, b], context: context)
        try await waitUntil { !check.busy && check.outcomes.count == 2 }
        try expect(!check.checkingRPU(a), "A no-RPU discovery restores available checks without restarting full RPU work")
        check.selected = b
        check.refresh([a, b], context: context)
        try expect(!check.busy && !check.checkingRPU(b) && !check.queuedRPUCheck(b),
                   "Changing the preview does not restart cancelled full checks")
        check.perform([a, b], context: context)
        try await waitUntil { !check.busy }
        try expect(check.outcomes[a] != nil && check.outcomes[b] != nil, "Explicit retry completes the remaining source checks")
    }
}
