import Foundation
import Synchronization

enum RemuxMux {
    static func matroska(_ tools: Tools, _ arguments: [String]) -> ToolCommand {
        ToolCommand(tools["mkvmerge"], ["--ui-language", "en_US"] + arguments, allowedExitCodes: [0, 1])
    }

    static func run(_ command: ToolCommand, tools: Tools, runner: ToolRunner, job: URL,
                    stage: String, source: URL, log: @escaping LogSink) throws {
        try requiringCompleteInputs(matroska: command.executable == tools["mkvmerge"], log: log) { sink in
            _ = try runner.run(command, job: job.lastPathComponent, stage: stage, source: source, log: sink)
        }
    }

    /// A sample can be complete although FFmpeg, reading ahead, reaches the end of a truncated file.
    static func requiringCompleteInputs<Result>(matroska isMatroska: Bool = false, sample: Bool = false, log: @escaping LogSink,
                                                _ operation: (@escaping LogSink) throws -> Result) throws -> Result {
        let incomplete = Mutex(false)
        func check() throws {
            if incomplete.withLock({ $0 }) { throw DoviRemuxerError(localized("An input could not be read completely.")) }
        }
        let sink: LogSink = { event in
            // mkvmerge can stop reading a track and still finish writing the file with exit code 1.
            if !sample, event.level == .tool {
                let message = event.message
                let aborted = isMatroska && message.hasPrefix("Warning: ")
                    && (message.hasSuffix("Aborting.") || message.hasSuffix("Aborting this file."))
                // FFmpeg can exit successfully after a demuxer I/O error, even with -xerror.
                let prematureEnd = !isMatroska && message.hasPrefix("[in#")
                    && (message.hasSuffix("File ended prematurely") || message.hasSuffix(": partial file")
                        || message.contains("Error during demuxing"))
                if aborted || prematureEnd { incomplete.withLock { $0 = true } }
            }
            log(event)
        }
        do {
            let result = try operation(sink)
            try check()
            return result
        } catch let error as ToolFailure {
            // A truncated stream can also fail its consumer, for example as a video without RPU.
            try check()
            throw error
        }
    }

    static func omitLateSampleAudio(from plan: RemuxPlan, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> RemuxPlan {
        guard plan.format == .mp4, let seconds = plan.request.options.sampleSeconds else { return plan }
        var request = plan.request
        let tracks = request.chosen
        let videoSource = tracks.video?.source
        let audioSources = Set(tracks.filter { $0.kind == .audio }.map(\.source))
        for source in plan.sources where audioSources.contains(source) {
            let data = try tools.metadata.read(source, query: .probe, tools: tools, runner: runner, log: log)
            guard let probe = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let format = probe["format"] as? [String: Any], let streams = probe["streams"] as? [[String: Any]] else { continue }
            let starts = Dictionary(uniqueKeysWithValues: streams.compactMap { stream -> (Int, Double)? in
                guard let index = stream["index"] as? Int, let time = MediaTime.start(of: stream) else { return nil }
                return (index, time)
            })
            let selected = tracks.filter { $0.source == source }
            let isTransport = format["format_name"] as? String == "mpegts"
            // FFmpeg rebases transport input to the earliest selected stream.
            let origin = (isTransport ? selected.compactMap { starts[$0.index] }.min() : nil) ?? MediaTime.start(of: format)
            guard let origin else { continue }
            let offset = plan.ffmpegInputOffset(for: source, videoSource: videoSource)
            var late = Set(selected.filter {
                $0.kind == .audio && starts[$0.index].map { $0 - origin + offset >= seconds } == true
            }.map(\.index))
            if isTransport, !late.isEmpty {
                // Stream starts from ffprobe still include any jumps that FFmpeg corrects while remuxing.
                let present = try transportSampleStreams(source, selected: selected, offset: offset, seconds: seconds,
                                                         output: plan.output, tools: tools, runner: runner, log: log)
                late.subtract(present)
            }
            for i in request.tracks.indices where request.tracks[i].source == source && late.contains(request.tracks[i].index) {
                request.tracks[i].selected = false
            }
        }
        return RemuxPlan(request: request, output: plan.output, subtitles: plan.subtitles)
    }

    private static func transportSampleStreams(_ source: URL, selected: [Track], offset: Double, seconds: Double,
                                               output: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Set<Int> {
        var args = ["-v", "error", "-nostdin", "-xerror"]
        if offset != 0 { args += ["-itsoffset", String(offset)] }
        args += ["-i", source.path]
        for track in selected { args += ["-map", "0:\(track.index)"] }
        args += ["-c", "copy", "-t", String(seconds), "-f", "framecrc", "-"]
        let report = try runner.run(ToolCommand(tools["ffmpeg"], args), job: output.lastPathComponent,
                                    stage: LogStage.metadata, source: source, capture: true, log: log)
        let indices = String(decoding: report, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            guard let comma = line.firstIndex(of: ","), let index = Int(line[..<comma]), selected.indices.contains(index) else { return nil }
            return selected[index].index
        }
        return Set(indices)
    }

    /// FFmpeg can read what is left of a truncated file and still succeed. Headers alone prove the missing data.
    /// Returns whether the container declares its length.
    @discardableResult
    static func checkContainerLength(_ file: FileStamp) throws -> Bool {
        let source = URL(fileURLWithPath: file.path), type = source.pathExtension.lowercased()
        guard ["mkv", "mp4"].contains(type) else { return false }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        if type == "mp4" {
            guard try !MP4DolbyVision.isTruncated(handle, size: UInt64(file.size)) else {
                throw DoviRemuxerError(localized("MP4 input ends before its declared data size: \(file.path)"))
            }
            return true
        }
        let header = Array(try handle.read(upToCount: 4096) ?? Data())
        func size(at offset: Int) -> (value: UInt64, end: Int)? {
            guard header.indices.contains(offset), header[offset] != 0 else { return nil }
            let width = header[offset].leadingZeroBitCount + 1
            let end = offset + width
            guard end <= header.count else { return nil }
            var value = UInt64(header[offset] & (0xff >> width))
            for byte in header[(offset + 1)..<end] { value = (value << 8) | UInt64(byte) }
            guard value != (UInt64(1) << (width * 7)) - 1 else { return nil } // Unknown EBML size.
            return (value, end)
        }
        guard header.starts(with: [0x1a, 0x45, 0xdf, 0xa3]), let ebml = size(at: 4),
              ebml.value <= UInt64(header.count - ebml.end) else { return false }
        let segment = ebml.end + Int(ebml.value)
        guard header.dropFirst(segment).starts(with: [0x18, 0x53, 0x80, 0x67]),
              let declared = size(at: segment + 4), declared.end <= file.size else { return false }
        // A declared Segment that extends past EOF proves truncation without scanning any clusters.
        if declared.value > UInt64(file.size - declared.end) {
            throw DoviRemuxerError(localized("Matroska input ends before its declared segment size: \(file.path)"))
        }
        return true
    }
}
