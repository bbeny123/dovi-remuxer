import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridWorkingStatuses(context: RemuxModel, asset: MediaAsset, root: URL) async throws {
        let directories = DirectorySession(configuration: context.configuration)
        let hybrid = HybridModel(configuration: context.configuration, directories: directories.hybrid)
        hybrid.load(base: asset.url, donor: nil, context: context, detect: false)
        hybrid.asset = asset; hybrid.setOperation(.generateInject); hybrid.options.output = .mp4
        let cuts = root.appendingPathComponent("working-statuses-cuts.txt")
        try Data("0\n2\n".utf8).write(to: cuts)
        hybrid.generationOptions.cuts = .file(cuts)
        hybrid.tempPath = root.appendingPathComponent("working-statuses").path
        hybrid.outputPath = root.appendingPathComponent("status-output").path
        hybrid.createSubfolder = false
        hybrid.options.remux.workingFiles.prores = WorkingFileDestination(location: .custom, customDirectory: root.appendingPathComponent("custom-prores").path)
        hybrid.options.remux.workingFiles.generatedRPU = WorkingFileDestination(location: .output)
        let destinations = hybrid.options.remux.workingFiles
        let plan = try hybrid.generatePlan.get(), recipe = try plan.workingRecipe()
        try TemporaryStorage.prepare(plan.options.remux.tempDirectory)
        let store = try WorkingFileStore(source: asset.url, output: plan.outputURL().deletingLastPathComponent(),
                                        temp: plan.options.remux.tempDirectory, options: plan.options.remux.workingFiles)
        let fm = FileManager.default
        func cache(_ kind: WorkingFileKind, from input: URL) throws -> URL {
            let path = try store.path(kind, recipe: recipe)
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: input, to: path)
            try store.remember(kind, recipe: recipe, files: [path], owned: true)
            return path
        }
        func refresh(_ kind: WorkingFileKind, present: Bool) async throws {
            hybrid.lastWorkingKey = nil; await hybrid.refreshWorkingFiles(context: context)
            try await waitUntil { (hybrid.workingCandidates[kind] != nil) == present }
        }
        let rpu = try RPUFixtures.file("profile8.bin")
        let generated = try cache(.generatedRPU, from: rpu)
        try await refresh(.generatedRPU, present: true)
        try expect(hybrid.workingStatuses[.prores]?.state == .notNeeded
                   && hybrid.workingStatuses[.felLayers]?.state == .notNeeded
                   && hybrid.workingStatuses[.baseHEVC] == nil,
                   "Ready generated RPU skips rendering while leaving video extraction available")
        let fixed = try cache(.finalRPU, from: rpu)
        try await refresh(.finalRPU, present: true)
        try expect(hybrid.workingStatuses[.generatedRPU]?.state == .notNeeded
                   && hybrid.workingStatuses[.finalRPU]?.state == .verified,
                   "Final RPU bypasses generation and remains the reused stage")
        let video = try cache(.hybridHEVC, from: root.appendingPathComponent("replacement2.hevc"))
        try await refresh(.hybridHEVC, present: true)
        try expect(hybrid.workingStatuses[.baseHEVC]?.state == .notNeeded
                   && hybrid.workingStatuses[.finalRPU]?.state == .notNeeded
                   && hybrid.workingStatuses[.hybridHEVC]?.state == .verified
                   && hybrid.workingStatuses[.muxMKV] == nil,
                   "Ready Hybrid HEVC skips earlier stages without skipping the later MP4 preparation")
        let mux = try cache(.muxMKV, from: asset.url)
        try await refresh(.muxMKV, present: true)
        try expect(hybrid.workingStatuses[.hybridHEVC]?.state == .notNeeded
                   && hybrid.workingStatuses[.muxMKV]?.state == .verified,
                   "Ready Mux MKV also bypasses HEVC injection")
        hybrid.options.output = .rpu
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates[.finalRPU] != nil }
        try expect(hybrid.workingStatuses[.finalRPU]?.state == .verified && hybrid.workingStatuses[.muxMKV] == nil,
                   "RPU-only output ignores video checkpoints")
        hybrid.options.output = .mp4
        try await refresh(.muxMKV, present: true)
        for path in [mux, video, fixed, generated] { try fm.removeItem(at: path) }
        hybrid.lastWorkingKey = nil; await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates.isEmpty }
        try expect(hybrid.workingStatuses[.prores] == nil && hybrid.options.remux.workingFiles == destinations,
                   "Losing later checkpoints restores a needed ProRes destination without changing its configured directory")

        directories.remux.createSubfolder = true
        let nested = try hybrid.generatePlan.get()
        let nestedStore = try WorkingFileStore(source: asset.url, output: nested.outputURL().deletingLastPathComponent(),
            temp: nested.options.remux.tempDirectory, options: nested.options.remux.workingFiles)
        let borrowed = try nestedStore.path(.generatedRPU, recipe: nested.workingRecipe())
        try fm.createDirectory(at: borrowed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: rpu, to: borrowed)
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates[.generatedRPU]?.verified == false }
        try expect(hybrid.canResume, "Enabling the shared title subfolder discovers its unrecorded Generated RPU")
        hybrid.options.remux.title = "Another destination"
        try expect(hybrid.workingStatuses[.generatedRPU] != nil && !hybrid.canResume && !hybrid.canRun(context: context),
                   "Previous checkpoints remain visible but cannot run during a folder change")
        await hybrid.refreshWorkingFiles(context: context)
        try expect(hybrid.workingCandidates[.generatedRPU] == nil, "The new folder replaces the previous checkpoint list")
        directories.export.createSubfolder = false
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { !hybrid.canResume }
        try expect(fm.fileExists(atPath: borrowed.path), "Disabling the title subfolder clears stale recovery without touching the borrowed RPU")
        print("PASS: working-file dependency chain, downstream MP4 preparation, RPU-only output and preserved destinations")
    }
}
