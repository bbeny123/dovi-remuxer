import Foundation
import DoviRemuxerCore

// Tool callbacks may arrive from stdout and stderr simultaneously.
final class JobLogArchive: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var failure: Error?
    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }
    deinit { try? handle.close() }
    func append(_ event: LogEvent) {
        lock.withLock {
            do {
                var data = try encoder.encode(event); data.append(10)
                try handle.write(contentsOf: data)
            } catch { failure = error }
        }
    }
    func checkWriting() throws { try lock.withLock { if let failure { throw failure } } }

    /// Resume may select a new source revision's working folder after an in-place repair.
    static func relocate(_ source: URL, to destination: URL, recovering events: [LogEvent]) throws {
        guard source != destination else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try manager.moveItem(at: source, to: destination) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            // Cleanup may have removed the full archive; retain the tail still held in RAM.
            guard !events.isEmpty else { return }
            let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).jsonl")
            defer { try? manager.removeItem(at: partial) }
            let archive = try JobLogArchive(partial)
            for event in events { archive.append(event) }
            try archive.checkWriting()
            try manager.moveItem(at: partial, to: destination)
        }
    }

    static func tail(_ url: URL, limit: Int = RemuxModel.logLimit) throws -> [LogEvent] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset = try handle.seekToEnd(), chunks: [Data] = [], lines = 0
        while offset > 0 && lines <= limit {
            let size = min(offset, 65_536); offset -= size
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: Int(size)) ?? Data()
            chunks.append(data); lines += data.lazy.filter { $0 == 10 }.count
        }
        let data = chunks.reversed().reduce(into: Data()) { $0.append($1) }
        let records = data.split(separator: 10).suffix(limit)
        let decoder = JSONDecoder()
        return try records.map { try decoder.decode(LogEvent.self, from: Data($0)) }
    }
}
