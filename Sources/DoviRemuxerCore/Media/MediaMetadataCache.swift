import Foundation

/// Session-only results of read-only metadata queries, shared by consumers of the same Tools.
final class MediaMetadataCache: @unchecked Sendable {
    struct CachedAsset {
        let asset: MediaAsset
        let sampledDV: Bool
    }
    enum Query: Hashable {
        case probe, video, hdr, prores, mediaInfo, mediaInfoText, mkvIdentify
        case videoPacketPrefix(Int?)
        case rpuSummary, rpuFrame(Int)

        var tool: String {
            switch self {
            case .mediaInfo, .mediaInfoText: "mediainfo"
            case .mkvIdentify: "mkvmerge"
            case .rpuSummary, .rpuFrame: "dovi_tool"
            default: "ffprobe"
            }
        }
        func arguments(for source: URL) -> [String] {
            let readsLayers = DualTrackDV7.canBeSignalled(in: source)
            switch self {
            case .mkvIdentify: return ["-J"]
            case .mediaInfo: return ["--Output=JSON"]
            case .mediaInfoText: return []
            case .rpuSummary: return ["info", "-s"]
            case .rpuFrame(let index): return ["info", "-f", String(index)]
            case .probe:
                let groups = readsLayers ? ["-show_stream_groups"] : []
                return ["-v", "error", "-show_format", "-show_streams", "-show_chapters"] + groups + ["-of", "json"]
            case .videoPacketPrefix(let index):
                return ["-v", "error", "-select_streams", index.map(String.init) ?? "V:0", "-read_intervals", "%+#8",
                        "-show_entries", "packet=pts,flags", "-of", "json"]
            case .video, .hdr:
                let frames = self == .hdr ? ["-read_intervals", "%+#5", "-show_frames"] : []
                let sideData = source.pathExtension.lowercased() == "mp4" ? DualTrackDV7.mp4SideDataEntries : "stream_side_data=dv_profile"
                let entries = "format=duration,start_time:stream=index,id,codec_type,codec_name,width,height,avg_frame_rate,r_frame_rate,nb_frames,duration,start_time,color_transfer,color_primaries,color_range:" + sideData
                    + (self == .hdr ? ":frame=stream_index:frame_side_data=max_content,max_luminance" : "")
                    + (readsLayers ? ":" + DualTrackDV7.probeEntries : "")
                return ["-v", "error", "-select_streams", readsLayers ? "V" : "V:0"] + frames + ["-show_entries", entries, "-of", "json"]
            case .prores:
                return ["-v", "error", "-select_streams", "V:0", "-show_entries",
                        "stream=codec_type,codec_name,codec_tag_string,width,height,avg_frame_rate,nb_frames,color_transfer:format_tags=" + ProResProvenance.tag, "-of", "json"]
            }
        }
        func run(_ source: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Data {
            try runner.run(ToolCommand(tools[tool], arguments(for: source) + [source.path], allowedExitCodes: self == .mkvIdentify ? [0, 1] : [0]),
                           job: source.lastPathComponent, stage: LogStage.metadata, source: source, capture: true, log: log)
        }
    }
    private struct Key: Hashable { let stamp: FileStamp; let query: Query }
    private final class Flight {
        let runner: ToolRunner
        var result: Result<Data, Error>?
        init(runner: ToolRunner) { self.runner = runner }
    }
    private let lock = NSCondition()
    private var flights: [Key: Flight] = [:]
    private var results = LRUCache<Key, Data>(capacity: 1000)
    private var assets = LRUCache<FileStamp, CachedAsset>(capacity: 128)

    func asset(_ stamp: FileStamp) -> CachedAsset? { lock.withLock { assets[stamp] } }
    func cached(_ stamp: FileStamp, query: Query) -> Data? { lock.withLock { results[Key(stamp: stamp, query: query)] } }
    func remember(_ data: Data, stamp: FileStamp, query: Query) {
        lock.withLock { results[Key(stamp: stamp, query: query)] = data }
    }
    func remember(_ asset: MediaAsset, stamp: FileStamp, sampledDV: Bool) {
        lock.withLock {
            if sampledDV || assets[stamp]?.sampledDV != true { assets[stamp] = CachedAsset(asset: asset, sampledDV: sampledDV) }
        }
    }

    func read(_ source: URL, query: Query, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Data {
        try runner.checkCancellation()
        let stamp = try FileStamp(source), key = Key(stamp: stamp, query: query)
        // Reuse both completed and running queries that contain every requested field.
        let queries: [Query] = switch query {
        case .video: [.video, .probe, .hdr]
        case .prores: [.prores, .probe]
        default: [query]
        }
        let keys = queries.map { Key(stamp: stamp, query: $0) }
        while true {
            try runner.checkCancellation()
            lock.lock()
            for candidate in keys {
                if let cached = results[candidate] { lock.unlock(); return cached }
            }
            if let candidate = keys.first(where: { flights[$0] != nil }), let flight = flights[candidate] {
                while flight.result == nil {
                    _ = lock.wait(until: Date(timeIntervalSinceNow: 0.05))
                    lock.unlock()
                    try runner.checkCancellation()
                    lock.lock()
                }
                let result = flight.result!
                lock.unlock()
                try runner.checkCancellation()
                if case .failure = result {
                    // A broader query may fail where this one works. Another reader's Stop
                    // or timeout must also leave this reader free to finish its own request.
                    if candidate != key { continue }
                    do { try flight.runner.checkCancellation() }
                    catch { continue }
                }
                return try result.get()
            }
            let flight = Flight(runner: runner)
            flights[key] = flight
            lock.unlock()
            let result = Result { () throws -> Data in
                let data = try query.run(source, tools: tools, runner: runner, log: log)
                guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("File changed while reading metadata: \(source.path)")) }
                switch query {
                case .mediaInfoText: break
                case .rpuSummary: _ = try RPUSummary(text: String(decoding: data, as: UTF8.self))
                case .rpuFrame:
                    let text = String(decoding: data, as: UTF8.self)
                    guard let start = text.firstIndex(of: "{"), let json = text[start...].data(using: .utf8),
                          try JSONSerialization.jsonObject(with: json) is [String: Any] else {
                        throw DoviRemuxerError(localized("Invalid RPU frame data."))
                    }
                default:
                    guard try JSONSerialization.jsonObject(with: data) is [String: Any] else { throw DoviRemuxerError(localized("Invalid metadata: \(source.path)")) }
                }
                return data
            }
            lock.withLock {
                if case .success(let data) = result { results[key] = data }
                flight.result = result
                flights[key] = nil
                lock.broadcast()
            }
            return try result.get()
        }
    }
}
