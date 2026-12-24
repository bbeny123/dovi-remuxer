import Foundation
import CoreGraphics
import ImageIO
import Synchronization

public struct ActiveArea: Codable, Hashable, Sendable {
    public var top: Int
    public var bottom: Int
    public var left: Int
    public var right: Int
    public init(top: Int = 0, bottom: Int = 0, left: Int = 0, right: Int = 0) {
        self.top = top; self.bottom = bottom; self.left = left; self.right = right
    }
    // Configuration tables may omit margins; external metadata must still supply all four.
    struct Defaults: Decodable {
        var value = ActiveArea()
        private enum CodingKeys: String, CodingKey { case top, bottom, left, right }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.top) { value.top = try values.decode(Int.self, forKey: .top) }
            if values.contains(.bottom) { value.bottom = try values.decode(Int.self, forKey: .bottom) }
            if values.contains(.left) { value.left = try values.decode(Int.self, forKey: .left) }
            if values.contains(.right) { value.right = try values.decode(Int.self, forKey: .right) }
        }
    }
    public func validate(width: Int? = nil, height: Int? = nil, includeL5Prefix: Bool = true) throws {
        guard [top, bottom, left, right].allSatisfy({ $0 >= 0 }) else {
            throw DoviRemuxerError(localized("L5 margins must be non-negative."))
        }
        if let height, top >= height || bottom >= height - top {
            throw DoviRemuxerError(includeL5Prefix ? localized("L5: Top + Bottom must be < \(height)") : localized("Top + Bottom must be < \(height)"))
        }
        if let width, left >= width || right >= width - left {
            throw DoviRemuxerError(includeL5Prefix ? localized("L5: Left + Right must be < \(width)") : localized("Left + Right must be < \(width)"))
        }
        guard [top, bottom, left, right].allSatisfy({ $0 <= 65535 }) else {
            throw DoviRemuxerError(localized("L5 margins exceed the supported range."))
        }
    }
    public var text: String { localized("Top \(top) · Bottom \(bottom) · Left \(left) · Right \(right)") }
}

public struct VideoDetails: Codable, Sendable {
    public let codec: String
    public let width: Int
    public let height: Int
    public let fps: Double
    public let estimatedFPS: Bool
    public let duration: Double?
    public let startTime: Double
    public let transfer: String
    public let primaries: String
    public let peakNits: Double?
    public let colorRange: String?
    public let dvProfile: Int?
    package var dualTrackDV7: DualTrackDV7?
    public var isHDR: Bool { ["smpte2084", "arib-std-b67"].contains(transfer) || primaries == "bt2020" }
    static func primaryStream(in streams: [[String: Any]], dualTrack: DualTrackDV7? = nil) -> [String: Any]? {
        if let dualTrack { return streams.first { $0["index"] as? Int == dualTrack.base } }
        // Full-probe cache entries include covers; match FFmpeg's uppercase V selector.
        return streams.first { $0["codec_type"] as? String == "video" && ($0["disposition"] as? [String: Int])?["attached_pic"] != 1 }
    }
    static func frameRate(in stream: [String: Any], source: URL) -> Double? {
        // The raw HEVC demuxer can report a default average of 25 alongside the actual bitstream rate.
        let rates = source.pathExtension.lowercased() == "hevc" ? ["r_frame_rate", "avg_frame_rate"] : ["avg_frame_rate", "r_frame_rate"]
        return rates.compactMap { stream[$0] as? String }.compactMap { try? MediaTime.fps($0) }.first
    }
    public static func read(_ source: URL, frameMetadata: Bool = false, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> Self {
        try runner.checkCancellation()
        let stamp = try FileStamp(source)
        let mediaInfo = tools.metadata.cached(stamp, query: .mediaInfo)
        if frameMetadata, let header = tools.metadata.cached(stamp, query: .probe) {
            let video = try decode(header, source: source, mediaInfo: mediaInfo)
            if !video.isHDR || video.peakNits != nil { return video }
        }
        let data = try tools.metadata.read(source, query: frameMetadata ? .hdr : .video, tools: tools, runner: runner, log: log)
        return try decode(data, source: source, mediaInfo: mediaInfo)
    }
    private static func decode(_ data: Data, source: URL, mediaInfo: Data?) throws -> Self {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let streams = object["streams"] as? [[String: Any]] ?? []
        let pair = DualTrackDV7.read(object, source: source)
        guard let stream = primaryStream(in: streams, dualTrack: pair),
              let width = stream["width"] as? Int, let height = stream["height"] as? Int, width > 0, height > 0 else {
            throw DoviRemuxerError(localized("No video found."))
        }
        let format = object["format"] as? [String: Any] ?? [:]
        let fps = frameRate(in: stream, source: source)
        let duration = (stream["duration"] as? String).flatMap(Double.init) ?? (format["duration"] as? String).flatMap(Double.init)
        let startTime = MediaTime.start(of: stream) ?? MediaTime.start(of: format) ?? 0
        let frames = object["frames"] as? [[String: Any]] ?? []
        let videoFrames = frames.filter { $0["stream_index"] as? Int == stream["index"] as? Int }
        let sideData = (stream["side_data_list"] as? [[String: Any]] ?? [])
            + videoFrames.flatMap { $0["side_data_list"] as? [[String: Any]] ?? [] }
        let report = mediaInfo.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let media = report?["media"] as? [String: Any]
        let reportedVideos = (media?["track"] as? [[String: Any]])?.filter { $0["@type"] as? String == "Video" } ?? []
        let reportedVideo: [String: Any]?
        if pair == nil {
            reportedVideo = reportedVideos.first
        } else if let id = trackID(stream["id"]) {
            reportedVideo = reportedVideos.first { trackID($0["ID"]) == id }
        } else {
            reportedVideo = nil
        }
        let maxCLL = sideData.compactMap { ($0["max_content"] as? NSNumber)?.doubleValue }.max()
            ?? (reportedVideo?["MaxCLL"] as? String).flatMap(Double.init) ?? 0
        let mastering = sideData.compactMap { entry -> Double? in
            guard let text = entry["max_luminance"] as? String else { return nil }
            let parts = text.split(separator: "/")
            guard parts.count == 2, let value = Double(parts[0]), let denominator = Double(parts[1]), denominator > 0 else { return nil }
            return value / denominator
        }.max() ?? (reportedVideo?["MasteringDisplay_Luminance_Max"] as? String).flatMap(Double.init) ?? 0
        let peak = maxCLL >= 1000 ? maxCLL : mastering
        let profile = (stream["side_data_list"] as? [[String: Any]])?.compactMap { $0["dv_profile"] as? Int }.first
        return Self(codec: stream["codec_name"] as? String ?? "", width: width, height: height, fps: fps ?? MediaTime.defaultFPS, estimatedFPS: fps == nil,
                    duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                    startTime: startTime, transfer: stream["color_transfer"] as? String ?? "",
                    primaries: stream["color_primaries"] as? String ?? "", peakNits: peak.isFinite && peak >= 1000 ? peak : nil,
                    colorRange: stream["color_range"] as? String,
                    dvProfile: pair == nil ? profile : 7, dualTrackDV7: pair)
    }
    static func trackID(_ value: Any?) -> Int? {
        guard let text = (value as? String)?.lowercased() else { return value as? Int }
        return text.hasPrefix("0x") ? Int(text.dropFirst(2), radix: 16) : Int(text)
    }
}

public struct CapturedFrame: Sendable {
    public let image: URL
    public let seconds: Double
    public let video: VideoDetails
    public let previewWarning: String?
    public let luminance: URL?
    private let source: URL
    private let imageFile: FileStamp
    private let luminanceFile: FileStamp?
    private struct BarsKey: Hashable {
        let image: FileStamp; let threshold: Double; let tolerance: Double
        let refinement: Int; let edgeThreshold: Int
        let stableRefinement: Bool; let subBlackRefinement: Bool; let protectBrightDetails: Bool
        let brightRun: Int; let brightThreshold: Int
    }
    private static let areas = Mutex(LRUCache<BarsKey, Result<ActiveArea, Error>>(capacity: 256))
    public var isCurrent: Bool {
        (try? FileStamp(image)) == imageFile && (luminance.map { try? FileStamp($0) } ?? nil) == luminanceFile
    }
    private struct Metadata: Codable {
        let seconds: Double
        let video: VideoDetails
        let previewWarning: String?
    }

    public static func keyframe(_ source: URL, seconds: Double, toneMap: HDRToneMap = .reinhard, videoDetails: VideoDetails? = nil, tools: Tools, temp: URL, runner: ToolRunner,
                                log: @escaping LogSink = { _ in }) throws -> Self {
        _ = try MediaTime.timestamp(seconds)
        let rawHEVC = source.pathExtension.lowercased() == "hevc"
        guard !source.isRPU else { throw DoviRemuxerError(localized("Standalone RPU contains no video. Choose a video for the L5 preview.")) }
        guard !rawHEVC || seconds == 0 else { throw DoviRemuxerError(localized("Raw HEVC has no index for fast seeking. Choose a video in a container or frame 0.")) }
        // Info, Remux and queued jobs can capture the same video together, but its working folder allows one job.
        return try RPUService.withOperationLock(frameLock, runner: runner) {
            try captureKeyframe(source, seconds: seconds, toneMap: toneMap, videoDetails: videoDetails, tools: tools, temp: temp, runner: runner, log: log)
        }
    }

    private static let frameLock = NSLock()
    private static func captureKeyframe(_ source: URL, seconds: Double, toneMap: HDRToneMap, videoDetails: VideoDetails?, tools: Tools, temp: URL, runner: ToolRunner,
                                        log: @escaping LogSink) throws -> Self {
        let rawHEVC = source.pathExtension.lowercased() == "hevc"
        let sourceStamp = try FileStamp(source)
        let seconds = tools.l5.seek(source: sourceStamp, seconds: seconds, toneMap: toneMap, temp: temp)
        let workspace = try TaskWorkspace(input: source, kind: "frame", root: temp, runner: runner) { event in
            // Capture and detection below supply frame-specific messages, preserving tool diagnostics.
            if event.stage == "L5 frame", [.stage, .success, .reused].contains(event.level) { return }
            log(event)
        }
        let settings = "keyframe-v9|\(seconds)|\(toneMap.rawValue)"
        let image = workspace.artifact("frame", settings: settings, extension: "png")
        let metadata = workspace.artifact("frame", settings: settings, extension: "json")
        let cachedVideo = try? JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadata)).video
        let video = try videoDetails ?? cachedVideo ?? VideoDetails.read(source, frameMetadata: toneMap != .none, tools: tools, runner: runner, log: log)
        let luminance = video.isHDR ? workspace.artifact("luminance", settings: settings, extension: "png") : nil
        let outputs = [image, metadata] + (luminance.map { [$0] } ?? [])
        var captured = false
        let files = try workspace.stage("L5 frame", inputs: [source], settings: settings, outputs: outputs) { files in
            captured = true
            log(LogEvent(job: source.lastPathComponent, stage: "L5 frame", source: source, level: .stage,
                         message: localized("Capturing frame ~\(Int((seconds * video.fps).rounded()))…")))
            let warning = video.isHDR ? toneMap.warning : nil
            if let warning { log(LogEvent(job: source.lastPathComponent, stage: localized("HDR preview"), source: source, level: .warning, message: warning)) }
            let filter = (toneMap.filter(for: video) ?? "format=rgb24") + ",showinfo"
            let map = video.dualTrackDV7.map { "0:\($0.base)" } ?? "0:V:0"
            var actual: Double?
            // Some TS demuxers seek forward. Near EOF retry slightly earlier, still decoding keyframes only.
            let seeks = seconds > 0 ? [seconds, max(0, seconds - 10)] : [seconds]
            for seek in seeks {
                try runner.checkCancellation()
                let timing = FrameTiming()
                let sink: LogSink = { event in
                    timing.accept(event)
                    // FFmpeg still logs final stats with -nostats at info level.
                    if event.level == .tool, event.message.hasPrefix("[info] frame=") { return }
                    log(event)
                }
                let seekArguments = rawHEVC ? ["-fflags", "+genpts"] : ["-seek_timestamp", "1", "-ss", String(video.startTime + seek), "-noaccurate_seek"]
                // showinfo supplies the actual keyframe time; level tags let the log hide its diagnostics.
                var arguments = ["-hide_banner", "-nostats", "-loglevel", "level+info", "-nostdin", "-skip_frame", "nokey"] + seekArguments
                    + ["-copyts", "-noautorotate", "-apply_cropping", "codec", "-i", source.path]
                if luminance != nil {
                    // Keep nominal Y at 16-bit precision without upsampling chroma before discarding it.
                    let luma = "format=yuv420p16le|yuv422p16le|yuv444p16le,extractplanes=y,format=gray16be"
                    arguments += ["-filter_complex", "[\(map)]split=2[preview][source];[preview]\(filter)[rgb];[source]\(luma)[y]", "-map", "[rgb]"]
                } else { arguments += ["-map", map, "-vf", filter] }
                let outputArguments = ["-map_metadata", "-1", "-map_chapters", "-1", "-frames:v", "1", "-compression_level", "1", "-update", "1"]
                arguments += outputArguments + [files[0].path]
                if luminance != nil { arguments += ["-map", "[y]"] + outputArguments + [files[2].path] }
                _ = try runner.run(ToolCommand(tools["ffmpeg"], arguments), job: source.lastPathComponent,
                    stage: localized("L5 frame"), source: source, log: sink)
                if let pts = timing.first, FileManager.default.fileExists(atPath: files[0].path) { actual = max(0, pts - video.startTime); break }
            }
            guard let actual, actual.isFinite else { throw DoviRemuxerError(localized("Could not capture a nearby keyframe. Choose an earlier frame.")) }
            let result = Metadata(seconds: actual, video: video, previewWarning: warning)
            try JSONEncoder().encode(result).write(to: files[1], options: .atomic)
        }
        let frame = try workspace.withInputs(files) {
            let result = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadata))
            let index = Int((result.seconds * result.video.fps).rounded())
            log(LogEvent(job: source.lastPathComponent, stage: "L5 frame", source: source, level: captured ? .success : .reused,
                         message: captured ? localized("Captured frame ~\(index)") : localized("Using cached frame ~\(index)")))
            return Self(image: image, seconds: result.seconds, video: result.video, previewWarning: result.previewWarning, luminance: luminance, source: source, imageFile: files[0], luminanceFile: luminance == nil ? nil : files[2])
        }
        tools.l5.remember(frame, source: sourceStamp, seek: seconds, toneMap: toneMap, temp: temp)
        return frame
    }

    /// Preview tone mapping must not erase faint source luminance at the HDR image edges.
    public func detectBars(settings: L5DetectionSettings = .init(), log: LogSink = { _ in }) throws -> ActiveArea {
        try settings.validate()
        guard isCurrent else { throw DoviRemuxerError(localized("L5 frame image changed. Capture it again.")) }
        let sourceLuminance = video.isHDR && settings.hdrLuminance
        let key = BarsKey(image: sourceLuminance ? (luminanceFile ?? imageFile) : imageFile,
                          threshold: sourceLuminance ? settings.hdrThreshold : Double(settings.threshold), tolerance: settings.pixelTolerance,
                          refinement: settings.edgeRefinement, edgeThreshold: settings.edgeThreshold,
                          stableRefinement: settings.stableRefinement, subBlackRefinement: settings.subBlackRefinement,
                          protectBrightDetails: settings.protectBrightDetails, brightRun: settings.brightRun, brightThreshold: settings.brightThreshold)
        func completed(_ result: Result<ActiveArea, Error>, reused: Bool) throws -> ActiveArea {
            let area = try result.get()
            log(LogEvent(job: source.lastPathComponent, stage: "L5 frame", source: source, level: reused ? .reused : .success,
                         message: localized("L5 for frame ~\(Int((seconds * video.fps).rounded())) · T \(area.top) · B \(area.bottom) · L \(area.left) · R \(area.right)")))
            guard isCurrent else { throw DoviRemuxerError(localized("L5 frame image changed. Capture it again.")) }
            return area
        }
        if let result = Self.areas.withLock({ $0[key] }) { return try completed(result, reused: true) }
        let result = Result {
            let area = try analyseBars(settings: settings)
            guard isCurrent else { throw DoviRemuxerError(localized("L5 frame image changed. Capture it again.")) }
            return area
        }
        Self.areas.withLock { $0[key] = result }
        return try completed(result, reused: false)
    }
    private func analyseBars(settings: L5DetectionSettings) throws -> ActiveArea {
        let sourceLuminance = video.isHDR && settings.hdrLuminance
        let file = sourceLuminance ? luminance : image
        guard let file, let source = CGImageSourceCreateWithURL(file as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width > 0, cg.height > 0, cg.width <= 65535, cg.height <= 65535, cg.width * cg.height <= 64_000_000 else {
            throw DoviRemuxerError(localized("Cannot read L5 frame image."))
        }
        let width = cg.width, height = cg.height
        if sourceLuminance {
            guard cg.bitsPerComponent == 16, cg.bitsPerPixel == 16,
                  let data = cg.dataProvider?.data, CFDataGetLength(data) >= cg.bytesPerRow * height,
                  let bytes = CFDataGetBytePtr(data) else { throw DoviRemuxerError(localized("Cannot decode L5 frame pixels.")) }
            // No color-space conversion: PNG stores source Y, not display brightness.
            let littleEndian = cg.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Little
            let stride = cg.bytesPerRow
            let black = video.colorRange == "pc" ? 0.0 : 4096.0
            let white = video.colorRange == "pc" ? 65535.0 : 60160.0
            return try withExtendedLifetime(data) {
                try L5BarDetection.detect(width: width, height: height, threshold: settings.hdrThreshold / 255 * (white - black),
                                          settings: settings, signalRange: white - black) { x, y in
                    let i = y * stride + x * 2
                    let value = littleEndian ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 : Int(bytes[i]) << 8 | Int(bytes[i + 1])
                    return Double(value) - black
                }
            }
        } else {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                // Converting BT.709 to sRGB in 8 bits can round near-black image content down to zero.
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: cg.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                    throw DoviRemuxerError(localized("Cannot decode L5 frame pixels."))
                }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            return try L5BarDetection.detect(width: width, height: height, threshold: Double(settings.threshold), settings: settings) { x, y in
                let i = (y * width + x) * 4
                return Double(max(pixels[i], pixels[i + 1], pixels[i + 2]))
            }
        }
    }
}

private final class FrameTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double?
    var first: Double? { lock.withLock { value } }
    func accept(_ event: LogEvent) {
        guard event.level == .tool, event.message.contains("showinfo"), let range = event.message.range(of: "pts_time:"),
              let text = event.message[range.upperBound...].split(whereSeparator: \.isWhitespace).first, let pts = Double(text) else { return }
        lock.withLock { if value == nil { value = pts } }
    }
}
