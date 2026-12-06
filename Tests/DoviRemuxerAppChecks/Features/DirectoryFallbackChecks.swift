import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkDirectoryFallback(context configured: RemuxModel, root: URL, rpu: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        let folder = root.appendingPathComponent("directory-fallback")
        let first = folder.appendingPathComponent("first"), fallback = folder.appendingPathComponent("fallback")
        let nextLaunch = folder.appendingPathComponent("next-launch"), custom = folder.appendingPathComponent("custom")
        for directory in [first, fallback, nextLaunch, custom] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        context.configuration.tempDirectories = [first.path, fallback.path]
        context.directories = DirectorySession(configuration: context.configuration)
        let displayedRoot = try context.directories.workingDirectory
        let hybrid = HybridModel(configuration: context.configuration, directories: context.directories.hybrid)
        try fm.removeItem(at: first)
        try Data("Unavailable directory".utf8).write(to: first)
        context.configuration.tempDirectories = [first.path, nextLaunch.path]
        try expect(try context.directories.workingDirectory.path == fallback.path && context.directories.info.workingDirectory.path == fallback.path,
                   "Session directory fallback keeps startup priorities after next-launch settings change")

        let remux = RemuxWorkspace(configuration: context.configuration, directories: context.directories.remux)
        remux.items = [RemuxSource(url: root.appendingPathComponent("A.2024.mkv"))]
        remux.items[0].selected = true; remux.rpu.enabled = true; remux.workingFiles = WorkingFiles()
        await remux.refreshPreviews()
        let allocations = remux.diskAllocations
        try expect(allocations.count == 4 && allocations.dropFirst().allSatisfy { $0.directory.path == fallback.path },
                   "Pre-analysis Remux estimates assign intermediate files to the actual fallback working directory")

        let source = root.appendingPathComponent("replacement2.hevc")
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        hybrid.setOperation(.generateInject); hybrid.options.output = .rpu; hybrid.options.fps = "24"
        try expect(try hybrid.generatePlan.get().options.remux.tempDirectory.path == fallback.path,
                   "Generate uses the same complete startup fallback list as other Hybrid operations")
        context.directories.working.path = custom.path
        try expect(try hybrid.generatePlan.get().options.remux.tempDirectory.path == custom.path && context.directories.workingDirectory.path == custom.path,
                   "Explicit shared working-directory overrides reach Generate and shared operations")
        try fm.removeItem(at: custom)
        try Data("Unavailable custom directory".utf8).write(to: custom)
        try expect((try? hybrid.generatePlan.get()) == nil && (try? context.directories.workingDirectory) == nil,
                   "An unavailable explicit override fails instead of silently using a configured fallback")
        context.directories.working.path = ""

        let base = folder.appendingPathComponent("Base.bin"), donor = folder.appendingPathComponent("Donor.bin")
        try fm.copyItem(at: rpu, to: base); try fm.copyItem(at: rpu, to: donor)
        hybrid.load(base: base, donor: donor, context: context, detect: false)
        hybrid.options.fps = "24"
        let queue = JobQueue()
        hybrid.calculateShift(full: true, context: context, queue: queue)
        try expect(queue.jobs.count == 1 && queue.jobs[0].task.temp.path == fallback.path,
                   "Full Donor shift uses the complete startup fallback list")
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs[0].status == .failed && queue.jobs[0].error == CutAlignmentError.insufficientCuts.localizedDescription,
                   "The single-frame fixture reaches alignment and reports insufficient cuts under the fallback root")

        let watched = folder.appendingPathComponent("watched")
        try fm.createDirectory(at: watched, withIntermediateDirectories: true)
        let movie = watched.appendingPathComponent("Movie.mkv")
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: movie)
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = watched.path; watcher.options.interval = 0.05; watcher.options.sample = 0.05
        watcher.options.timeout = 5
        defer { watcher.stop() }
        watcher.start(context)
        try await waitUntil { watcher.files.first?.result != nil || watcher.error != nil || watcher.files.first?.error != nil }
        watcher.stop()
        try await waitUntil { context.lightRunners.isEmpty }
        let workingSource = try TemporaryStorage.sourceDirectory(movie, root: fallback)
        let futureSource = try TemporaryStorage.sourceDirectory(movie, root: nextLaunch)
        try expect(watcher.files.first?.result != nil && fm.fileExists(atPath: workingSource.path) && !fm.fileExists(atPath: futureSource.path),
                   "Watcher creates its real probe under the session root, not next-launch defaults")

        var artifacts: [URL] = []
        for directory in [fallback, nextLaunch] {
            var lease: TemporarySourceLease? = try TemporarySourceLease(input: source, root: directory)
            let artifact = lease!.folder.appendingPathComponent("checkpoint.bin")
            try Data("retained".utf8).write(to: artifact); artifacts.append(artifact)
            withExtendedLifetime(lease) {}; lease = nil
        }
        let cleanupGeneration = context.tempCleanupGeneration
        context.cleanTemp(queue: queue, expectedRoot: displayedRoot)
        try expect(!context.cleaningTemp && context.tempCleanupGeneration == cleanupGeneration
                   && fm.fileExists(atPath: artifacts[0].path) && fm.fileExists(atPath: artifacts[1].path)
                   && context.tempCleanupStatus?.contains("Working directory changed") == true,
                   "A stale displayed directory cannot silently clean a newly selected fallback")

        let protection = UUID()
        context.lightInputs[protection] = [source]
        context.cleanTemp(queue: queue, expectedRoot: fallback)
        try await waitUntil { !context.cleaningTemp }
        try expect(fm.fileExists(atPath: artifacts[0].path), "Cleanup under the reviewed root still protects lightweight-operation sources")
        context.lightInputs.removeValue(forKey: protection)
        context.cleanTemp(queue: queue, expectedRoot: fallback)
        try await waitUntil { !context.cleaningTemp }
        try expect(!fm.fileExists(atPath: artifacts[0].path) && fm.fileExists(atPath: artifacts[1].path),
                   "Cleanup removes session-root artifacts and preserves next-launch-root artifacts")

        try fm.removeItem(at: first)
        try fm.createDirectory(at: first, withIntermediateDirectories: true)
        var lease: TemporarySourceLease? = try TemporarySourceLease(input: source, root: first)
        let restoredArtifact = lease!.folder.appendingPathComponent("checkpoint.bin")
        try Data("retained".utf8).write(to: restoredArtifact)
        withExtendedLifetime(lease) {}; lease = nil
        context.cleanTemp(queue: queue, expectedRoot: fallback)
        try expect(!context.cleaningTemp && fm.fileExists(atPath: restoredArtifact.path)
                   && context.tempCleanupStatus?.contains("Working directory changed") == true,
                   "A recovered higher-priority directory also requires reviewing the new active root")
        context.cleanTemp(queue: queue, expectedRoot: first)
        try await waitUntil { !context.cleaningTemp }
        try expect(!fm.fileExists(atPath: restoredArtifact.path) && fm.fileExists(atPath: artifacts[1].path)
                   && context.tempCleanupStatus?.hasSuffix(first.path) == true,
                   "Retry cleans the reviewed directory and reports its captured root")
        try fm.removeItem(at: first)
        try fm.createSymbolicLink(at: first, withDestinationURL: nextLaunch)
        let beforeRetarget = context.tempCleanupGeneration
        context.cleanTemp(queue: queue, expectedRoot: first)
        try expect(!context.cleaningTemp && context.tempCleanupGeneration == beforeRetarget
                   && fm.fileExists(atPath: artifacts[1].path) && context.tempCleanupStatus?.contains("Working directory changed") == true,
                   "Repointing the reviewed directory to another owned root cannot approve that new root implicitly")
        context.cleanTemp(queue: queue, expectedRoot: nextLaunch)
        try await waitUntil { !context.cleaningTemp }
        try expect(!fm.fileExists(atPath: artifacts[1].path) && context.tempCleanupStatus?.hasSuffix(nextLaunch.path) == true,
                   "An explicit retry with the newly reviewed symlink target cleans only that target")
        print("✓ Directory fallback: startup priorities, explicit overrides, Generate, shift, Watcher and cleanup.")
    }
}
