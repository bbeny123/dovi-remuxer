import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkDonorShiftActions(context: RemuxModel, root: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Shift check needs tools") }
        var config = context.configuration; config.tempDirectory = root.appendingPathComponent("shift-actions").path
        let local = RemuxModel(); local.configuration = config; local.tools = tools
        let service = local.rpuServiceFor(tools, temp: config.tempURL), runner = ToolRunner(timeout: 30)
        let fixture = try RPUFixtures.file("profile8.bin")
        let repeated = try service.sync(fixture, baseFrames: 25, shift: 0, runner: runner)
        let rpu = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-24":false}}"#.utf8), runner: runner)
        let cuts = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-0":true,"5-5":true,"12-12":true,"20-20":true}}"#.utf8), runner: runner)
        let shifted = try service.sync(cuts, baseFrames: 25, shift: -2, runner: runner)
        let base = root.appendingPathComponent("Shift Base.hevc"), donor = root.appendingPathComponent("Shift Donor.hevc")
        for (file, metadata) in [(base, cuts), (donor, shifted)] {
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-r", metadata.path, "-o", file.path, root.appendingPathComponent("replacement2.hevc").path]), job: "Shift fixture", stage: "Fixture")
            _ = try service.extract(file, runner: runner)
        }
        let hybrid = HybridModel(configuration: config), queue = JobQueue()
        hybrid.setOperation(.generateTransfer)
        hybrid.load(base: base, donor: donor, context: local)
        try await waitUntil { !hybrid.busy }
        hybrid.setShift(7, session: local.session)
        let before = local.logs.count
        hybrid.calculateShift(full: false, context: local, queue: queue)
        try await waitUntil { !queue.hasWork && hybrid.detectedShift == 2 }
        try expect(hybrid.options.sync == .auto && local.session.manualShift(base, donor) == nil,
                   "Quick shift replaces a previous manual value with the calculated alignment")
        try expect(!local.logs.dropFirst(before).contains { $0.level == .command && $0.tool == "ffmpeg" },
                   "Quick shift prefers an existing full Donor RPU without extracting a sample")
        let sampledDonor = root.appendingPathComponent("Shift Sample Donor.hevc")
        try FileManager.default.copyItem(at: donor, to: sampledDonor)
        hybrid.setDonor(sampledDonor, context: local)
        try await waitUntil { !hybrid.busy }
        hybrid.calculateShift(full: false, context: local, queue: queue)
        try await waitUntil { !queue.hasWork && hybrid.detectedShift == 2 }
        try expect(service.cachedExtraction(sampledDonor) == nil,
                   "A successful Quick shift sample never marks full Donor RPU as available")
        hybrid.setDonor(donor, context: local)
        try await waitUntil { !hybrid.busy }
        hybrid.calculateShift(full: false, context: local, queue: queue)
        try await waitUntil { !queue.hasWork && hybrid.detectedShift == 2 }
        hybrid.setDonor(sampledDonor, context: local)
        try await waitUntil { !hybrid.busy }
        _ = try service.extract(sampledDonor, runner: runner)
        hybrid.setShift(7, session: local.session)
        hybrid.refreshFullShift(context: local)
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 7, "Arrival of full RPU preserves a manual shift")
        hybrid.setSync(.auto, session: local.session)
        hybrid.refreshFullShift(context: local)
        try expect(hybrid.detectedShift == nil && local.session.shift(base, sampledDonor) == nil,
                   "Arrival of full RPU discards the provisional prefix estimate before automatic preparation")
        hybrid.setOperation(.transfer); hybrid.options.output = .rpu; hybrid.options.fix.l5Mode = .keep
        // The extraction above can still publish its RPU revision and make the first preview obsolete.
        for _ in 0..<2 where hybrid.prepared == nil {
            await hybrid.refresh(context: local)
            try await waitUntil { !hybrid.analyzing }
        }
        try expect(hybrid.prepared != nil && hybrid.detectedShift == 2, "Automatic preview detects the shift from full RPUs: \(hybrid.error ?? hybrid.status)")
        await hybrid.refresh(context: local)
        try expect(!hybrid.analyzing && hybrid.prepared != nil, "A shift found by the preview does not start a second preview")
        hybrid.setOperation(.generateTransfer)
        hybrid.calculateShift(full: true, context: local, queue: queue)
        try await waitUntil { !queue.hasWork && service.cachedExtraction(sampledDonor) != nil }
        try expect(hybrid.detectedShift == 2, "Full shift extracts full Donor metadata and keeps the same frame convention")
        hybrid.setDonor(root.appendingPathComponent("A.2024.mkv"), context: local)
        try await waitUntil { !hybrid.busy }
        hybrid.options.output = .mp4; hybrid.options.fix.l5Mode = .manual
        hybrid.generationOptions.mastering = .p3_1000
        // The L6 preview finds that Donor has no RPU, which makes the first preview obsolete.
        for _ in 0..<2 where hybrid.generationPrepared == nil {
            await hybrid.refresh(context: local)
            try await waitUntil { !hybrid.analyzing }
        }
        try expect(hybrid.generationPrepared != nil, "Generate becomes ready with a Donor without RPU: \(hybrid.error ?? hybrid.status)")
        hybrid.showDonor = true
        guard let audio = hybrid.tracks.firstIndex(where: { $0.kind == .audio && !$0.selected }) else { throw DoviRemuxerError("Missing deselected Donor audio") }
        hybrid.tracks[audio].selected = true
        await hybrid.refresh(context: local)
        try await waitUntil { !hybrid.analyzing && hybrid.generationPrepared == nil && hybrid.error != nil }
        try expect(!hybrid.canRun(context: local) && hybrid.donorTimingNeeded && !hybrid.donorRPUTimingNeeded,
                   "Selecting Donor audio re-evaluates Generate timing and blocks Run until shift is resolved")
        hybrid.setShift(0, session: local.session)
        await hybrid.refresh(context: local)
        try await waitUntil { !hybrid.analyzing && hybrid.generationPrepared != nil }
        try expect(hybrid.detectedShift == nil && local.session.manualShift(base, hybrid.donor!) == 0,
                   "Preparing a manual shift never publishes it as an automatic result")
        hybrid.setSync(.auto, session: local.session)
        await hybrid.refresh(context: local)
        try await waitUntil { !hybrid.analyzing && hybrid.generationPrepared == nil && hybrid.error != nil }
        try expect(try hybrid.generatePlan.get().options.donorShift == nil && !hybrid.canRun(context: local),
                   "Returning to Auto requires Quick/Full/manual when no real automatic alignment exists")
        hybrid.setShift(0, session: local.session)
        hybrid.tracks[audio].selected = false
        await hybrid.refresh(context: local)
        try await waitUntil { !hybrid.analyzing && hybrid.generationPrepared != nil }
        try expect(!hybrid.donorTimingNeeded && hybrid.generationPrepared?.donorShift == nil,
                   "Deselecting Donor audio removes its timing dependency while retaining the manual pair value")
        print("PASS: Quick/Full shift, full-RPU preference, sample separation and explicit manual replacement")
    }
    @MainActor static func checkReplacementCancellation(context: RemuxModel, root: URL, rpu: URL) async throws {
        let local = RemuxModel()
        var configuration = context.configuration
        configuration.tempDirectory = root.appendingPathComponent("replacement-cancellation").path
        configuration.tools["ffprobe"] = root.appendingPathComponent("gate-ffprobe.py").path
        local.configuration = configuration; local.tools = try Tools(configuration: configuration)
        let hold = root.appendingPathComponent("probe.hold"), started = root.appendingPathComponent("probe.started")
        // A fresh path ensures this cancellation check starts a process instead of reusing metadata.
        let replacement = root.appendingPathComponent("Replacement cancellation.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: replacement)
        defer { try? FileManager.default.removeItem(at: hold); local.cancelLightOperations() }
        let hybrid = HybridModel(configuration: configuration)
        let donor = root.appendingPathComponent("cancellation-donor.bin")
        try FileManager.default.copyItem(at: rpu, to: donor)
        hybrid.load(base: rpu, donor: donor, context: local)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.transfer)
        hybrid.options.output = .rpu
        hybrid.prepare(context: local)
        try expect(hybrid.analyzing, "Hybrid preparation starts before its input is replaced")
        try Data().write(to: hold)
        hybrid.load(base: replacement, donor: nil, context: local)
        try await waitUntil { !hybrid.analyzing && FileManager.default.fileExists(atPath: started.path) }
        local.analysis.cancel()
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.sourceIssues[replacement] != nil && hybrid.prepared == nil
                   && local.analysis.reads[replacement]?.status == .failed,
                   "Obsolete Hybrid preparation cannot disable cancellation of replacement metadata")
        try FileManager.default.removeItem(at: hold); try FileManager.default.removeItem(at: started)

        let generate = HybridModel(configuration: configuration)
        generate.setOperation(.generateInject)
        generate.setBase(root.appendingPathComponent("generate.mov"), context: local)
        try await waitUntil { !generate.busy }
        let cuts = root.appendingPathComponent("replacement-cuts.txt")
        try "0\n2\n4\n".write(to: cuts, atomically: true, encoding: .utf8)
        generate.generationOptions.mastering = .p3_1000; generate.generationOptions.cuts = .file(cuts)
        generate.options.fix.l5Mode = .manual
        generate.prepare(context: local)
        try expect(generate.analyzing, "Generate preparation starts before its input is replaced")
        try Data().write(to: hold)
        local.analysis.retry(replacement, context: local)
        generate.setBase(replacement, context: local)
        try await waitUntil { !generate.analyzing && FileManager.default.fileExists(atPath: started.path) }
        local.analysis.cancel()
        try await waitUntil { !generate.busy }
        try expect(generate.sourceIssues[replacement] != nil && generate.generationPrepared == nil
                   && local.analysis.reads[replacement]?.status == .failed,
                   "Obsolete Generate preparation cannot disable cancellation of replacement metadata")
        try expect(local.lightRunners.isEmpty && local.lightInputs.isEmpty,
                   "Replacement cancellation releases every registered lightweight process and source lease")
        print("PASS: replacing Hybrid/Generate sources cancels obsolete analysis and preserves cancellation of the new read")
    }
}
