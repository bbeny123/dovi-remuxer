import Foundation
import Darwin

public enum ArtifactLocation: String, Codable, CaseIterable, Sendable {
    case temp = "Temp", source = "Beside source", output = "Output directory", custom = "Custom directory"
    public func directory(source: URL, output: URL?, temp: URL, custom: String = "") throws -> URL {
        switch self {
        case .temp: return temp
        case .source: return source.deletingLastPathComponent()
        case .output:
            guard let output else { throw DoviRemuxerError(localized("This operation has no output directory.")) }
            return output
        case .custom:
            guard !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DoviRemuxerError(localized("Choose a custom directory.")) }
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
    }

    public var title: String {
        switch self {
        case .temp: localized("Working")
        case .source: localized("Beside source")
        case .output: localized("Output directory")
        case .custom: localized("Custom directory")
        }
    }
}

/// Application-owned storage only. Source locks also protect artifacts between individual stages.
public enum TemporaryStorage {
    private static let namespaceName = "dovi_remuxer-temp"
    private static let marker = "pl.chire.doviremuxer.storage.v1"
    private static let setup = NSLock()
    public static func namespace(_ root: URL) -> URL { root.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(namespaceName) }

    fileprivate static func workingOwner(containing input: URL) -> URL? {
        let parts = input.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard let index = parts.lastIndex(of: namespaceName), parts.count > index + 2,
              !parts[index + 1].hasPrefix(".") else { return nil }
        let storage = URL(fileURLWithPath: NSString.path(withComponents: Array(parts.prefix(index + 1))), isDirectory: true)
        guard (try? String(contentsOf: storage.appendingPathComponent(".owner"), encoding: .utf8)) == marker else { return nil }
        // The cleaner can remove source.json before the rest of the owner directory.
        return storage.appendingPathComponent(parts[index + 1], isDirectory: true)
    }

    static func requireMountedVolume(_ url: URL) throws {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return }
        let mount = URL(fileURLWithPath: "/Volumes").appendingPathComponent(parts[2])
        let resolved = mount.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true else {
            throw DoviRemuxerError(localized("Volume is not mounted: \(mount.path)"))
        }
    }
    public static func select(_ paths: [String], create: Bool = false) throws -> URL {
        for path in paths where !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
            do {
                try requireMountedVolume(url)
                if create { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                var existing = url
                while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
                let relative = url.pathComponents.dropFirst(existing.pathComponents.count).joined(separator: "/")
                existing = existing.resolvingSymlinksInPath()
                guard (try existing.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
                      FileManager.default.isWritableFile(atPath: existing.path) else { continue }
                // Resolve existing ancestors too: a missing leaf must keep its identity after creation.
                return existing.appendingPathComponent(relative, isDirectory: true)
            } catch { continue }
        }
        throw DoviRemuxerError(localized("Working directory is unavailable or not writable"))
    }
    public static func resolve(_ path: String, defaults: [String]) throws -> URL {
        if !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return try select([path]) }
        guard !defaults.isEmpty else {
            throw DoviRemuxerError(localized("Choose a working directory. Set a default in Settings → Working files"))
        }
        return try select(defaults)
    }
    public static func prepare(_ root: URL) throws {
        _ = try select([root.path], create: true)
        try setup.withLock {
            let folder = namespace(root), owner = folder.appendingPathComponent(".owner")
            if FileManager.default.fileExists(atPath: folder.path) {
                guard (try? String(contentsOf: owner, encoding: .utf8)) == marker else { throw DoviRemuxerError(localized("dovi_remuxer-temp directory does not belong to application storage: \(folder.path)")) }
            } else {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try marker.write(to: owner, atomically: true, encoding: .utf8)
            }
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(".locks"), withIntermediateDirectories: true)
        }
    }
    public static func sourceDirectory(_ input: URL, root: URL) throws -> URL {
        let managed = namespace(root).standardizedFileURL, file = input.standardizedFileURL.resolvingSymlinksInPath()
        if file.path.hasPrefix(managed.path + "/") {
            let relative = file.path.dropFirst(managed.path.count + 1)
            if let first = relative.split(separator: "/").first, !first.hasPrefix(".") {
                let owner = managed.appendingPathComponent(String(first))
                if FileManager.default.fileExists(atPath: owner.appendingPathComponent("source.json").path) { return owner }
            }
        }
        let key = (try? FileStamp(file).key) ?? FileStamp.hash(file.path + "|missing")
        let name = try MediaName.safeComponent(String(file.lastPathComponent.prefix(50)))
        // Combining marks can overflow even a short character prefix and its lock filename.
        let label = name.utf8.count <= 200 ? name : "source"
        return managed.appendingPathComponent("\(label)-\(key.prefix(16))")
    }
    public static func operationDirectory(_ input: URL, kind: String, root: URL) throws -> URL {
        let owner = try sourceDirectory(input, root: root)
        let operation = owner.appendingPathComponent(kind)
        let file = input.standardizedFileURL.resolvingSymlinksInPath()
        // Derived RPU/video variants share their source owner, but not fixed stage filenames.
        if file.path.hasPrefix(owner.path + "/") { return operation.appendingPathComponent(try FileStamp(file).key.prefix(16).description) }
        return operation
    }
    public static func originalName(_ input: URL) throws -> String {
        try internalName(MediaName.derivedName(input, suffix: "Original.bin"))
    }
    /// Generated artifacts must fit even when a valid source name fills the filesystem limit.
    static func internalName(_ name: String) -> String {
        guard name.utf8.count > 255 else { return name }
        let suffix = URL(fileURLWithPath: name).pathExtension
        return "artifact-" + FileStamp.hash(name).prefix(16) + (suffix.isEmpty ? "" : "." + suffix)
    }
    /// Derived variants keep the original owner's name instead of accumulating editor suffixes.
    static func sourceName(_ input: URL, root: URL) throws -> String {
        let owner = try sourceDirectory(input, root: root)
        if let data = try? Data(contentsOf: owner.appendingPathComponent("source.json")),
           let stamp = try? JSONDecoder().decode(FileStamp.self, from: data) {
            return URL(fileURLWithPath: stamp.path).lastPathComponent
        }
        return input.lastPathComponent
    }

    public struct Cleanup: Sendable { public let removed: Int; public let skipped: Int }
    public static func clean(_ root: URL, protecting inputs: [URL] = [], removeLocks: Bool = true) throws -> Cleanup {
        let managed = namespace(root), manager = FileManager.default
        guard manager.fileExists(atPath: managed.path) else { return Cleanup(removed: 0, skipped: 0) }
        guard (try? String(contentsOf: managed.appendingPathComponent(".owner"), encoding: .utf8)) == marker else { throw DoviRemuxerError(localized("Refusing to clean an unrelated directory: \(managed.path)")) }
        let protected = Set(try inputs.map { try sourceDirectory($0, root: root).standardizedFileURL.path })
        var removed = 0, skipped = 0
        // One file that cannot be removed must not keep the other sources.
        var failure: Error?
        for folder in try manager.contentsOfDirectory(at: managed, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            guard (try folder.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
                  manager.fileExists(atPath: folder.appendingPathComponent("source.json").path) else { continue }
            if protected.contains(folder.standardizedFileURL.path) { skipped += 1; continue }
            let fd = open(managed.appendingPathComponent(".locks/\(folder.lastPathComponent).lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot lock directory for cleanup.")) }
            defer { flock(fd, LOCK_UN); close(fd) }
            guard acquireSourceLock(fd, LOCK_EX) else { skipped += 1; continue }
            do {
                // Remove the marker last. An interrupted cleanup must leave a directory that the next one recognizes.
                for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.lastPathComponent != "source.json" {
                    try manager.removeItem(at: file)
                }
                try manager.removeItem(at: folder); removed += 1
            } catch { failure = failure ?? error }
        }
        if removeLocks {
            pruneSourceLocks(in: managed, protecting: Set(protected.map { URL(fileURLWithPath: $0).lastPathComponent }))
        }
        if let failure { throw failure }
        return Cleanup(removed: removed, skipped: skipped)
    }
}

// A cleaner can unlink a lock between open and flock. Never use a detached inode.
func acquireSourceLock(_ fd: Int32, _ mode: Int32) -> Bool {
    guard flock(fd, mode | LOCK_NB) == 0 else { return false }
    var info = stat()
    return fstat(fd, &info) == 0 && info.st_nlink == 1 && info.st_mode & S_IFMT == S_IFREG
}

func pruneSourceLocks(in root: URL, protecting keys: Set<String>) {
    let directory = root.appendingPathComponent(".locks")
    let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard dir >= 0 else { return }
    defer { close(dir) }
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
    for name in names where name.hasSuffix(".lock") {
        let key = String(name.dropLast(5))
        let hash = key.split(separator: "-").last ?? ""
        guard !keys.contains(key), (hash.count == 16 && key.hasSuffix("-" + hash) || hash.count == 64 && hash == key),
              hash.allSatisfy(\.isHexDigit) else { continue }
        let fd = openat(dir, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        guard acquireSourceLock(fd, LOCK_EX), lseek(fd, 0, SEEK_END) == 0 else { continue }
        unlinkat(dir, name, 0)
    }
}

package final class WorkingSourceLock: Sendable {
    fileprivate let folder: URL
    private let descriptor: Int32

    package static func protecting(_ input: URL) throws -> WorkingSourceLock? {
        guard let folder = TemporaryStorage.workingOwner(containing: input) else { return nil }
        let lock = try WorkingSourceLock(folder: folder)
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: input.path])
        }
        return lock
    }

    fileprivate init(folder: URL) throws {
        self.folder = folder
        let lock = folder.deletingLastPathComponent().appendingPathComponent(".locks/\(folder.lastPathComponent).lock")
        // A shared read lock also works for an existing input on a read-only volume.
        let existing = open(lock.path, O_RDONLY | O_NOFOLLOW)
        let fd = existing >= 0 ? existing : open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot create source lock.")) }
        guard acquireSourceLock(fd, LOCK_SH) else { close(fd); throw DoviRemuxerError(localized("Source directory is being cleaned.")) }
        descriptor = fd
    }

    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

public final class TemporarySourceLease: @unchecked Sendable {
    public let folder: URL
    private let lock: WorkingSourceLock
    private let inputLock: WorkingSourceLock?
    private let dataLeases: [AppDataLease]

    public init(input: URL, root: URL, createDirectory: Bool = true) throws {
        // A job can write to a different working directory from the one that contains its input.
        inputLock = try WorkingSourceLock.protecting(input)
        try TemporaryStorage.prepare(root)
        folder = try TemporaryStorage.sourceDirectory(input, root: root)
        if let inputLock, inputLock.folder.path == folder.path { lock = inputLock }
        else { lock = try WorkingSourceLock(folder: folder) }
        let original = (try? Data(contentsOf: folder.appendingPathComponent("source.json"))).flatMap { try? JSONDecoder().decode(FileStamp.self, from: $0) }
        // A derived input can have recovery records of its own while sharing its working owner.
        var dataSources = [input]
        if let original, original.path != input.resolvingSymlinksInPath().path {
            dataSources.append(URL(fileURLWithPath: original.path))
        }
        dataLeases = try dataSources.map(AppDataStorage.lease)
        if createDirectory {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let marker = folder.appendingPathComponent("source.json")
            if !FileManager.default.fileExists(atPath: marker.path) {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let data = try (try? FileStamp(input)).map { try encoder.encode($0) } ?? encoder.encode(["path": input.path])
                try data.write(to: marker, options: .atomic)
            }
        }
    }
}
