import Foundation

// FFmpeg writes moov after the media data for this mux. Adding the DV record there keeps all sample offsets valid.
enum MP4DolbyVision {
    private struct Atom {
        let type: String
        let range: Range<Int>
        let headerSize: Int
        let extendsToEnd: Bool
        var payload: Range<Int> { (range.lowerBound + headerSize)..<range.upperBound }

        init(header: Data, offset: Int, limit: Int) throws {
            guard header.count >= 8 else { throw invalidStructure }
            type = String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self)
            let size32 = Self.number(header.prefix(4))
            headerSize = size32 == 1 ? 16 : 8
            extendsToEnd = size32 == 0
            guard header.count >= headerSize else { throw invalidStructure }
            let size = switch size32 {
            case 0: UInt64(limit - offset)
            case 1: Self.number(header.dropFirst(8).prefix(8))
            default: size32
            }
            guard size >= headerSize, size <= limit - offset else { throw invalidStructure }
            range = offset..<(offset + Int(size))
        }

        func children(in data: Data, skipping prefix: Int = 0) throws -> [Self] {
            guard prefix <= payload.count else { throw invalidStructure }
            var children: [Self] = []
            var offset = payload.lowerBound + prefix
            while offset < payload.upperBound {
                let headerEnd = min(offset + 16, payload.upperBound)
                let atom = try Self(header: data[offset..<headerEnd], offset: offset, limit: payload.upperBound)
                children.append(atom)
                offset = atom.range.upperBound
            }
            return children
        }

        func grow(by count: Int, in data: inout Data) throws {
            guard !extendsToEnd else { return }
            let size = range.count + count
            let start = range.lowerBound
            if headerSize == 16 {
                var encoded = UInt64(size).bigEndian
                data.replaceSubrange((start + 8)..<(start + 16), with: withUnsafeBytes(of: &encoded, Array.init))
            } else {
                guard var encoded = UInt32(exactly: size)?.bigEndian else { throw invalidStructure }
                data.replaceSubrange(start..<(start + 4), with: withUnsafeBytes(of: &encoded, Array.init))
            }
        }

        static func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { ($0 << 8) | UInt64($1) } }
    }

    private static var invalidStructure: DoviRemuxerError {
        DoviRemuxerError(localized("Cannot read the HEVC sample description in MP4."))
    }

    static func restore(in output: URL, using source: Track, directory: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws {
        let handle = try FileHandle(forUpdating: output)
        defer { try? handle.close() }
        let (offset, movie) = try readMovie(handle)
        let path = try sampleDescription(in: movie)
        if try record(in: movie, description: path.last!) != nil { return }
        guard try handle.seekToEnd() == UInt64(offset + movie.count),
              let hevc = try path.last!.children(in: movie, skipping: 78).first(where: { $0.type == "hvcC" }),
              !hevc.extendsToEnd else { throw invalidStructure }

        let seed = directory.appendingPathComponent("dv-" + UUID().uuidString)
        let raw = seed.appendingPathExtension("hevc")
        let mkv = seed.appendingPathExtension("mkv")
        let mp4 = seed.appendingPathExtension("mp4")
        defer { for url in [raw, mkv, mp4] { try? FileManager.default.removeItem(at: url) } }
        let rate = try MediaTime.fpsArgument(source.frameRate ?? "")
        let commands = [
            ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-xerror", "-i", source.source.path, "-map", "0:\(source.index)",
                                          "-c:v", "copy", "-t", String(Inspector.dvProfileSampleSeconds), "-f", "hevc", raw.path]),
            RemuxMux.matroska(tools, ["-o", mkv.path, "--default-duration", "0:\(rate)fps", "=" + raw.path]),
            ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-xerror", "-i", mkv.path, "-map", "0:v:0", "-frames:v", "1", "-c:v", "copy", "-strict", "-2", "-tag:v", "hvc1", mp4.path])
        ]
        for command in commands {
            try RemuxMux.run(command, tools: tools, runner: runner, job: output,
                             stage: localized("DV configuration"), source: source.source, log: log)
        }
        let sample = try FileHandle(forReadingFrom: mp4)
        defer { try? sample.close() }
        let (_, seedMovie) = try readMovie(sample)
        let description = try sampleDescription(in: seedMovie).last!
        guard let config = try record(in: seedMovie, description: description),
              config.payload.count >= 4, Int(seedMovie[config.payload.lowerBound + 2] >> 1) == source.dvProfile else {
            throw DoviRemuxerError(localized("Could not restore the Dolby Vision configuration."))
        }

        try runner.checkCancellation()
        var updated = movie
        for atom in path { try atom.grow(by: config.range.count, in: &updated) }
        updated.insert(contentsOf: seedMovie[config.range], at: hevc.range.upperBound)
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: updated)
    }

    static func preserveCompatibility(_ compatibility: Int, in output: URL) throws {
        let handle = try FileHandle(forUpdating: output)
        defer { try? handle.close() }
        let (offset, movie) = try readMovie(handle)
        let description = try sampleDescription(in: movie).last!
        guard let config = try record(in: movie, description: description), config.payload.count >= 5,
              (0...15).contains(compatibility) else { throw invalidStructure }
        // The high nibble stores base-layer compatibility. The remaining fields describe the muxed stream.
        let index = config.payload.lowerBound + 4
        let current = movie[index]
        guard current >> 4 != UInt8(compatibility) else { return }
        try handle.seek(toOffset: UInt64(offset + index))
        try handle.write(contentsOf: Data([(UInt8(compatibility) << 4) | (current & 0x0f)]))
    }

    static func hasShortenedMediaEdit(in source: URL, trackID: Int) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let (_, movie) = try readMovie(handle)
        let root = try Atom(header: movie.prefix(16), offset: 0, limit: movie.count)
        let atoms = try root.children(in: movie)

        func timeFieldOffset(in atom: Atom) -> Int { movie[atom.payload.lowerBound] == 1 ? 20 : 12 }
        func unsigned(_ atom: Atom, at offset: Int, bytes: Int = 4) -> UInt64? {
            guard offset + bytes <= atom.payload.count else { return nil }
            let start = atom.payload.lowerBound + offset
            return Atom.number(movie[start..<(start + bytes)])
        }
        guard let movieHeader = atoms.first(where: { $0.type == "mvhd" && !$0.payload.isEmpty }),
              let movieScale = unsigned(movieHeader, at: timeFieldOffset(in: movieHeader)), movieScale > 0 else { return false }
        for track in atoms where track.type == "trak" {
            let fields = try track.children(in: movie)
            guard let header = fields.first(where: { $0.type == "tkhd" && !$0.payload.isEmpty }),
                  unsigned(header, at: timeFieldOffset(in: header)) == UInt64(exactly: trackID) else { continue }
            guard let edits = fields.first(where: { $0.type == "edts" }),
                  let list = try edits.children(in: movie).first(where: { $0.type == "elst" && $0.payload.count >= 8 }),
                  let media = fields.first(where: { $0.type == "mdia" }),
                  let timing = try media.children(in: movie).first(where: { $0.type == "mdhd" && !$0.payload.isEmpty }) else { return false }

            let offset = timeFieldOffset(in: timing), width = offset == 20 ? 8 : 4
            guard let mediaScale = unsigned(timing, at: offset), mediaScale > 0,
                  let mediaDuration = unsigned(timing, at: offset + 4, bytes: width), mediaDuration > 0,
                  mediaDuration != (width == 8 ? UInt64.max : UInt64(UInt32.max)) else { return false }
            let editWidth = movie[list.payload.lowerBound] == 1 ? 8 : 4
            let entrySize = 2 * editWidth + 4
            guard let count = unsigned(list, at: 4), count > 0, count <= (list.payload.count - 8) / entrySize else { return false }
            var visibleTicks = 0.0
            for entry in 0..<Int(count) {
                let start = 8 + entry * entrySize
                let emptyEdit = editWidth == 8 ? UInt64.max : UInt64(UInt32.max)
                if unsigned(list, at: start + editWidth, bytes: editWidth) != emptyEdit {
                    visibleTicks += Double(unsigned(list, at: start, bytes: editWidth)!)
                }
            }
            // The empty edit delays presentation without covering any of the video media.
            let tolerance = max(0.002, 1 / Double(movieScale))
            return Double(mediaDuration) / Double(mediaScale) - visibleTicks / Double(movieScale) > tolerance
        }
        return false
    }

    /// Unknown trailing bytes are not evidence, so only atoms that hold the movie count.
    static func isTruncated(_ handle: FileHandle, size: UInt64) throws -> Bool {
        var offset: UInt64 = 0
        while offset < size, size - offset >= 8 {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else { return false }
            var length = Atom.number(header.prefix(4))
            if length == 1, header.count == 16 { length = Atom.number(header.suffix(8)) }
            guard length >= 8 else { return false } // Zero extends to the end of the file.
            if length > size - offset {
                return ["mdat", "moov", "moof"].contains(String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self))
            }
            offset += length
        }
        return false
    }

    private static func readMovie(_ handle: FileHandle) throws -> (Int, Data) {
        guard let end = try Int(exactly: handle.seekToEnd()) else { throw invalidStructure }
        var offset = 0
        while offset < end {
            try handle.seek(toOffset: UInt64(offset))
            let atom = try Atom(header: handle.read(upToCount: min(16, end - offset)) ?? Data(), offset: offset, limit: end)
            if atom.type == "moov" {
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: atom.range.count), data.count == atom.range.count else { throw invalidStructure }
                return (offset, data)
            }
            offset = atom.range.upperBound
        }
        throw invalidStructure
    }

    private static func sampleDescription(in movie: Data) throws -> [Atom] {
        let root = try Atom(header: movie.prefix(16), offset: 0, limit: movie.count)
        var paths = [[root]]
        for type in ["trak", "mdia", "minf", "stbl", "stsd"] {
            paths = try paths.flatMap { path in
                try path.last!.children(in: movie).filter { $0.type == type }.map { path + [$0] }
            }
        }
        let hevc = ["hvc1", "hev1", "dvh1", "dvhe"]
        let matches = try paths.flatMap { path in
            try path.last!.children(in: movie, skipping: 8).filter { hevc.contains($0.type) }.map { path + [$0] }
        }
        guard matches.count == 1 else { throw invalidStructure }
        return matches[0]
    }

    private static func record(in movie: Data, description: Atom) throws -> Atom? {
        try description.children(in: movie, skipping: 78).first { $0.type == "dvcC" || $0.type == "dvvC" }
    }
}
