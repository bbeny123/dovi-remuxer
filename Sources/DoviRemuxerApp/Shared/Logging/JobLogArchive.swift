import Foundation
import DoviRemuxerCore

// Tool callbacks may arrive from stdout and stderr simultaneously.
final class JobLogArchive: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var failure: Error?
    private let onAppend: LogSink?
    init(_ url: URL, onAppend: LogSink? = nil) throws {
        self.onAppend = onAppend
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
                let end = try handle.offset()
                do { try handle.write(contentsOf: data) }
                catch {
                    // A partial line would make the whole archive unreadable.
                    try? handle.truncate(atOffset: end)
                    throw error
                }
            } catch { failure = error }
            // Keep the live stream in the same order as the archive.
            onAppend?(event)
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

    static func tail(_ url: URL, limit: Int = RemuxModel.logLimit, mode: FFmpegLogOutput = .detailed) throws -> [LogEvent] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        // JSONEncoder escapes quotes inside messages. Other encodings fall back to includes().
        let detailedOnly = Data(#""detailedOnly":true"#.utf8)
        var offset = try handle.seekToEnd(), partial = Data(), events: [LogEvent] = []
        // Count visible records, carrying the incomplete line into the preceding chunk.
        while offset > 0 && events.count < limit {
            try Task.checkCancellation()
            let size = min(offset, 65_536); offset -= size
            try handle.seek(toOffset: offset)
            var data = try handle.read(upToCount: Int(size)) ?? Data()
            data.append(partial)
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            partial = lines[0]
            for line in lines.dropFirst(offset == 0 ? 0 : 1).reversed() where !line.isEmpty {
                if mode == .compact, line.range(of: detailedOnly) != nil { continue }
                let event = try decoder.decode(LogEvent.self, from: line)
                if mode.includes(event) { events.append(event) }
                if events.count == limit { break }
            }
        }
        return events.reversed()
    }
}
