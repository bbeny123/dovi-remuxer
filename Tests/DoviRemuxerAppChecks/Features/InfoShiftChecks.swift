import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfoShift(context: RemuxModel, root: URL, fixture: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Shift check requires tools") }
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        let runner = ToolRunner(timeout: 30)
        let repeated = try service.sync(fixture, baseFrames: 25, shift: 0, runner: runner)
        let cleared = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-24":false}}"#.utf8), runner: runner)
        let cuts = try service.edit(cleared, json: Data(#"{"scene_cuts":{"0-0":true,"5-5":true,"12-12":true,"20-20":true}}"#.utf8), runner: runner)
        let shifted = try service.sync(cuts, baseFrames: 25, shift: -2, runner: runner)
        let base = root.appendingPathComponent("Shift Base.bin"), donor = root.appendingPathComponent("Shift Donor.bin")
        try FileManager.default.copyItem(at: cuts, to: base)
        try FileManager.default.copyItem(at: shifted, to: donor)
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.options.fps = "24"
        hybrid.calculateShift(full: true, context: context, queue: queue)
        try expect(!queue.jobs.isEmpty, "Shift calculation was queued")
        hybrid.setShift(9, session: context.session)
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.last?.status == .done && hybrid.options.sync == .manual && hybrid.options.shift == 9,
                   "A queued shift result preserves a newer manual choice")
        hybrid.calculateShift(full: true, context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        try expect(hybrid.options.sync == .auto && hybrid.detectedShift == 2,
                   "An explicitly requested calculation still replaces an unchanged manual choice")
        context.session.rememberManualShift(2, a: base, b: donor)
        hybrid.synchronizeSources(context)
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 2,
                   "A manual shift from another workspace is restored even when its value matches the previous automatic result")
        context.session.rememberManualShift(nil, a: base, b: donor)
        context.session.rememberShift(2, a: base, b: donor)
        hybrid.synchronizeSources(context)
        try expect(hybrid.options.sync == .auto && hybrid.detectedShift == 2,
                   "Returning to automatic shift with the same value also restores its mode")
        try Data(contentsOf: donor).write(to: donor, options: .atomic)
        try expect(hybrid.detectedShift == nil, "A completed Auto shift cannot survive a same-path source replacement")
        hybrid.synchronizeSources(context)
        try expect(hybrid.detectedShift == nil && context.session.shift(base, donor) == nil,
                   "Session synchronization preserves the invalidation for replacement sources")
        let prepared = HybridModel(configuration: context.configuration)
        prepared.load(base: base, donor: donor, context: context)
        try await waitUntil { !prepared.busy }
        prepared.setOperation(.transfer); prepared.options.output = .rpu
        prepared.options.fix.l5Mode = .manual; prepared.options.fix.fixL6 = false
        prepared.prepare(context: context, queue: queue)
        try await waitUntil { !prepared.analyzing }
        try expect(prepared.prepared?.automaticShift == 2 && prepared.detectedShift == 2 && context.session.shift(base, donor) == 2,
                   "Hybrid preparation publishes actual alignment consistently for later Generate and Info")
        var known = prepared.resolvedOptions()
        known.automaticShift = 0
        let plan = try HybridPlan(base: base, donor: donor, options: known)
        let zero = try plan.prepare(service: service, runner: runner)
        try expect(zero.shift == 0 && zero.automaticShift == 0 && zero.matches == nil,
                   "Hybrid uses an explicitly calculated Auto zero without replacing it with a new alignment")
        let unused = root.appendingPathComponent("Unused donor.hevc")
        try FileManager.default.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: unused)
        hybrid.load(base: base, donor: unused, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.base); hybrid.options.output = .rpu
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.fixL6 = false
        hybrid.setSync(.auto, session: context.session)
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.prepared != nil && service.cachedExtraction(unused) == nil,
                   "Base-only preparation does not wait for or extract an unused Donor RPU")
        try expect(context.session.shift(base, unused) == nil && hybrid.prepared?.automaticShift == nil,
                   "An unused Donor's default zero is not shared as an automatic alignment")
        try await checkSampleShift(context: context, root: root, cuts: cuts, shifted: shifted)
        try await checkPartialShiftWarning(context: context, root: root, cuts: cuts, cleared: cleared)
        try await checkShiftSessionChanges(context: context, root: root, cuts: cuts, shifted: shifted)
        try await checkShiftOriginalFallback(context: context, root: root, cuts: cuts, shifted: shifted)
    }

    @MainActor private static func checkSampleShift(context: RemuxModel, root: URL, cuts: URL, shifted: URL) async throws {
        let base = root.appendingPathComponent("Sample shift Base.bin"), donor = root.appendingPathComponent("Sample shift Donor.bin")
        try FileManager.default.copyItem(at: cuts, to: base)
        try FileManager.default.copyItem(at: shifted, to: donor)
        let info = InfoModel(configuration: context.configuration), queue = JobQueue(), session = SourceSession()
        info.setInputs([base, donor], session: session)
        info.tab = .cuts; info.fps = "24"; info.sampleSeconds = 0.97
        info.extractRPU(context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        info.perform(.cuts, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.resolvedShift == 2 && !info.analysisShiftUsesFallback(donor), "Info aligns the sample: \(info.error ?? info.status)")
        info.restoreShifts(session)
        try expect(info.resolvedShift == 2 && session.shift(base, donor) == nil, "A sample shift stays in Info and is not shared as the full-video shift")
        info.sampleSeconds = nil
        try expect(info.resolvedShift == nil, "A sample shift is not shown for the full videos")
        info.perform(.cuts, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(session.shift(base, donor) == 2, "Info shares the shift of the full videos")
    }

    @MainActor private static func checkPartialShiftWarning(context: RemuxModel, root: URL, cuts: URL, cleared: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Shift check requires tools") }
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        let partial = try service.edit(cleared, json: Data(#"{"scene_cuts":{"2-2":true,"7-7":true,"16-16":true,"22-22":true}}"#.utf8), runner: ToolRunner(timeout: 30))
        let base = root.appendingPathComponent("Partial shift Base.bin"), donor = root.appendingPathComponent("Partial shift Donor.bin")
        try FileManager.default.copyItem(at: cuts, to: base)
        try FileManager.default.copyItem(at: partial, to: donor)
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.transfer); hybrid.options.output = .rpu
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.fixL6 = false
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        let warning = "Only 3 of 4 cuts match. Base and Donor may be different versions."
        try expect(hybrid.detectedShift == 2 && hybrid.shiftWarning == warning, "Hybrid reports an automatic shift with a partial match")
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.shiftWarning == warning, "Reusing the shift keeps its warning")
        let reopened = HybridModel(configuration: context.configuration)
        reopened.load(base: base, donor: donor, context: context)
        try await waitUntil { !reopened.busy }
        try expect(reopened.detectedShift == 2 && reopened.shiftWarning == warning, "Returning to the same pair restores the warning")
        hybrid.setShift(2, session: context.session)
        try expect(hybrid.shiftWarning == nil, "A manual shift needs no automatic match warning")
    }

    @MainActor private static func checkShiftOriginalFallback(context: RemuxModel, root: URL, cuts: URL, shifted: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Shift check requires tools") }
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL), runner = ToolRunner(timeout: 30)
        let base = root.appendingPathComponent("Fallback Base.hevc"), donor = root.appendingPathComponent("Fallback Donor.hevc")
        for (source, metadata) in [(base, cuts), (donor, shifted)] {
            try service.inject(metadata, into: root.appendingPathComponent("replacement2.hevc"), output: source, source: source, runner: runner)
            _ = try service.extract(source, runner: runner)
            let invalid = root.appendingPathComponent(try TemporaryStorage.originalName(source))
            try Data("Invalid borrowed Original".utf8).write(to: invalid)
        }
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.options.fps = "24"
        hybrid.calculateShift(full: true, context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.last?.status == .done && hybrid.detectedShift == 2,
                   "Full shift skips invalid borrowed Originals and uses the valid cached Base and Donor metadata")
    }

    @MainActor private static func checkShiftSessionChanges(context configured: RemuxModel, root: URL, cuts: URL, shifted: URL) async throws {
        try await concurrently(["source", "tools", "location"]) { change in
            let directory = root.appendingPathComponent("shift-session-" + change)
            let (context, gate) = try gatedModel(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let base = directory.appendingPathComponent("Base.bin"), donor = directory.appendingPathComponent("Donor.bin")
            try FileManager.default.copyItem(at: cuts, to: base)
            try FileManager.default.copyItem(at: shifted, to: donor)
            let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
            hybrid.load(base: base, donor: donor, context: context)
            try await waitUntil { !hybrid.busy }
            hybrid.options.fps = "24"; hybrid.setShift(9, session: context.session)
            hybrid.calculateShift(full: true, context: context, queue: queue)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            switch change {
            case "source":
                let previous = try FileStamp(donor)
                try Data(contentsOf: donor).write(to: donor, options: .atomic)
                try expect(try FileStamp(donor) != previous, "The source was replaced while its alignment was in flight")
            case "tools": context.tools = try Tools(configuration: context.configuration)
            case "location": context.configuration.rpuLocation = context.configuration.rpuLocation == .temp ? .source : .temp
            default: preconditionFailure("Unknown shift session change")
            }
            gate.release()
            try await waitUntil { !queue.hasWork }
            let savedManual: Int? = change == "source" ? nil : 9
            try expect(queue.jobs.last?.status == .done && hybrid.detectedShift == nil && context.session.manualShift(base, donor) == savedManual
                       && hybrid.options.sync == .manual && hybrid.options.shift == 9,
                       "Queued work completes without publishing alignment from obsolete \(change)")
            hybrid.calculateShift(full: true, context: context, queue: queue)
            try await waitUntil { !queue.hasWork }
            try expect(queue.jobs.last?.status == .done && hybrid.options.sync == .auto && hybrid.detectedShift == 2,
                       "Explicit shift retry uses current \(change)")
        }
    }
}
