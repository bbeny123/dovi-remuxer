import Foundation
import DoviRemuxerCore

func checkAppDataStorage(_ parent: URL) throws {
    let manager = FileManager.default, old = AppDataStorage.root
    let base = parent.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("app-data-checks-" + UUID().uuidString)
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    defer { _ = try? AppDataStorage.configure([old.path]); try? manager.removeItem(at: base) }
    let data = base.appendingPathComponent("data"), working = base.appendingPathComponent("working")
    try expect(try AppDataStorage.configure(["/Volumes/Offline-" + UUID().uuidString + "/data", data.path]).path == data.standardizedFileURL.resolvingSymlinksInPath().path,
               "App data selects a writable fallback without creating an offline volume")
    let unrelated = base.appendingPathComponent("unrelated")
    try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
    let unrelatedFile = unrelated.appendingPathComponent("keep.txt")
    try Data("unrelated".utf8).write(to: unrelatedFile)
    try expect(try AppDataStorage.configure([unrelated.path, data.path]).path == data.path && manager.fileExists(atPath: unrelatedFile.path),
               "An unrelated nonempty directory is skipped without changing its contents")
    let unknown = base.appendingPathComponent("unknown.mkv")
    let beforeLookup = try manager.contentsOfDirectory(atPath: data.path).sorted()
    try expect((try? AppDataStorage.directory(source: unknown, kind: "no-rpu-v2", create: false)) == nil
               && (try manager.contentsOfDirectory(atPath: data.path).sorted()) == beforeLookup,
               "A missing metadata lookup creates neither a cache directory nor a lock")
    let source = base.appendingPathComponent("Movie.mkv")
    try Data("source".utf8).write(to: source)
    let workspace = try TaskWorkspace(input: source, kind: "storage", root: working, runner: ToolRunner(), log: { _ in })
    let media = workspace.folder.appendingPathComponent("Movie.ProRes.mov")
    try workspace.stage("render", inputs: [source], outputs: [media]) { try Data("movie".utf8).write(to: $0[0]) }
    let state = try AppDataStorage.checkpointURL(for: workspace.folder)
    try expect(state.path.hasPrefix(data.path + "/recovery/") && manager.fileExists(atPath: state.path), "stage records live in App data, separately from media")
    let stageUse = state.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".last-used")
    try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -9 * 86400)], ofItemAtPath: stageUse.path)
    let stageDate = try FileStamp(stageUse)
    try expect(try TaskWorkspace.cachedFiles("render", inputs: [source], settings: "", folder: workspace.folder) == [FileStamp(media)]
               && FileStamp(stageUse) == stageDate, "A checkpoint preview verifies identity without touching retention age")
    let cache = try AppDataStorage.directory(source: source, kind: "profile").appendingPathComponent("profile.json")
    try Data("cache".utf8).write(to: cache)
    let unused = base.appendingPathComponent("unused.mkv")
    try Data("unused".utf8).write(to: unused)
    let unusedCache = try AppDataStorage.directory(source: unused, kind: "profile").appendingPathComponent("profile.json")
    try Data("old".utf8).write(to: unusedCache)
    let use = unusedCache.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".last-used")
    try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -9 * 86400)], ofItemAtPath: use.path)
    let previousUse = try FileStamp(use)
    try expect(try AppDataStorage.directory(source: unused, kind: "profile", create: false) == unusedCache.deletingLastPathComponent()
               && FileStamp(use) == previousUse, "Read-only metadata lookup does not refresh retention age")
    _ = try AppDataStorage.clean(includeRecovery: true, olderThan: Date(timeIntervalSinceNow: -7 * 86400))
    try expect(!manager.fileExists(atPath: unusedCache.path) && manager.fileExists(atPath: cache.path) && manager.fileExists(atPath: state.path), "startup cleanup expires old data but keeps recent records and live work")
    _ = try AppDataStorage.clean(includeRecovery: true)
    try expect(manager.fileExists(atPath: cache.path) && manager.fileExists(atPath: state.path), "a live workspace lease protects both App data categories")
    withExtendedLifetime(workspace) {}
    func lockFor(_ file: URL) -> URL {
        data.appendingPathComponent(".locks/" + file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent + ".lock")
    }
    let liveLock = lockFor(cache)
    try expect(!manager.fileExists(atPath: lockFor(unusedCache).path), "Manual cleanup prunes released App data locks")
    try expect(manager.fileExists(atPath: liveLock.path), "Manual cleanup preserves a locked App data inode")
    let derived = try AppDataStorage.directory(source: media, kind: "stages", recovery: true).appendingPathComponent("stages.json")
    try Data("derived checkpoint".utf8).write(to: derived)
    do {
        let lease = try TemporarySourceLease(input: media, root: working, createDirectory: false)
        _ = try AppDataStorage.clean(includeRecovery: true)
        try expect(manager.fileExists(atPath: derived.path) && manager.fileExists(atPath: state.path),
                   "A live derived input protects its own recovery records as well as its working owner’s records")
        withExtendedLifetime(lease) {}
    }
    _ = try AppDataStorage.clean(includeRecovery: true)
    try expect(!manager.fileExists(atPath: derived.path) && manager.fileExists(atPath: media.path),
               "Recovery cleanup removes the derived input records after its lease ends")
    // Later jobs must work without the removed records.
    let film = base.appendingPathComponent("Film.mkv"), outside = base.appendingPathComponent("Existing.bin")
    for file in [film, outside] { try Data("user".utf8).write(to: file) }
    do {
        let workspace = try TaskWorkspace(input: film, kind: "storage", root: working, runner: ToolRunner(), log: { _ in })
        let artifact = workspace.folder.appendingPathComponent("Film.sample.bin"), prores = workspace.folder.appendingPathComponent("Film.ProRes.mov")
        for file in [artifact, prores] { try Data("orphan".utf8).write(to: file) }
        try workspace.stage("sample", inputs: [film], outputs: [artifact]) { try Data("new".utf8).write(to: $0[0]) }
        try expect(try Data(contentsOf: artifact) == Data("new".utf8), "A working file without its record is made again")
        for file in [outside, prores] {
            let before = try FileStamp(file)
            do { try workspace.stage("sample", inputs: [film], outputs: [file]) { _ in }; throw DoviRemuxerError("Existing file overwritten") }
            catch let error as DoviRemuxerError { try expect(error.message.contains("would overwrite"), "Unexpected error: \(error.message)") }
            try expect(try FileStamp(file) == before, "Files outside the working directory and ProRes are never discarded")
        }
    }
    // The following independent source exercises opt-in removal without the workspace lease.
    let recovery = try AppDataStorage.directory(source: unused, kind: "custom", recovery: true).appendingPathComponent("paths.json")
    try Data("custom path".utf8).write(to: recovery)
    let recoveryUse = recovery.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".last-used")
    try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -9 * 86400)], ofItemAtPath: recoveryUse.path)
    _ = try AppDataStorage.clean(includeRecovery: false, olderThan: Date(timeIntervalSinceNow: -7 * 86400))
    try expect(manager.fileExists(atPath: recovery.path), "Startup cleanup without recovery enabled preserves even expired recovery records")
    _ = try AppDataStorage.directory(source: unused, kind: "custom", recovery: true)
    _ = try AppDataStorage.clean(includeRecovery: true, olderThan: Date(timeIntervalSinceNow: -7 * 86400))
    try expect(manager.fileExists(atPath: recovery.path), "Accessing recovery data refreshes its retention age")
    _ = try AppDataStorage.clean(includeRecovery: false)
    try expect(manager.fileExists(atPath: recovery.path), "Manual cleanup without recovery enabled preserves checkpoint and custom-location records")
    _ = try AppDataStorage.clean(includeRecovery: true, protecting: [unused])
    try expect(manager.fileExists(atPath: recovery.path), "queued sources remain protected even when recovery cleanup is enabled")
    _ = try AppDataStorage.clean(includeRecovery: true)
    try expect(!manager.fileExists(atPath: recovery.path) && manager.fileExists(atPath: media.path), "App data cleanup with recovery enabled removes records, never working media")
    var config = Configuration(); config.storage.appDataDirectories = [data.path]
    try expect(config.storage.includeRecoveryRecords && config.storage.cleanAppDataOnStartup, "Startup cleanup includes recovery records by default")
    config.storage.includeRecoveryRecords = false; config.storage.cleanAppDataOnStartup = false
    config.storage.export.working = false; config.storage.remux.output = false
    let file = base.appendingPathComponent("config.json")
    try config.save(to: file)
    let loaded = try Configuration.load(from: file)
    try expect(loaded.storage == config.storage, "Storage policies persist when automatic cleanup is disabled")
    let linked = base.appendingPathComponent("linked-data")
    try AppDataStorage.configure([linked.path])
    try manager.createSymbolicLink(at: linked.appendingPathComponent("cache"), withDestinationURL: data.appendingPathComponent("cache"))
    do {
        _ = try AppDataStorage.clean(includeRecovery: true)
        throw DoviRemuxerError("Expected linked App data category rejection")
    } catch let failure as DoviRemuxerError {
        try expect(failure.localizedDescription.contains("invalid directory"), "Cleanup rejects symbolic links instead of traversing outside its root")
    }
    try expect(manager.fileExists(atPath: cache.path), "An external category's data survives rejected cleanup")
    print("✓ App data separation, priority fallback, expiry, live/queued protection and opt-in recovery cleanup passed.")
}
