import Foundation
import Synchronization
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkBackgroundOperations(context: RemuxModel, root: URL, movie: URL) async throws {
        let info = InfoModel(), queue = JobQueue()
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4")
        let firstRoot = try TemporaryStorage.select(context.configuration.tempDirectories)
        try expect(!FileManager.default.fileExists(atPath: firstRoot.path), "Cache regression starts before temp creation")
        info.setInputs([a, b], session: context.session)
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.reports.count == 2, "Non-DV reports are available")
        let nextRoot = try TemporaryStorage.select(context.configuration.tempDirectories)
        let inspector = context.inspectorFor(context.tools!, temp: nextRoot), calls = Mutex(0)
        _ = try await Task.detached {
            try inspector.fullText(a, runner: ToolRunner()) { event in
                if event.level == .command { calls.withLock { $0 += 1 } }
            }
        }.value
        try expect(calls.withLock { $0 } == 0, "Creating temp preserves MediaInfo without another process")
        let original = info.reports, commands = context.logs.filter { $0.level == .command }.count
        info.setAnalysisReference(b, session: context.session); info.selectAnalysisSource(a)
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.reports == original.reversed() && context.logs.filter { $0.level == .command }.count == commands,
                   "Establishing no-DV caches reports for source switching without another command: inputs=\(info.analysisInputs.map(\.lastPathComponent)); reports=\(info.reports.count); error=\(info.error ?? info.status); commands=\(commands)/\(context.logs.filter { $0.level == .command }.count)")
        try await checkReportExtractionRace(root: root, movie: movie)
        let service = context.rpuServiceFor(context.tools!, temp: context.configuration.tempURL)
        let rpu = try await Task.detached { try service.extract(movie, sampleSeconds: 2, runner: ToolRunner()) }.value
        try await checkPreparationFailure(context: context, rpu: rpu, root: root)
        try await checkResumeWithUnavailableTemp(root: root, source: a, tools: context.tools!)
        try await checkIndividualRPUExtraction(context: context, root: root, rpu: rpu)
        try await checkReplacementCancellation(context: context, root: root, rpu: rpu)
        try await checkExportWorkflow(ExportModel(configuration: context.configuration), context: context, queue: JobQueue(), root: root, a: a, b: b)
        try await checkSharedAnalysis(context: context, root: root)
        print("PASS: background operations with real tools; mouse/focus checks were not run")
    }
    @MainActor private static func checkPreparationFailure(context: RemuxModel, rpu: URL, root: URL) async throws {
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.load(base: rpu, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.base)
        hybrid.options.fix.l5Mode = .keep
        let editor = root.appendingPathComponent("missing-source-rpu.json")
        let missing = root.appendingPathComponent("Missing editor RPU.bin")
        try JSONSerialization.data(withJSONObject: ["source_rpu": missing.path]).write(to: editor)
        hybrid.options.fix.editorFile = editor
        _ = try hybrid.plan.get()
        let runners = Set(context.lightRunners.keys), inputs = Set(context.lightInputs.keys)
        hybrid.prepare(context: context, queue: queue)
        try expect(hybrid.error != nil && !hybrid.analyzing && Set(context.lightRunners.keys) == runners && Set(context.lightInputs.keys) == inputs,
                   "A missing editor dependency must not leave preparation busy or an orphan runner that blocks shutdown")
        hybrid.options.fix.editorFile = nil
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.error == nil && hybrid.prepared != nil, "Preparation must work again after correcting the editor input")
    }
}
