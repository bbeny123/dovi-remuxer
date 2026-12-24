import Foundation
import Darwin
import Synchronization

public enum MasteringDisplay: Int, CaseIterable, Codable, Sendable {
    case p3_1000 = 20, bt2020_1000 = 21, p3_2000 = 30, bt2020_2000 = 31, p3_4000 = 7, bt2020_4000 = 8
    public var name: String {
        let nits = [20, 21].contains(rawValue) ? 1000 : [30, 31].contains(rawValue) ? 2000 : 4000
        return localized("\(nits) nits · \([21, 31, 8].contains(rawValue) ? "BT.2020" : "P3")")
    }
    public static func detect(summary: RPUSummary?, report: MediaReport) -> (Self?, String) {
        func field(_ prefix: String) -> String? { summary?.text.components(separatedBy: .newlines).first { $0.hasPrefix(prefix + ":") } }
        let mastering = field("RPU mastering display") ?? ""
        func maximum(_ text: String) -> Double? {
            text.split(whereSeparator: { !$0.isNumber && $0 != "." }).compactMap { Double($0) }.max()
        }
        let maximum = maximum(mastering) ?? maximum(report.luminance)
        let primaries = field("L9 MDP") ?? report.primaries
        let bt2020 = primaries.contains("2020"), p3 = primaries.uppercased().contains("P3")
        guard let maximum, [1000, 2000, 4000].contains(maximum), bt2020 || p3 else { return (nil, localized("Incomplete MDL — choose a preset manually")) }
        let id = (maximum == 1000 ? 20 : maximum == 2000 ? 30 : 7) + (bt2020 ? 1 : 0)
        return (Self(rawValue: id), "MDL: " + (field("RPU mastering display") != nil ? "RPU" : localized("video mastering display")) + (field("L9 MDP") != nil ? " + L9" : localized(" + mastering display primaries")))
    }
}

/// ProRes MOV stores MDCV separately from the compressed pictures. Seek over mdat;
/// only traverse the ProRes sample description and change its existing zero minimum.
public enum MOVMasteringMinimum {
    // Queue entries survive an in-place repair within this session. Match both exact
    // stamps; unrelated edits still invalidate the entry and all metadata caches.
    private static let repairs = Mutex<[FileStamp: FileStamp]>([:])
    static func wasRepaired(_ before: FileStamp, _ after: FileStamp) -> Bool {
        repairs.withLock { $0[before] == after }
    }

    /// The current stamp of a file unchanged since its repair.
    package static func repaired(_ stamp: FileStamp) -> FileStamp? {
        guard let current = try? FileStamp(URL(fileURLWithPath: stamp.path)), wasRepaired(stamp, current) else { return nil }
        return current
    }

    public static func zeroOffsets(_ url: URL) throws -> [UInt64] {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        return try zeroOffsets(handle)
    }
    private static func zeroOffsets(_ handle: FileHandle) throws -> [UInt64] {
        let end = try handle.seekToEnd()
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else { throw DoviRemuxerError(localized("Incomplete MOV atom.")) }
            return data
        }
        func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { ($0 << 8) | UInt64($1) } }
        let containers = ["": "moov", "moov": "trak", "trak": "mdia", "mdia": "minf", "minf": "stbl"]
        let prores: Set<String> = ["apco", "apcs", "apcn", "apch", "ap4h", "ap4x"]
        var result: [UInt64] = [], atoms = 0
        func walk(_ start: UInt64, _ end: UInt64, _ depth: Int, parent: String) throws {
            guard depth < 10, start <= end else { throw DoviRemuxerError(localized("Invalid MOV structure.")) }
            var offset = start
            while end - offset >= 8 {
                atoms += 1; guard atoms <= 1_000_000 else { throw DoviRemuxerError(localized("Too many MOV atoms.")) }
                let bytes = try read(offset, 8), type = String(decoding: bytes[4..<8], as: UTF8.self)
                var size = number(bytes.prefix(4)), header: UInt64 = 8
                if size == 1 { size = number(try read(offset + 8, 8)); header = 16 }
                if size == 0 { size = end - offset }
                guard size >= header, size <= end - offset else { throw DoviRemuxerError(localized("Invalid MOV atom size: \(type).")) }
                let payload = offset + header, next = offset + size
                if type == "mdcv", prores.contains(parent) {
                    guard size == header + 24 else { throw DoviRemuxerError(localized("Unsupported MOV mastering display atom.")) }
                    let values = try read(payload + 16, 8)
                    if number(values.prefix(4)) > 0, number(values.suffix(4)) == 0 { result.append(payload + 20) }
                } else if type == containers[parent] { try walk(payload, next, depth + 1, parent: type) }
                else if type == "stsd", parent == "stbl" {
                    guard size >= header + 8 else { throw DoviRemuxerError(localized("Incomplete MOV stsd.")) }
                    try walk(payload + 8, next, depth + 1, parent: type)
                } else if prores.contains(type), parent == "stsd" {
                    guard size >= header + 78 else { throw DoviRemuxerError(localized("Incomplete ProRes MOV description.")) }
                    try walk(payload + 78, next, depth + 1, parent: type)
                }
                offset = next
            }
            // QuickTime can end a sample description with a 32-bit zero.
            if prores.contains(parent), end - offset == 4, number(try read(offset, 4)) == 0 { return }
            guard offset == end else { throw DoviRemuxerError(localized("Incomplete MOV atom header.")) }
        }
        try walk(0, end, 0, parent: ""); return result
    }
    @discardableResult public static func repairInPlace(_ url: URL) throws -> Int {
        let before = try FileStamp(url)
        let handle: FileHandle
        do { handle = try FileHandle(forUpdating: url) }
        catch {
            // Correct read-only MOVs need no write access.
            if try zeroOffsets(url).isEmpty { return 0 }
            throw error
        }
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw DoviRemuxerError(localized("MOV is being used by another repair: \(url.lastPathComponent)")) }
        defer { flock(handle.fileDescriptor, LOCK_UN) }
        let offsets = try zeroOffsets(handle)
        guard !offsets.isEmpty else { return 0 }
        guard try FileStamp(url) == before else { throw DoviRemuxerError(localized("MOV changed while reading metadata.")) }
        for offset in offsets {
            try handle.seek(toOffset: offset)
            guard try handle.read(upToCount: 4) == Data([0, 0, 0, 0]) else { throw DoviRemuxerError(localized("MDCV minimum changed before repair.")) }
            // Big-endian UInt32: one byte changes 0 to 1 (0.0001 nit).
            // An interrupted repair leaves each field either zero or corrected.
            try handle.seek(toOffset: offset + 3)
            try handle.write(contentsOf: Data([1]))
            try handle.seek(toOffset: offset)
            guard try handle.read(upToCount: 4) == Data([0, 0, 0, 1]) else { throw DoviRemuxerError(localized("Could not verify MDCV repair.")) }
        }
        try handle.synchronize()
        let after = try FileStamp(url)
        guard after.identity == before.identity, after.size == before.size else { throw DoviRemuxerError(localized("MOV was replaced during repair.")) }
        repairs.withLock { $0[before] = after }
        return offsets.count
    }
}
