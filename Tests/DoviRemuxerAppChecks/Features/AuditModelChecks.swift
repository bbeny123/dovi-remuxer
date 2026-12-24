import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAuditModels(context configured: RemuxModel, root: URL) async throws {
        let context = RemuxModel()
        context.configuration = configured.configuration; context.tools = configured.tools
        guard let tools = context.tools else { throw DoviRemuxerError("Model checks require tools") }
        try checkTextSelection()
        try await checkAnalysisTextField()
        try await checkSubtitleEditorReuse(root: root)
        try await checkSettingsFailures(context: context, root: root)
        try await checkResumeLogArchives(context: context, root: root)
        let movie = root.appendingPathComponent("A.2024.mkv")
        let asset = try await Task.detached {
            try Inspector(tools: tools, temp: root).inspect(movie, runner: ToolRunner(timeout: 30))
        }.value
        try await checkRemuxWorkingKinds(context: context, asset: asset, root: root)
        try await checkHybridWorkingStatuses(context: context, asset: asset, root: root)
        var source = RemuxSource(url: movie)
        source.asset = asset; source.tracks = asset.tracks
        var rules = BatchRules(configuration: context.configuration)
        rules.workingFiles.baseHEVC = WorkingFileDestination(location: .custom, customDirectory: root.appendingPathComponent("large-files").path)
        let request = try source.request(rules: rules)
        try expect(request.options.workingFiles == rules.workingFiles,
                   "Remux requests preserve configured working-file destinations")

        let deferred = root.appendingPathComponent("Deferred metadata.hevc")
        try FileManager.default.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: deferred)
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.setOperation(.base)
        hybrid.load(base: deferred, donor: nil, context: context, detect: false)
        hybrid.options.output = .rpu; hybrid.options.remux.sampleSeconds = 0.2
        try expect(hybrid.asset == nil && hybrid.needsDetection, "Extraction starts with uncached metadata")
        hybrid.extractRPU(context: context, queue: queue)
        try await waitUntil { !hybrid.busy && !queue.jobs.isEmpty && !queue.hasWork }
        try expect(hybrid.asset != nil, "One extraction click reads metadata and queues extraction after becoming idle")

        hybrid.createSubfolder = false
        hybrid.outputPath = "~"
        try expect(hybrid.rpuOutputDirectory == FileManager.default.homeDirectoryForCurrentUser,
                   "RPU capability checks and extraction resolve tilde paths consistently")
        hybrid.outputPath = ""
        try expect(hybrid.rpuOutputDirectory?.resolvingSymlinksInPath().path == deferred.deletingLastPathComponent().resolvingSymlinksInPath().path,
                   "Empty output paths resolve beside the Base")

        let rpu = try RPUFixtures.file("profile8.bin")
        let retry = HybridModel(configuration: context.configuration)
        retry.load(base: rpu, donor: movie, context: context, detect: false)
        retry.donorAsset = nil; retry.detectionAllowed = true
        try expect(retry.needsDetection, "A standalone RPU Base does not hide an unread video Donor")
        retry.detect(context)
        try await waitUntil { !retry.busy }
        try expect(retry.donorAsset != nil && !retry.needsDetection, "Donor metadata can be retried with a standalone RPU Base")

        let watcher = WatcherModel(configuration: context.configuration)
        let stamp = try FileStamp(movie)
        watcher.files = [WatchedFile(stamp: stamp, attempted: stamp, error: "Previous sample failed")]
        watcher.options.interval += 1
        try expect(watcher.files[0].attempted == stamp && !watcher.files[0].needsProbe,
                   "Unrelated Watcher timing changes preserve the sample attempt")
        watcher.options.sample += 1
        try expect(watcher.files[0].attempted == nil && watcher.files[0].error == nil && watcher.files[0].needsProbe,
                   "A new Watcher sample length clears stale attempts and errors")

        try await checkDirectoryFallback(context: context, root: root, rpu: rpu)
        try await checkAuditShift(context: context, root: root, fixture: rpu)
        try await checkSubtitlePreviewCancellation(context: context, root: root)
        try await checkSubtitleImageReference(context: context, root: root)
        try await checkSubtitleReload(context: context, root: root)
        try await checkSubtitleGrouping(context: context, root: root)
        try await checkRemuxL5Identity(context: context, root: root)
        try await checkRemuxAuxiliaryCancellation(context: context, root: root)
        try await checkRemuxReadRecovery(context: context, root: root)
        try await checkClearedVideoTitle(context: context, root: root)
        try await checkClippedSubtitleAnchors(context: context, root: root)
        try await checkCheckAvailabilityScope(context: context, root: root)
        try checkComparisonShiftRestoration(context: context, root: root)
        try await checkMetadataBatchDeadlines(context: context, root: root)
        try await checkDeferredInheritedSources(context: context, root: root)
        try await checkReplacedBatchSources(context: context, root: root)
        try await checkAuditSharedSources(context: context, root: root)
        try await checkSubmissionChanges(context: context, root: root)
        try await checkMetadataToolChanges(context: context, root: root)
        try await checkRemuxL5SessionChanges(context: context, root: root)
        try await checkAuditHybridSources(context: context, root: root)
        try await checkAutomaticCheckLifecycle(context: context, root: root)
        try await checkServiceCaches(context: context, root: root)
        try await checkInfoSourceIdentity(context: context, root: root)
        try await checkInfoRawSampleRate(context: context, root: root)
        try await checkInfoStoragePolicy(context: context, root: root)
        try await checkInfoToolSession(context: context, root: root)
        try await checkComparisonFallbackPolicy(context: context, root: root)
        try await checkComparisonOriginalSelection(context: context, root: root)
        try await checkComparisonCancellation(context: context, root: root)
        try await checkWatcherStopAndRestart(context: context, root: root)
        try await checkConcurrentProfiles(context: context, root: root)
        try await checkWatcherRefresh(context: context, root: root)
        print("✓ Audit model regressions: working paths, deferred extraction, Donor detection, Watcher, shift and subtitle preview passed.")
    }
}
