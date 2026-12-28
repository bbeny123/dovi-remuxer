import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybrid(_ hybrid: HybridModel, context: RemuxModel, queue: JobQueue, root: URL,
                                      window: NSWindow, navigation: CheckNavigation) async throws {
        guard let source = sample else { print("SKIP: the Hybrid media journey requires --sample with a DV7 MKV"); return }
        guard let tools = context.tools else { throw DoviRemuxerError("Hybrid media checks require tools") }
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        let rpu = try await Task.detached { try service.extract(source, sampleSeconds: 2, runner: ToolRunner()) }.value
        try await checkSharedShifts(context: context, root: root, rpu: rpu)
        context.session.clear(types: InfoModel.types)
        context.session.add([source])
        context.session.setDonor(rpu)
        hybrid.useAutomaticBase(context)
        hybrid.inherit(context)
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.asset?.url == source && hybrid.error == nil, "Hybrid inspects base without extracting full RPU")
        hybrid.setOperation(.transfer)
        hybrid.setSync(.manual, session: context.session); hybrid.setShift(0, session: context.session)
        hybrid.options.output = .mkv; hybrid.options.remux.sampleSeconds = 0.2
        hybrid.options.fix.l5Mode = .keep
        hybrid.outputPath = root.appendingPathComponent("gui-hybrid").path
        try await select(.hybrid, window: window, navigation: navigation)
        hybrid.extractRPU(context: context, queue: queue)
        do { try await waitUntil { !queue.hasWork && !hybrid.analyzing && hybrid.prepared != nil } }
        catch { throw DoviRemuxerError("Automatic Hybrid: " + (hybrid.error ?? hybrid.status) + "\n" + context.logs.suffix(10).map { $0.stage + ": " + $0.message }.joined(separator: "\n")) }
        try expect(hybrid.prepared?.summary.profile == 7 && hybrid.prepared?.frames == 5, "Hybrid preparation reports exact sample metadata: \(hybrid.error ?? hybrid.status)")
        try await Task.sleep(for: .milliseconds(100))
        let lastLog = context.logs.last?.id
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        try expect(!hybrid.analyzing && context.logs.last?.id == lastLog, "An unchanged Hybrid preview settles instead of repeatedly loading checkpoints")
        try await snapshot(window, name: "hybrid")
        hybrid.options.fix.convertP7 = .all
        try await waitUntil { !hybrid.analyzing && hybrid.prepared?.convertsP7 == true }
        try expect(hybrid.prepared?.losesEL == true, "P7 conversion announces that Hybrid removes EL")
        try await snapshot(window, name: "hybrid-p7")
        hybrid.options.fix.convertP7 = .off
        try await waitUntil { !hybrid.analyzing && hybrid.prepared?.convertsP7 == false }
        hybrid.options.fix.convertP7 = .all
        try await waitUntil { hybrid.analyzing }
        hybrid.load(base: source, donor: rpu, context: context)
        try await waitUntil { !hybrid.busy && !hybrid.analyzing && hybrid.prepared?.convertsP7 == true }
        hybrid.options.fix.convertP7 = .off
        try await waitUntil { !hybrid.analyzing && hybrid.prepared?.convertsP7 == false }
        let previous = queue.jobs.count
        hybrid.analyzing = true
        let clicks = (0..<2).map { _ in Task { await hybrid.submitWhenReady(context: context, queue: queue) } }
        try await waitUntil { hybrid.submitting }
        try expect(queue.jobs.count == previous, "Run clicked during a short preview reacts at once and waits for the result")
        hybrid.analyzing = false
        for click in clicks { await click.value }
        try expect(!hybrid.submitting, "Run becomes available again after submission")
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.area = ActiveArea()
        try await select(.export, window: window, navigation: navigation)
        try await waitUntil { !queue.hasWork }
        let job = queue.jobs.last!
        try expect(queue.jobs.count == previous + 1 && job.status == .done && job.results.first?.pathExtension == "mkv", "Hybrid runs through mux as one immutable job: \(job.error ?? job.status.rawValue)")
        try await select(.hybrid, window: window, navigation: navigation)
        try expect(hybrid.base == source && hybrid.options.fix.l5Mode == .manual, "Mode changes preserve independently edited Hybrid form")
        context.session.register(rpu)
        hybrid.load(base: source, donor: rpu, context: context)
        try expect(try hybrid.plan.get().options.levels == HybridOptions.standardLevels, "Adding a generated donor preserves the explicit transfer preset")
        hybrid.setLevelPreset(.generated)
        try expect(try hybrid.plan.get().options.levels == HybridOptions.generatedLevels, "Generated RPU preset explicitly includes L1/L2")
    }
    @MainActor static func checkIndividualRPUExtraction(context: RemuxModel, root: URL, movie: URL, rpu: URL) async throws {
        let base = root.appendingPathComponent("extraction-base.mkv"), donor = root.appendingPathComponent("extraction-donor.mkv")
        for file in [base, donor] { try FileManager.default.copyItem(at: movie, to: file) }
        let model = HybridModel(configuration: context.configuration), queue = JobQueue()
        model.load(base: base, donor: donor, context: context)
        try await waitUntil { !model.busy }
        model.setOperation(.transfer)
        model.setSync(.manual, session: context.session); model.setShift(0, session: context.session)
        model.options.remux.sampleSeconds = 0.2
        let validLevels = model.levelsText
        model.levelsText = "3, draft"
        let requests = try model.rpuExtractions()
        try expect((try? model.plan.get()) == nil && requests.map { $0.sample != nil } == [true, true],
                   "An invalid transfer draft cannot turn short extractions into full jobs")
        try expect(requests.map { $0.availability(context: context, queue: queue) } == [.missing, .missing],
                   "Both new per-source RPU samples initially need extraction")
        model.extractRPU(side: 0, context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        try expect(model.error == nil && requests.map { $0.availability(context: context, queue: queue) } == [.available, .missing],
                   "The base action extracts only its own RPU; donor remains missing")
        model.extractRPU(side: 1, context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        try expect(requests.allSatisfy { $0.availability(context: context, queue: queue) == .available },
                   "The donor action uses exactly the range displayed by its badge")
        model.levelsText = validLevels
        let count = queue.jobs.count
        model.extractRPU(context: context, queue: queue)
        try expect(queue.jobs.count == count, "Ready sources do not enqueue repeated extraction work")
        model.setDonor(rpu, context: context)
        try await waitUntil { !model.busy }
        try expect(try model.rpuExtractions().last?.availability(context: context, queue: queue) == .available,
                   "A sample uses a full RPU file without extracting its prefix")
        print("PASS: per-source RPU extraction, matching sample badges and no duplicate queue work")
    }
    @MainActor private static func checkSharedShifts(context: RemuxModel, root: URL, rpu: URL) async throws {
        let info = InfoModel(), hybrid = HybridModel(configuration: context.configuration)
        let donor = root.appendingPathComponent("shared-shift-donor.bin"), other = root.appendingPathComponent("shared-shift-other.bin")
        try FileManager.default.copyItem(at: rpu, to: donor); try FileManager.default.copyItem(at: rpu, to: other)
        let session = context.session
        info.clearSources(session)
        info.setInputs([rpu, donor, other], session: session)
        info.setAnalysisShift("24", source: donor, session: session)
        hybrid.load(base: rpu, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 24,
                   "Hybrid immediately inherits a manual Info shift without running a job")
        hybrid.setShift(31, session: session); info.inherit(session)
        try expect(info.shift == "31" && info.analysisShift(donor) == "31",
                   "Re-entering Info with unchanged inputs refreshes the report shift from Hybrid")
        info.setShift("-", session: session)
        info.tab = .cuts; info.restoreShifts(session)
        try expect(info.shift == "-", "Changing Info tabs preserves a committed invalid shift for correction")
        info.perform(.cuts, context: context, queue: JobQueue())
        try expect(!info.busy && info.error?.contains("Invalid shift") == true, "A retained invalid shift cannot silently run with Auto or an older value")
        hybrid.setShift(37, session: session); info.inherit(session)
        try expect(info.shift == "37", "A newer shared manual shift replaces an obsolete invalid local draft")
        info.setShift("-", session: session); hybrid.setSync(.auto, session: session); info.restoreShifts(session)
        try expect(info.shift.isEmpty, "A newer shared Auto choice replaces an obsolete invalid local draft")
        hybrid.setShift(31, session: session)
        session.rememberShift(99, a: rpu, b: donor)
        try expect(session.shift(rpu, donor) == 31, "An older automatic result cannot overwrite a manual shift")
        info.setShift("-2", session: session); hybrid.inherit(context)
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == -2,
                   "Re-entering Hybrid with unchanged inputs refreshes the shift edited in the report")
        info.setAnalysisShift("12", source: donor, session: session); hybrid.inherit(context)
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 12, "A new shared shift becomes active when re-entering Hybrid")
        hybrid.setSync(.auto, session: session); info.restoreShifts(session)
        try expect(info.shift.isEmpty && info.analysisShift(donor).isEmpty && session.shift(rpu, donor) == nil,
                   "Selecting Auto in Hybrid clears the shared manual and automatic value")
        info.setShift("0", session: session); hybrid.inherit(context)
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 0, "An explicit zero shift is shared as a manual value")
        info.setShift("", session: session); hybrid.inherit(context)
        try expect(hybrid.options.sync == .auto, "Clearing the report shift restores Auto in Hybrid")
        info.setAnalysisShift("8", source: donor, session: session)
        hybrid.load(base: other, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.sync == .auto, "Changing the base never reuses a different pair's shift")
        hybrid.load(base: donor, donor: rpu, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.sync == .auto, "A reversed pair has an independent cache entry")
        hybrid.load(base: rpu, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.sync == .manual && hybrid.options.shift == 8, "Returning to the original pair restores its shared manual value")
        info.setAnalysisShift("", source: donor, session: session)
        session.rememberShift(5, a: rpu, b: donor)
        info.restoreShifts(session)
        try expect(info.shift.isEmpty && info.resolvedShift == 5 && info.analysisShift(donor).isEmpty, "Resolved automatic shifts are reused across shared workspaces while the report input stays Auto")
        info.setShift("", session: session)
        try expect(session.shift(rpu, donor) == nil, "Clearing the field also discards a cached automatic result")
    }
}
