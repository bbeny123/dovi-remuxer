import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkModels(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured)
        guard let tools = context.tools else { throw DoviRemuxerError("Model checks require tools") }
        try await checkAnalysisTextField()
        try await checkSubtitleEditorReuse(root: root)
        try await checkSettingsFailures(context: context, root: root)
        try await checkResumeLogArchives(context: context, root: root)
        let movie = root.appendingPathComponent("A.2024.mkv")
        let asset = try await Task.detached {
            try Inspector(tools: tools, temp: root).inspect(movie, runner: ToolRunner(timeout: 30))
        }.value
        try checkRemuxCommentaryRules(movie)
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
        retry.donorAsset = nil
        try expect(retry.needsDetection, "A standalone RPU Base does not hide an unread video Donor")
        retry.detect(context)
        try await waitUntil { !retry.busy }
        try expect(retry.donorAsset != nil && !retry.needsDetection, "Donor metadata can be retried with a standalone RPU Base")

        try await checkDirectoryFallback(context: context, root: root, rpu: rpu)
        try await checkInfoShift(context: context, root: root, fixture: rpu)
        try await checkSubtitlePreviewCancellation(context: context, root: root)
        try await checkSubtitleReload(context: context, root: root)
        try await checkSubtitleFileChange(context: context, root: root)
        try await checkUndoWithoutFocus(root: root)
        try await checkRemuxAuxiliaryCancellation(context: context, root: root)
        try await checkRemuxChangedTracks(context: context, root: root)
        try await checkRemuxReadRecovery(context: context, root: root)
        try await checkReplacementDrop(context: context, root: root)
        try await checkConversionCommands(context: context, root: root)
        try await checkClearedVideoTitle(context: context, root: root)
        try await checkClippedSubtitleAnchors(context: context, root: root)
        try await checkCheckAvailabilityScope(context: context, root: root)
        try checkComparisonShiftRestoration(root: root)
        print("PASS: working paths, deferred extraction, Donor detection and subtitle previews")
    }

    /// Sources shared, replaced or changed between workspaces.
    @MainActor static func checkModelSources(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured)
        try await checkMetadataBatchDeadlines(context: context, root: root)
        try await checkDeferredInheritedSources(context: context, root: root)
        try await checkReplacedBatchSources(context: context, root: root)
        try await checkSharedSources(context: context, root: root)
        try await checkSubmissionChanges(context: context, root: root)
        try await checkMetadataToolChanges(context: context, root: root)
        try await checkRemuxL5SessionChanges(context: context, root: root)
        try await checkHybridSources(context: context, root: root)
        try await checkAutomaticCheckLifecycle(context: context, root: root)
    }

    /// Changes of tools, sources and settings while reads are running.
    @MainActor static func checkModelSessions(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured)
        try await checkServiceCaches(context: context, root: root)
        try await checkInfoSourceIdentity(context: context, root: root)
        try await checkInfoRawSampleRate(context: context, root: root)
        try await checkInfoStoragePolicy(context: context, root: root)
        try await checkInfoToolSession(context: context, root: root)
        try await checkCancelledReport(context: context, root: root)
        try await checkComparisonFallbackPolicy(context: context, root: root)
        try await checkComparisonOriginalSelection(context: context, root: root)
        try await checkComparisonCancellation(context: context, root: root)
        try await checkInfoReadIndependence(context: context, root: root)
        try await checkGrowingSourceCheck(context: context, root: root)
        try await checkConcurrentProfiles(context: context, root: root)
    }
}
