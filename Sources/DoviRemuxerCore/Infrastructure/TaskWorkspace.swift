import Foundation
import Darwin

/// Small manifests validate stages without hashing or copying large media.
/// Parameter-specific artifact names keep costly checkpoints reusable when later settings change.
public final class TaskWorkspace {
    public let folder: URL
    public let sourceName: String
    private let input: FileStamp
    private(set) var inputStamps: [FileStamp]
    private let runner: ToolRunner
    private let log: LogSink
    private let lease: TemporarySourceLease
    private let descriptor: Int32
    private let stateURL: URL
    private var records: [String: Record]
    private struct RPUExportOrigin: Codable {
        let source: FileStamp
        let embedded: Bool
    }

    private struct Record: Codable {
        let destinations: [URL]
        var files: [FileStamp]
        var published: Bool
        let retained: Bool
        var cleanup: [FileStamp]?
        var workingFile: WorkingFileReceipt?
        var rpuExport: RPUExportOrigin?
    }

    public init(input: URL, kind: String, root: URL, runner: ToolRunner, log: @escaping LogSink, additionalInputs: [FileStamp] = []) throws {
        self.input = try FileStamp(input); self.runner = runner; self.log = log
        inputStamps = Array(Set([self.input] + additionalInputs))
        lease = try TemporarySourceLease(input: input, root: root)
        sourceName = try TemporaryStorage.sourceName(input, root: root)
        folder = try TemporaryStorage.operationDirectory(input, kind: kind, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        stateURL = try AppDataStorage.checkpointURL(for: folder)
        let fd = open(folder.appendingPathComponent("job.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot create job lock.")) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw DoviRemuxerError(localized("This job is already running.")) }
        descriptor = fd
        do {
            records = FileManager.default.fileExists(atPath: stateURL.path)
                ? try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: stateURL)) : [:]
        } catch { flock(fd, LOCK_UN); close(fd); throw error }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }

    /// Discover outputs from a different operation without locking or reading media payloads.
    public static func cachedFiles(_ name: String, inputs: [URL], settings: String, folder: URL, movedTo: URL? = nil) -> [FileStamp] {
        let records = cachedRecords(in: folder)
        guard !records.isEmpty, let stamps = try? inputs.map(FileStamp.init) else { return [] }
        return records.sorted { $0.key < $1.key }.flatMap { signature, record -> [FileStamp] in
            guard record.published, !record.files.isEmpty,
                  (try? key(name, stamps: stamps, settings: settings, outputs: record.destinations)) == signature else { return [] }
            let files = record.files.compactMap { resolvedPublishedFile($0, movedTo: movedTo) }
            return files.count == record.files.count ? files : []
        }
    }
    static func publishedFiles(in folder: URL, input: URL, matching outputs: [(name: String, settings: String, output: URL)],
                               includingPendingPublication: Bool = false, movedTo: URL? = nil) -> [URL: FileStamp] {
        let records = cachedRecords(in: folder)
        guard !records.isEmpty, let source = try? FileStamp(input) else { return [:] }
        return Dictionary(uniqueKeysWithValues: outputs.compactMap { checkpoint in
            guard let key = try? key(checkpoint.name, stamps: [source], settings: checkpoint.settings, outputs: [checkpoint.output]) else { return nil }
            let exact = publishedFile(records[key], at: checkpoint.output, includingPendingPublication: includingPendingPublication)
            let stamp = exact ?? movedTo.flatMap {
                try? publishedFile(in: records, name: checkpoint.name, stamps: [source], settings: checkpoint.settings,
                                   filename: checkpoint.output.lastPathComponent, movedTo: $0)
            }
            guard let stamp else { return nil }
            return (checkpoint.output, stamp)
        })
    }

    typealias ExportCheckpoint = (name: String, settings: String, output: URL, embeddedRPU: Bool)

    static func relocatedExports(in folder: URL, input: URL, matching outputs: [ExportCheckpoint]) -> [URL: FileStamp] {
        guard !outputs.isEmpty, let source = try? FileStamp(input) else { return [:] }
        return relocatedExports(in: cachedRecords(in: folder), source: source, matching: outputs)
    }

    func adoptRelocatedExports(_ outputs: [ExportCheckpoint]) throws {
        try runner.checkCancellation()
        guard !outputs.isEmpty else { return }
        let matches = Self.relocatedExports(in: records, source: input, matching: outputs)
        if !matches.isEmpty { try requireInputs(Array(matches.values)) }
        let besideSource = URL(fileURLWithPath: input.path).deletingLastPathComponent()
        var changed = false
        for checkpoint in outputs {
            let key = try Self.key(checkpoint.name, stamps: [input], settings: checkpoint.settings, outputs: [checkpoint.output])
            let destination: URL, stamp: FileStamp
            let destinationKey: String
            if let match = matches[checkpoint.output] {
                destination = checkpoint.output
                stamp = match
                destinationKey = key
            } else {
                // Preserve the moved copy before a new export replaces the receipt at its old path.
                guard let record = records[key], record.published, let original = record.files.first,
                      !checkpoint.embeddedRPU || (record.rpuExport?.source == input && record.rpuExport?.embedded == true),
                      let moved = Self.resolvedPublishedFile(original, movedTo: besideSource), moved.path != original.path else { continue }
                destination = besideSource.appendingPathComponent(checkpoint.output.lastPathComponent)
                stamp = moved
                destinationKey = try Self.key(checkpoint.name, stamps: [input], settings: checkpoint.settings, outputs: [destination])
            }
            if records[destinationKey]?.published == true, records[destinationKey]?.files == [stamp] { continue }
            var record = Record(destinations: [destination], files: [stamp], published: true, retained: true)
            if checkpoint.embeddedRPU { record.rpuExport = RPUExportOrigin(source: input, embedded: true) }
            records[destinationKey] = record
            changed = true
        }
        if changed { try save() }
    }

    private static func relocatedExports(in records: [String: Record], source: FileStamp,
                                         matching outputs: [ExportCheckpoint]) -> [URL: FileStamp] {
        guard !records.isEmpty, !outputs.isEmpty else { return [:] }
        let besideSource = URL(fileURLWithPath: source.path).deletingLastPathComponent()
        var matches: [URL: FileStamp] = [:]
        for checkpoint in outputs {
            guard checkpoint.output.deletingLastPathComponent().resolvingSymlinksInPath().path == besideSource.path,
                  let current = try? FileStamp(checkpoint.output) else { continue }
            for (signature, record) in records where record.published && record.destinations.count == 1 {
                let destination = record.destinations[0]
                guard destination.lastPathComponent == checkpoint.output.lastPathComponent,
                      let stamp = record.files.first, stamp.path != current.path,
                      !checkpoint.embeddedRPU || (record.rpuExport?.source == source && record.rpuExport?.embedded == true),
                      (try? key(checkpoint.name, stamps: [source], settings: checkpoint.settings, outputs: [destination])) == signature,
                      resolvedPublishedFile(stamp, movedTo: besideSource) == current else { continue }
                matches[checkpoint.output] = current
                break
            }
        }
        return matches
    }

    static func cachedRPUExports(from source: URL, in folder: URL) -> [FileStamp: Bool] {
        let records = cachedRecords(in: folder)
        guard !records.isEmpty, let source = try? FileStamp(source) else { return [:] }
        let besideSource = URL(fileURLWithPath: source.path).deletingLastPathComponent()
        return records.values.reduce(into: [:]) { exports, record in
            guard let origin = record.rpuExport, origin.source == source,
                  record.destinations.count == 1, let output = record.destinations.first else { return }
            let stamp = record.published
                ? record.files.first.flatMap { resolvedPublishedFile($0, movedTo: besideSource) }
                : publishedFile(record, at: output, includingPendingPublication: true)
            guard let stamp else { return }
            exports[stamp] = exports[stamp] == true || origin.embedded
        }
    }

    private static func resolvedPublishedFile(_ stamp: FileStamp, movedTo directory: URL?) -> FileStamp? {
        let original = URL(fileURLWithPath: stamp.path)
        let current = try? FileStamp(original)
        if current == stamp { return current }
        // A new file may occupy the old path. The original identity must have left it.
        guard let directory, let identity = stamp.identity, !identity.hasPrefix("unknown:"), current?.identity != identity,
              let moved = try? FileStamp(directory.appendingPathComponent(original.lastPathComponent)),
              moved.matchesMovedFile(stamp) else { return nil }
        return moved
    }
    static func cachedWorkingFiles(in folder: URL) -> [(receipt: WorkingFileReceipt, files: [FileStamp])] {
        cachedRecords(in: folder).values.compactMap { record in
            guard record.published, let receipt = record.workingFile else { return nil }
            return (receipt, record.files)
        }
    }
    private static func cachedRecords(in folder: URL) -> [String: Record] {
        guard let url = try? AppDataStorage.checkpointURL(for: folder, create: false),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }

    public func artifact(_ name: String, settings: String = "", extension suffix: String) -> URL {
        folder.appendingPathComponent(TemporaryStorage.internalName(sourceName + "." + name + "-" + FileStamp.hash(settings).prefix(16) + "." + suffix))
    }
    private static func key(_ name: String, inputs: [URL], settings: String, outputs: [URL]) throws -> String {
        try key(name, stamps: inputs.map(FileStamp.init), settings: settings, outputs: outputs)
    }
    private static func key(_ name: String, stamps: [FileStamp], settings: String, outputs: [URL]) throws -> String {
        struct Signature: Encodable { let version = 1; let name: String; let inputs: [FileStamp]; let settings: String; let outputs: [URL] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return FileStamp.hash(String(decoding: try encoder.encode(Signature(name: name, inputs: stamps, settings: settings, outputs: outputs)), as: UTF8.self))
    }
    private func save() throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(records).write(to: stateURL, options: .atomic)
    }
    public func checkInputs() throws {
        guard try inputStamps.allSatisfy({ try FileStamp(URL(fileURLWithPath: $0.path)) == $0 }) else {
            throw DoviRemuxerError(localized("Input file changed since the job started."))
        }
    }
    func requireInputs(_ stamps: [FileStamp]) throws {
        inputStamps = Array(Set(inputStamps + stamps))
        try checkInputs()
    }
    /// Keep a reused artifact bound to its selected identity until its last consumer finishes.
    @discardableResult
    func withInputs<T>(_ stamps: [FileStamp], work: () throws -> T) throws -> T {
        let previous = inputStamps
        defer { inputStamps = previous }
        try requireInputs(stamps)
        let result = try work()
        try checkInputs()
        return result
    }
    public func completed(_ name: String, inputs: [URL], settings: String = "", outputs: [URL]) throws -> Bool {
        try runner.checkCancellation()
        return try completed(name, key: Self.key(name, inputs: inputs, settings: settings, outputs: outputs))
    }
    private func completed(_ name: String, key: String, discardIncomplete: Bool = false) throws -> Bool {
        try runner.checkCancellation()
        try checkInputs()
        // A delegated job owns publication and may still have recoverable child checkpoints.
        guard var record = records[key], !record.files.isEmpty else { return false }
        let manager = FileManager.default
        var moves: [(from: URL, to: URL)] = []
        var remaining: [(url: URL, stamp: FileStamp)] = []
        var missing = false
        let canDiscard = discardIncomplete && !record.retained && record.files.count > 1
        for (destination, stamp) in zip(record.destinations, record.files) {
            if let current = try? FileStamp(destination) {
                if record.published {
                    guard current == stamp else { throw DoviRemuxerError(localized("Output of stage \(name) changed: \(stamp.path)")) }
                } else {
                    guard current.matchesMovedFile(stamp) else { throw DoviRemuxerError(localized("Output changed: \(destination.path)")) }
                }
                if canDiscard { remaining.append((destination, current)) }
            } else if manager.fileExists(atPath: destination.path) {
                throw DoviRemuxerError(localized("Output changed: \(destination.path)"))
            } else {
                let staging = URL(fileURLWithPath: stamp.path)
                if !record.published, (try? FileStamp(staging)) == stamp { moves.append((staging, destination)) }
                else { missing = true }
            }
        }
        if missing {
            // Only a producer retry may discard surviving members of its own incomplete group.
            for (file, stamp) in remaining where (!record.published && stamp.identity == nil) || !canRemoveWorkingFile(stamp) {
                throw DoviRemuxerError(localized("Refusing to delete an unowned or retained working file: \(file.path)"))
            }
            for (file, stamp) in remaining {
                guard (try? FileStamp(file)) == stamp else { throw DoviRemuxerError(localized("Output changed: \(file.path)")) }
                try manager.removeItem(at: file)
            }
            return false
        }
        if !record.published {
            for move in moves {
                try checkInputs()
                try manager.moveItem(at: move.from, to: move.to)
            }
            record.files = try zip(record.destinations, record.files).map { destination, stamp in
                let current = try FileStamp(destination)
                guard current.matchesMovedFile(stamp) else { throw DoviRemuxerError(localized("Output changed: \(destination.path)")) }
                return current
            }
            record.published = true
            records[key] = record; try save()
        }
        try checkInputs()
        return true
    }
    /// Return the identity saved at publication, without adopting a replacement at that path.
    func recordedFiles(_ name: String, inputs: [URL], settings: String = "", outputs: [URL]) throws -> [FileStamp] {
        let key = try Self.key(name, inputs: inputs, settings: settings, outputs: outputs)
        guard let record = records[key], record.published, !record.files.isEmpty else {
            throw DoviRemuxerError(localized("Invalid output files for stage \(name)."))
        }
        return record.files
    }

    /// Optional reuse must not publish files or reject a job when an unselected output changed.
    func publishedFile(_ name: String, inputs: [URL], settings: String, output: URL) throws -> FileStamp? {
        try runner.checkCancellation()
        let key = try Self.key(name, inputs: inputs, settings: settings, outputs: [output])
        return Self.publishedFile(records[key], at: output)
    }
    func publishedFile(_ name: String, inputs: [URL], settings: String, filename: String, movedTo: URL?) throws -> FileStamp? {
        try runner.checkCancellation()
        return try Self.publishedFile(in: records, name: name, stamps: inputs.map(FileStamp.init), settings: settings,
                                      filename: filename, movedTo: movedTo)
    }

    private static func publishedFile(in records: [String: Record], name: String, stamps: [FileStamp], settings: String,
                                      filename: String, movedTo: URL?) throws -> FileStamp? {
        for (key, record) in records where record.published && record.destinations.count == 1 {
            let output = record.destinations[0]
            guard output.lastPathComponent == filename,
                  try Self.key(name, stamps: stamps, settings: settings, outputs: [output]) == key else { continue }
            if let stamp = record.files.first, let file = Self.resolvedPublishedFile(stamp, movedTo: movedTo) { return file }
        }
        return nil
    }
    private static func publishedFile(_ record: Record?, at output: URL, includingPendingPublication: Bool = false) -> FileStamp? {
        guard let record, record.published || includingPendingPublication, let stamp = record.files.first,
              let current = try? FileStamp(output) else { return nil }
        if record.published { return current == stamp ? current : nil }
        // A rename can precede the committed checkpoint. Verify the moved file against the prepared stamp.
        guard stamp.identity != nil, current.matchesMovedFile(stamp),
              !FileManager.default.fileExists(atPath: stamp.path) else { return nil }
        return current
    }
    @discardableResult
    public func stage(_ name: String, logStage: String? = nil, inputs: [URL], settings: String = "", outputs: [URL],
                      workingFile: (kind: WorkingFileKind, key: String, inputs: [URL])? = nil,
                      sharingKey: String? = nil, exportedEmbeddedRPU: Bool? = nil, work: ([URL]) throws -> Void) throws -> [FileStamp] {
        let manager = FileManager.default
        try runner.checkCancellation()
        let stamps = try inputs.map(FileStamp.init)
        let key = try Self.key(name, stamps: stamps, settings: settings, outputs: outputs)
        let paths = outputs.map { $0.resolvingSymlinksInPath().path }
        guard !outputs.isEmpty, Set(paths).count == outputs.count else { throw DoviRemuxerError(localized("Invalid output files for stage \(name).")) }
        let sources = Set(stamps.map(\.path) + [input.path])
        for (output, path) in zip(outputs, paths) where sources.contains(path) {
            throw DoviRemuxerError(localized("Stage \(name) would overwrite an existing file: \(output.path)"))
        }
        if try completed(name, key: key, discardIncomplete: true), let record = records[key] {
            emit(logStage ?? name, .reused, localized("Reusing completed stage.")); return record.files
        }
        for output in outputs {
            try prepareDestination(output, stage: name)
        }
        let staging = outputs.map { stagingURL(for: $0, key: key) }
        for file in staging where manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
        // Once recorded, staging files belong to recovery even if publishing is interrupted.
        var recorded = false
        defer { if !recorded { for file in staging { try? manager.removeItem(at: file) } } }
        emit(logStage ?? name, .stage, localized("Starting stage."))
        try work(staging)
        unlock(staging)
        try runner.checkCancellation()
        try checkInputs()
        guard try inputs.map(FileStamp.init) == stamps else {
            throw DoviRemuxerError(localized("Input changed during stage \(name)."))
        }
        var record = Record(destinations: outputs, files: try staging.map(FileStamp.init), published: false, retained: false)
        if let workingFile {
            record.workingFile = try WorkingFileReceipt(key: workingFile.key, kind: workingFile.kind,
                inputs: Array(Set(stamps + workingFile.inputs.map(FileStamp.init))), sharingKey: sharingKey)
        }
        if let exportedEmbeddedRPU { record.rpuExport = RPUExportOrigin(source: input, embedded: exportedEmbeddedRPU) }
        records[key] = record
        try save(); recorded = true
        guard try completed(name, key: key), let published = records[key] else {
            throw DoviRemuxerError(localized("Invalid output files for stage \(name)."))
        }
        emit(logStage ?? name, .success, localized("Stage completed and saved."))
        return published.files
    }
    /// Children publish directly and own incomplete-file cleanup. Remember the attempt before
    /// starting them, so a retry can recover a child result even if the parent was interrupted.
    /// Keep the child's publication stamps rather than adopting the current files at its paths.
    @discardableResult
    public func delegatedStage(_ name: String, inputs: [URL], settings: String = "", outputs: [URL], removing temporary: () throws -> [URL] = { [] },
                               work: ([URL]) throws -> [FileStamp]) throws -> [FileStamp] {
        if try completed(name, inputs: inputs, settings: settings, outputs: outputs) {
            let files = try recordedFiles(name, inputs: inputs, settings: settings, outputs: outputs)
            try cleanCompletedStage(name, inputs: inputs, settings: settings, outputs: outputs)
            emit(name, .reused, localized("Reusing completed stage."))
            return try withInputs(files) { files }
        }
        let sources = Set((inputs + [URL(fileURLWithPath: input.path)]).map { $0.resolvingSymlinksInPath() })
        guard !outputs.isEmpty, Set(outputs.map { $0.resolvingSymlinksInPath() }).count == outputs.count,
              outputs.allSatisfy({ !sources.contains($0.resolvingSymlinksInPath()) }) else {
            throw DoviRemuxerError(localized("Invalid output files for stage \(name)."))
        }
        let stamps = try inputs.map(FileStamp.init)
        let key = try Self.key(name, inputs: inputs, settings: settings, outputs: outputs)
        // An old receipt whose output is gone must not reject the new result if this run is interrupted.
        if records[key]?.published != false {
            for output in outputs where records[key] == nil && FileManager.default.fileExists(atPath: output.path) {
                throw DoviRemuxerError(localized("Stage \(name) would overwrite an existing file: \(output.path)"))
            }
            records[key] = Record(destinations: outputs, files: [], published: false, retained: true)
            try save()
        }
        emit(name, .stage, localized("Starting stage."))
        let files = try work(outputs)
        guard files.map(\.path) == outputs.map({ $0.resolvingSymlinksInPath().path }) else {
            throw DoviRemuxerError(localized("Invalid output files for stage \(name)."))
        }
        try withInputs(files) {}
        guard try inputs.map(FileStamp.init) == stamps else {
            throw DoviRemuxerError(localized("Input changed during stage \(name)."))
        }
        let retained = Set(outputs.map { $0.resolvingSymlinksInPath().path })
        let cleanup = try temporary().compactMap { try? FileStamp($0) }
        guard cleanup.allSatisfy({ ownsWorkingFile($0) && !retained.contains($0.path) && $0.path != input.path }) else {
            throw DoviRemuxerError(localized("Invalid temporary files to remove after stage \(name)."))
        }
        records[key] = Record(destinations: outputs, files: files, published: true, retained: true, cleanup: cleanup.isEmpty ? nil : cleanup)
        try save()
        try cleanCompletedStage(name, inputs: inputs, settings: settings, outputs: outputs)
        // Cancellation after a child's success must not discard that success.
        try runner.checkCancellation()
        emit(name, .success, localized("Stage completed and saved."))
        return try withInputs(files) { files }
    }
    private func canRemoveWorkingFile(_ stamp: FileStamp) -> Bool {
        guard stamp.path != input.path, !["mov", "bin", "rpu"].contains(URL(fileURLWithPath: stamp.path).pathExtension.lowercased()) else { return false }
        // A final result stays retained when a later recipe reuses it as an intermediate.
        return !records.values.contains { $0.retained && $0.destinations.contains { $0.resolvingSymlinksInPath().path == stamp.path } }
    }
    private func ownsWorkingFile(_ stamp: FileStamp) -> Bool {
        canRemoveWorkingFile(stamp) && records.values.contains { $0.published && $0.files.contains(stamp) }
    }
    public func owns(_ file: URL) -> Bool {
        (try? FileStamp(file)).map(ownsWorkingFile) ?? false
    }
    public func removeTemporary(_ file: URL) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let stamp = try FileStamp(file)
        guard ownsWorkingFile(stamp) else {
            throw DoviRemuxerError(localized("Refusing to delete an unowned or retained working file: \(file.path)"))
        }
        try FileManager.default.removeItem(at: file)
    }
    func discardVideoWorkingFiles() throws {
        let kinds: Set<WorkingFileKind> = [.baseHEVC, .hybridHEVC, .muxMKV]
        for (key, record) in records where !record.retained {
            guard let kind = record.workingFile?.kind, kinds.contains(kind) else { continue }
            for (destination, saved) in zip(record.destinations, record.files) {
                if record.published {
                    if (try? FileStamp(destination)) == saved { try removeTemporary(destination) }
                } else {
                    let staging = stagingURL(for: destination, key: key)
                    if (try? FileStamp(staging)) == saved {
                        try FileManager.default.removeItem(at: staging)
                    } else if let current = try? FileStamp(destination), saved.identity != nil, current.matchesMovedFile(saved) {
                        try FileManager.default.removeItem(at: destination)
                    }
                }
            }
        }
    }
    private func cleanCompletedStage(_ name: String, inputs: [URL], settings: String, outputs: [URL]) throws {
        let key = try Self.key(name, inputs: inputs, settings: settings, outputs: outputs)
        guard let record = records[key], record.published else { return }
        for stamp in record.cleanup ?? [] {
            let file = URL(fileURLWithPath: stamp.path)
            guard (try? FileStamp(file)) == stamp else { continue }
            try removeTemporary(file)
        }
    }
    private func prepareDestination(_ output: URL, stage name: String) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: output.path) {
            guard isOrphan(output) else {
                throw DoviRemuxerError(localized("Stage \(name) would overwrite an existing file: \(output.path)"))
            }
            try manager.removeItem(at: output)
        }
        try manager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    /// App data cleanup removes records but keeps their files. Such a file in this source's working directory can be made again.
    /// ProRes takes hours to render, so it is never discarded.
    private func isOrphan(_ file: URL) -> Bool {
        let path = file.resolvingSymlinksInPath().path
        return path.hasPrefix(lease.folder.path + "/") && file.pathExtension.lowercased() != "mov"
            && !inputStamps.contains { $0.path == path }
            && !records.values.contains { $0.destinations.contains { $0.resolvingSymlinksInPath().path == path } }
    }
    /// A copy of a file locked in Finder is locked too, so it could not be published or removed.
    private func unlock(_ files: [URL]) {
        for file in files { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
    }
    private func stagingURL(for output: URL, key: String, batch: Bool = false) -> URL {
        // The workspace lock owns these names across retries; other roots never share them.
        let key = FileStamp.hash(folder.path + "\0" + key + "\0" + output.path).prefix(16)
        let prefix = batch ? ".dovi_remuxer-batch-" : ".dovi_remuxer-"
        let suffix = output.pathExtension.isEmpty ? "" : "." + output.pathExtension
        return output.deletingLastPathComponent().appendingPathComponent(prefix + key + suffix)
    }
    /// One tool pass can produce several independent exports; later selections reuse each file separately.
    @discardableResult
    public func stageFiles(_ name: String, logStage: String? = nil, inputs: [URL], settings: [String] = [], outputs: [URL], optional: Set<Int> = [],
                           exportedEmbeddedRPU: (Int) -> Bool? = { _ in nil },
                           work: (_ pendingIndices: [Int], _ staging: [URL]) throws -> Void) throws -> [FileStamp] {
        guard !outputs.isEmpty, settings.isEmpty || settings.count == outputs.count, optional.isSubset(of: Set(outputs.indices)),
              Set(outputs.map { $0.resolvingSymlinksInPath() }).count == outputs.count else {
            throw DoviRemuxerError(localized("Invalid output files for stage \(name)."))
        }
        var pending: [Int] = []
        var files = Array<FileStamp?>(repeating: nil, count: outputs.count)
        let settings = settings.isEmpty ? Array(repeating: "", count: outputs.count) : settings
        for index in outputs.indices {
            if try completed(name, inputs: inputs, settings: settings[index], outputs: [outputs[index]]) {
                files[index] = try recordedFiles(name, inputs: inputs, settings: settings[index], outputs: [outputs[index]])[0]
                emit(logStage ?? name, .reused, outputs[index].lastPathComponent)
            } else {
                try prepareDestination(outputs[index], stage: name)
                pending.append(index)
            }
        }
        guard !pending.isEmpty else { return files.compactMap { $0 } }
        let stamps = try inputs.map(FileStamp.init)
        let staging = try pending.map { index in
            let key = try Self.key(name, inputs: inputs, settings: settings[index], outputs: [outputs[index]])
            return stagingURL(for: outputs[index], key: key, batch: true)
        }
        defer { for file in staging where FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) } }
        for file in staging where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        emit(logStage ?? name, .stage, localized("Shared pass for \(pending.count) files."))
        try work(pending, staging)
        unlock(staging)
        try runner.checkCancellation()
        guard try inputs.map(FileStamp.init) == stamps else { throw DoviRemuxerError(localized("Input changed during stage \(name).")) }
        for (index, file) in zip(pending, staging) {
            if optional.contains(index), !FileManager.default.fileExists(atPath: file.path) {
                continue
            }
            files[index] = try stage(name, logStage: logStage, inputs: inputs, settings: settings[index], outputs: [outputs[index]],
                                     exportedEmbeddedRPU: exportedEmbeddedRPU(index)) { destination in
                try FileManager.default.moveItem(at: file, to: destination[0])
            }[0]
        }
        return files.compactMap { $0 }
    }
    public func emit(_ stage: String, _ level: LogLevel, _ message: String) {
        log(LogEvent(job: URL(fileURLWithPath: input.path).lastPathComponent, stage: stage, source: URL(fileURLWithPath: input.path), level: level, message: message))
    }
}
