import Foundation
import Darwin
import Synchronization

/// Small application records only. Media and full per-frame analyses belong in Working directory.
public enum AppDataStorage {
    public static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DoviRemuxer/Metadata")
    private static let selected = Mutex<URL?>(nil)
    private static let setup = NSLock()
    private static let marker = "pl.chire.doviremuxer.app-data.v1"
    public static var root: URL { selected.withLock { $0 } ?? defaultDirectory }

    /// Select once at launch; saving Settings does not move live recovery records.
    @discardableResult public static func configure(_ paths: [String]) throws -> URL {
        var failure: Error = DoviRemuxerError(localized("No App data directory is available and writable."))
        for path in paths {
            do {
                let folder = try TemporaryStorage.select([path], create: true)
                try prepare(folder)
                selected.withLock { $0 = folder }
                return folder
            } catch { failure = error }
        }
        throw failure
    }
    private static func prepare(_ root: URL) throws {
        try setup.withLock {
            let manager = FileManager.default, owner = root.appendingPathComponent(".owner")
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            if manager.fileExists(atPath: owner.path) {
                guard (try owner.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else { throw DoviRemuxerError(localized("App data ownership marker must not be a symbolic link.")) }
                guard (try? String(contentsOf: owner, encoding: .utf8)) == marker else {
                    throw DoviRemuxerError(localized("Not an application data directory: \(root.path)"))
                }
            } else {
                guard try manager.contentsOfDirectory(atPath: root.path).isEmpty else {
                    throw DoviRemuxerError(localized("Choose an empty directory for App data: \(root.path)"))
                }
                try marker.write(to: owner, atomically: true, encoding: .utf8)
            }
            try createDirectory(root.appendingPathComponent(".locks"))
        }
    }
    private static func createDirectory(_ directory: URL) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            do { try manager.createDirectory(at: directory, withIntermediateDirectories: false) }
            catch { if !manager.fileExists(atPath: directory.path) { throw error } }
        }
        try validateDirectory(directory)
    }
    private static func validateDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw DoviRemuxerError(localized("App data contains an invalid directory: \(directory.path)"))
        }
    }
    static func key(_ source: URL) -> String { FileStamp.hash(source.standardizedFileURL.resolvingSymlinksInPath().path) }
    public static func directory(source: URL, kind: String, recovery: Bool = false, create: Bool = true) throws -> URL {
        let lease = create ? try lease(source) : nil
        defer { withExtendedLifetime(lease) {} }
        let category = root.appendingPathComponent(recovery ? "recovery" : "cache")
        let owner = category.appendingPathComponent(key(source))
        let directory = owner.appendingPathComponent(FileStamp.hash(kind))
        if !create {
            for folder in [category, owner, directory] { try validateDirectory(folder) }
            return directory
        }
        try createDirectory(category); try createDirectory(owner); try createDirectory(directory)
        let use = owner.appendingPathComponent(".last-used")
        if FileManager.default.fileExists(atPath: use.path) {
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: use.path)
        } else { try Data().write(to: use, options: .atomic) }
        return directory
    }
    static func lease(_ source: URL) throws -> AppDataLease {
        try prepare(root)
        return try AppDataLease(root: root, key: key(source))
    }
    /// Resolve stage records from an existing working folder, including nested derived variants.
    public static func checkpointURL(for folder: URL, create: Bool = true) throws -> URL {
        var owner = folder
        while owner.path != "/" {
            if let data = try? Data(contentsOf: owner.appendingPathComponent("source.json")),
               let source = try? JSONDecoder().decode(FileStamp.self, from: data) {
                return try directory(source: URL(fileURLWithPath: source.path), kind: "stages|" + folder.standardizedFileURL.path, recovery: true, create: create)
                    .appendingPathComponent("stages.json")
            }
            owner.deleteLastPathComponent()
        }
        throw DoviRemuxerError(localized("Working directory has no source record: \(folder.path)"))
    }
    public struct Cleanup: Sendable { public var removed = 0; public var skipped = 0 }
    /// Nil cutoff means manual removal of all unused records; never follows links or opens media.
    public static func clean(includeRecovery: Bool, olderThan cutoff: Date? = nil, protecting sources: [URL] = []) throws -> Cleanup {
        let root = root, manager = FileManager.default
        try prepare(root)
        let protected = Set(sources.map(key))
        var result = Cleanup()
        var failure: Error?
        for category in includeRecovery ? ["cache", "recovery"] : ["cache"] {
            let directory = root.appendingPathComponent(category)
            guard manager.fileExists(atPath: directory.path) else { continue }
            try createDirectory(directory)
            for owner in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
                let values = try owner.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true, owner.lastPathComponent.count == 64,
                      owner.lastPathComponent.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                      manager.fileExists(atPath: owner.appendingPathComponent(".last-used").path) else { continue }
                guard !protected.contains(owner.lastPathComponent) else { result.skipped += 1; continue }
                let fd = open(root.appendingPathComponent(".locks/\(owner.lastPathComponent).lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot lock application data for cleanup.")) }
                defer { flock(fd, LOCK_UN); close(fd) }
                guard acquireSourceLock(fd, LOCK_EX) else { result.skipped += 1; continue }
                if let cutoff {
                    let date = try owner.appendingPathComponent(".last-used").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    guard let date, date < cutoff else { result.skipped += 1; continue }
                }
                do { try manager.removeItem(at: owner); result.removed += 1 }
                catch { failure = failure ?? error }
            }
        }
        if cutoff == nil { pruneSourceLocks(in: root, protecting: protected) }
        if let failure { throw failure }
        return result
    }
}

final class AppDataLease: @unchecked Sendable {
    private let descriptor: Int32
    init(root: URL, key: String) throws {
        let fd = open(root.appendingPathComponent(".locks/\(key).lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot lock application data.")) }
        guard acquireSourceLock(fd, LOCK_SH) else { close(fd); throw DoviRemuxerError(localized("Application data is being cleaned.")) }
        descriptor = fd
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}
