import Foundation
import Synchronization

enum RemuxSubtitles {
    static func clipsInMKVSample(_ track: Track) -> Bool {
        track.kind == .subtitles && (track.isExternal || track.codec == "subrip" || track.codec == "mov_text")
    }

    struct Prepared {
        var plan: RemuxPlan
        let omitted: [String]
        let inputs: [FileStamp]
    }

    static func adjust(_ text: String, offset: Double, until seconds: Double?) throws -> Data {
        guard offset.isFinite, abs(offset) < 1_000_000_000 else { throw DoviRemuxerError(localized("Invalid subtitle time offset.")) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Data() }
        var normalization = SubtitleNormalization()
        normalization.ellipsis = .off; normalization.italics = .off
        var document = try SRTDocument(text).prepared(inputFPS: 1, targetFPS: 1,
                                                       shift: Int64((offset * 1000).rounded()), normalization: normalization)
        if let seconds {
            guard seconds.isFinite, seconds > 0, seconds < 10_000_000_000 else {
                throw DoviRemuxerError(localized("Sample duration must be a positive number of seconds."))
            }
            let end = Int64((seconds * 1000).rounded())
            document.cues = document.cues.compactMap { cue in
                guard cue.start < end else { return nil }
                var clipped = cue
                clipped.end = min(cue.end, end)
                return clipped
            }
        }
        return Data(document.srt.utf8)
    }

    static func prepare(for plan: RemuxPlan, directory: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Prepared {
        var request = plan.request
        var replacements: [String: Track] = [:]
        var omitted: [String] = []
        var inputs: [FileStamp] = []
        let containerSample = plan.format == .mkv ? request.options.sampleSeconds : nil
        let subtitles = request.chosen.filter { $0.kind == .subtitles }

        func path(extension fileExtension: String = "srt") throws -> URL {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        }

        func prepare(_ original: Track, data: Data, offset: Double, path: URL) throws {
            guard !data.isEmpty else { omitted.append(original.id); return }
            try data.write(to: path, options: .atomic)
            let input = try FileStamp(path)
            inputs.append(input)
            var track = Track(source: path, index: 0, kind: .subtitles, codec: "subrip")
            track.mkvID = 0
            track.selected = true
            track.isExternal = true
            track.language = original.language
            track.languageOverride = original.languageOverride
            track.mkvLanguageTag = original.mkvLanguageTag
            track.title = original.title
            track.isDefault = original.isDefault
            track.forced = original.forced
            track.hearingImpaired = original.hearingImpaired
            track.isOriginal = original.isOriginal
            track.isCommentary = original.isCommentary
            if offset != 0 { request.options.sourceOffsets[input.path] = offset }
            replacements[original.id] = track
        }

        for track in subtitles where track.isExternal {
            let offset = plan.muxOffset(for: track.source)
            if let seconds = containerSample {
                let data = try Data(contentsOf: track.source)
                let clipped = try adjust(SubtitleEncoding.decode(data).text, offset: offset, until: seconds)
                try prepare(track, data: clipped, offset: 0, path: path())
            } else {
                let handle = try FileHandle(forReadingFrom: track.source)
                defer { try? handle.close() }
                guard let header = try handle.read(upToCount: 4), header.contains(0) else { continue }
                guard let decoded = try? SubtitleEncoding.decode(Data(contentsOf: track.source)) else { continue }
                // Native readers already handle UTF-16 with BOM. Normalize the other wide encodings.
                let hasUTF16BOM = header.starts(with: [0xff, 0xfe]) || header.starts(with: [0xfe, 0xff])
                switch decoded.encoding {
                case .utf32BE, .utf32LE:
                    try prepare(track, data: Data(decoded.text.utf8), offset: offset, path: path())
                case .utf16BE, .utf16LE:
                    if !hasUTF16BOM { try prepare(track, data: Data(decoded.text.utf8), offset: offset, path: path()) }
                default: break
                }
            }
        }

        if let seconds = containerSample {
            let internalText = subtitles.filter { !$0.isExternal && clipsInMKVSample($0) }
            for source in Set(internalText.map(\.source)).sorted(by: { $0.path < $1.path }) {
                let tracks = internalText.filter { $0.source == source }
                let offset = plan.muxOffset(for: source)
                let origin: Double, counts: [Int: Int]?
                var args = ["-v", "error", "-nostdin", "-copyts"]
                if source.pathExtension.lowercased() == "mkv", source.path.rangeOfCharacter(from: .newlines) == nil {
                    // Bound the demuxer itself. A limit on subtitle frames can still read as far as the next cue.
                    let manifest = try path(extension: "ffconcat")
                    let input = source.path.replacingOccurrences(of: "'", with: "'\\''", options: .literal)
                    // Leave room for reordered packets. Inpoint zero preserves the original packet timestamps.
                    let outpoint = seconds - min(offset, 0) + 1
                    try "ffconcat version 1.0\nfile '\(input)'\ninpoint 0\noutpoint \(outpoint)\n"
                        .write(to: manifest, atomically: true, encoding: .utf8)
                    args += ["-f", "concat", "-safe", "0", "-protocol_whitelist", "file", "-auto_convert", "0", "-i", manifest.path]
                    origin = 0
                    counts = nil
                } else {
                    origin = try mkvTimeOrigin(source, request: request, tools: tools, runner: runner, log: log)
                    counts = try packetCounts(tracks, origin: origin, offset: offset, seconds: seconds,
                                              tools: tools, runner: runner, job: plan.output, log: log)
                    args += ["-i", source.path]
                }
                var outputs: [(Track, URL)] = []
                for track in tracks {
                    let count = counts?[track.index]
                    if counts != nil && count == nil { omitted.append(track.id); continue }
                    let file = try path()
                    args += ["-map", "0:\(track.index)", "-c:s", "srt"]
                    if let count { args += ["-frames:s", String(count)] }
                    args.append(file.path)
                    outputs.append((track, file))
                }
                guard !outputs.isEmpty else { continue }
                _ = try runner.run(ToolCommand(tools["ffmpeg"], args), job: plan.output.lastPathComponent,
                                   stage: LogStage.subtitleCopies, source: source, log: log)
                for (track, file) in outputs {
                    let text = try String(contentsOf: file, encoding: .utf8)
                    let clipped = try adjust(text, offset: offset - origin, until: seconds)
                    try prepare(track, data: clipped, offset: 0, path: file)
                }
            }
        }
        request.tracks = request.tracks.compactMap { track in
            omitted.contains(track.id) ? nil : replacements[track.id] ?? track
        }
        return Prepared(plan: RemuxPlan(request: request, output: plan.output, subtitles: plan.subtitles), omitted: omitted, inputs: inputs)
    }

    private static func mkvTimeOrigin(_ source: URL, request: RemuxRequest, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Double {
        let bytes = try tools.metadata.read(source, query: .probe, tools: tools, runner: runner, log: log)
        let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        let format = json?["format"] as? [String: Any]
        let name = format?["format_name"] as? String ?? ""
        if name == "mpegts" { return format.flatMap(MediaTime.start) ?? 0 }
        guard name.split(separator: ",").contains("mp4") else { return 0 }
        // mkvmerge no longer reads the clipped subtitles, unless nothing else comes from this source.
        let chosen = request.chosen.filter { $0.source == source }, read = chosen.filter { !clipsInMKVSample($0) }
        let selected = Set((read.isEmpty ? chosen : read).map(\.index))
        let streams = json?["streams"] as? [[String: Any]] ?? []
        return streams.compactMap { stream -> Double? in
            guard let index = stream["index"] as? Int, selected.contains(index) else { return nil }
            return MediaTime.start(of: stream)
        }.min() ?? 0
    }

    private static func packetCounts(_ tracks: [Track], origin: Double, offset: Double, seconds: Double,
                                     tools: Tools, runner: ToolRunner, job: URL, log: @escaping LogSink) throws -> [Int: Int] {
        let source = tracks[0].source
        let textSizes = Dictionary(uniqueKeysWithValues: tracks.map { ($0.index, $0.codec == "mov_text" ? 2 : 0) })
        // Probe all streams to bound the read before requesting a fixed number of subtitle packets.
        let interval = String(seconds - min(offset, 0) + 1)
        let command = ToolCommand(tools["ffprobe"], ["-v", "error", "-read_intervals", "%+" + interval,
            "-show_packets", "-show_entries", "packet=stream_index,pts_time,size", "-of", "compact=p=1:nk=1", source.path])
        let packets = Mutex((seen: [Int: Int](), inSample: [Int: Int]()))
        _ = try runner.run(command, job: job.lastPathComponent, stage: LogStage.subtitleCopies, source: source) { event in
            guard event.level == .tool, event.message.hasPrefix("packet|") else { log(event); return }
            let fields = event.message.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count >= 4, let index = Int(fields[1]), let minimum = textSizes[index],
                  let size = Int(fields[3]), size > minimum, let pts = Double(fields[2]) else { return }
            packets.withLock {
                $0.seen[index, default: 0] += 1
                if pts - origin + offset < seconds { $0.inSample[index] = $0.seen[index] }
            }
        }
        return packets.withLock { $0.inSample }
    }
}
