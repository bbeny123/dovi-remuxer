import Foundation

enum RemuxMKVMetadata {
    static let muxVersion = "mkv-mux-v10"

    struct DefaultDuration: Hashable, Codable, Sendable {
        let nanoseconds: Int64?

        var editArguments: [String] {
            if let nanoseconds { return ["--set", "default-duration=\(nanoseconds)"] }
            return ["--delete", "default-duration"]
        }
    }

    struct SourceClock: Hashable, Codable, Sendable {
        let timeBase: String?
        let isMatroska: Bool
    }

    struct TimestampScale: Sendable {
        let value: Int
        let sampleGrid: Int?
        fileprivate let maximum: Int

        func forMuxing(_ plan: RemuxPlan, runner: ToolRunner) throws -> Int {
            guard let sampleGrid else { return value }
            let subtitles = plan.request.chosen.filter { $0.kind == .subtitles && $0.isExternal }.map(\.source)
            let grid = try subtitleGrid(sampleGrid, subtitles: subtitles, plan: plan, runner: runner)
            return limitedScale(grid, maximum: maximum)
        }
    }

    static func outputDefaultDuration(_ plan: RemuxPlan, video: Track?, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> DefaultDuration? {
        guard plan.format == .mkv else { return nil }
        if plan.request.options.videoTimestamps != nil { return plan.request.options.replacementVideoMetadata?.mkvDefaultDuration }
        if let video, ["ts", "m2ts"].contains(video.source.pathExtension.lowercased()) {
            // mkvmerge would derive the rate from timestamps that may be rounded to milliseconds.
            return try RemuxVideoMetadata.read(video, tools: tools, runner: runner, log: log)?.mkvDefaultDuration
        }
        guard let video, video.source.pathExtension.lowercased() == "mkv", let id = video.mkvID else { return nil }
        let tracks = try videoTracks(identify(video.source, tools: tools, runner: runner, log: log))
        // A direct Matroska copy keeps an explicit value, but mkvmerge can fill in a missing one.
        guard let original = tracks.first(where: { $0["id"] as? Int == id })?["properties"] as? [String: Any],
              original["default_duration"] == nil else { return nil }
        return DefaultDuration(nanoseconds: nil)
    }

    private static func timestampGrid(_ value: String?) -> Int? {
        guard let ratio = value?.split(separator: "/"), ratio.count == 2,
              let numerator = Int(ratio[0]), numerator > 0, let denominator = Int(ratio[1]), denominator > 0 else { return nil }
        let nanoseconds = numerator.multipliedReportingOverflow(by: 1_000_000_000)
        guard !nanoseconds.overflow, nanoseconds.partialValue % denominator == 0 else { return nil }
        return nanoseconds.partialValue / denominator
    }

    /// Matroska has a single TimestampScale for all tracks. Use a common divisor of their clocks and the applied shifts.
    static func timestampScale(_ plan: RemuxPlan, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> TimestampScale? {
        guard plan.format == .mkv else { return nil }
        let chosen = plan.request.chosen
        let hasVideoTimestamps = plan.request.options.videoTimestamps != nil
        let originalClock = hasVideoTimestamps ? plan.request.options.replacementVideoMetadata?.sourceClock : nil
        let clockedTracks = originalClock == nil ? chosen : chosen.filter { $0.kind != .video }
        guard originalClock?.isMatroska == true || clockedTracks.contains(where: { $0.source.pathExtension.lowercased() == "mkv" }) else { return nil }
        let clipsSubtitles = plan.clipsMKVSubtitles
        let tracks = clipsSubtitles ? clockedTracks.filter { !RemuxSubtitles.clipsInMKVSample($0) } : clockedTracks
        let groups = Dictionary(grouping: tracks, by: \.source)
        var grid = originalClock.map { timestampGrid($0.timeBase) ?? 1 } ?? 0
        var subtitles: [URL] = []
        for (source, selected) in groups.sorted(by: { $0.key.path < $1.key.path }) {
            switch source.pathExtension.lowercased() {
            case "hevc": continue // Elementary video has no input PTS.
            case "srt": subtitles.append(source)
            default:
                let indexed = Set(selected.map(\.index))
                let probe = try tools.metadata.read(source, query: .probe, tools: tools, runner: runner, log: log)
                let document = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
                let streams = document?["streams"] as? [[String: Any]] ?? []
                for stream in streams where (stream["index"] as? Int).map(indexed.contains) == true {
                    // A fractional-nanosecond clock cannot be represented exactly by Matroska.
                    grid = gcd(grid, timestampGrid(stream["time_base"] as? String) ?? 1)
                }
            }
        }
        let shiftedTracks = clipsSubtitles ? chosen.filter { !RemuxSubtitles.clipsInMKVSample($0) } : chosen
        for source in Set(shiftedTracks.map(\.source)).subtracting(subtitles) {
            grid = gcd(grid, abs(Int(plan.mkvSyncOffset(for: source))) * 1_000_000)
        }
        // Inferred HEVC timestamps should keep at least the muxer's usual millisecond precision.
        let hasUnclockedVideo = !hasVideoTimestamps && chosen.contains { $0.kind == .video && $0.source.pathExtension.lowercased() == "hevc" }
        let maximumScale = hasUnclockedVideo ? 1_000_000 : 10_000_000
        let conservative = !subtitles.isEmpty || clipsSubtitles ? gcd(grid, 1_000_000) : grid
        if conservative == 0 { return nil }
        // Inspect cues only when the millisecond grid would force rounding. A sample's cues are available after clipping.
        let refine = conservative < 1_000 && grid >= 1_000
        let resolved = refine && !clipsSubtitles ? try subtitleGrid(grid, subtitles: subtitles, plan: plan, runner: runner) : conservative
        return TimestampScale(value: limitedScale(resolved, maximum: maximumScale), sampleGrid: refine && clipsSubtitles ? grid : nil, maximum: maximumScale)
    }

    private static func subtitleGrid(_ initial: Int, subtitles: [URL], plan: RemuxPlan, runner: ToolRunner) throws -> Int {
        var grid = initial
        for source in subtitles {
            try runner.checkCancellation()
            guard let data = try? Data(contentsOf: source),
                  let decoded = try? SubtitleEncoding.decode(data),
                  let document = try? SRTDocument(decoded.text) else { return gcd(grid, 1_000_000) }
            let offset = Int(plan.mkvSyncOffset(for: source))
            for cue in document.cues {
                grid = gcd(grid, abs(Int(cue.start) + offset) * 1_000_000)
                grid = gcd(grid, abs(Int(cue.end) + offset) * 1_000_000)
                if grid <= 1_000 { return grid }
            }
        }
        return grid
    }

    private static func limitedScale(_ grid: Int, maximum: Int) -> Int {
        // mkvmerge supports scales down to one microsecond.
        max(grid > maximum ? gcd(grid, 1_000_000) : grid, 1_000)
    }

    static func gcd(_ first: Int, _ second: Int) -> Int {
        var a = first, b = second
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }

    /// An in-place edit can keep the file stamp on a volume with whole-second dates, such as HFS+. Read an edited file again.
    static func identify(_ url: URL, edited: Bool = false, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> [String: Any] {
        let query = MediaMetadataCache.Query.mkvIdentify
        let data = try edited ? query.run(url, tools: tools, runner: runner, log: log)
            : tools.metadata.read(url, query: query, tools: tools, runner: runner, log: log)
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DoviRemuxerError(localized("Cannot verify remux output."))
        }
        return document
    }

    static func properties(_ url: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> [String: Any] {
        try properties(identify(url, tools: tools, runner: runner, log: log))
    }

    static func properties(_ document: [String: Any]) throws -> [String: Any] {
        guard let container = document["container"] as? [String: Any],
              let properties = container["properties"] as? [String: Any] else {
            throw DoviRemuxerError(localized("Cannot verify remux output."))
        }
        return properties
    }

    static func videoTracks(_ document: [String: Any]) -> [[String: Any]] {
        (document["tracks"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "video" }
    }

    static func titleTags(_ url: URL, title: String, extractor: URL, runner: ToolRunner, log: @escaping LogSink) throws -> Data? {
        let data = try runner.run(ToolCommand(extractor, [url.path, "tags", "-"], allowedExitCodes: [0, 1]),
                                  job: url.lastPathComponent, stage: LogStage.metadata, source: url, capture: true, log: log)
        let xml = try XMLDocument(data: data)
        guard let root = xml.rootElement(), root.name == "Tags" else {
            throw DoviRemuxerError(localized("Cannot read Matroska tags."))
        }
        var changed = false
        for tag in root.elements(forName: "Tag") {
            let targets = tag.elements(forName: "Targets").first
            let trackUIDs = targets?.elements(forName: "TrackUID") ?? []
            guard !["EditionUID", "ChapterUID", "AttachmentUID"].contains(where: {
                targets?.elements(forName: $0).isEmpty == false
            }) else { continue }
            let isTrack = trackUIDs.count == 1 && trackUIDs[0].stringValue != "0"
            let level = targets?.elements(forName: "TargetTypeValue").first?.stringValue
            guard isTrack || (trackUIDs.isEmpty && (level == nil || level == "50")) else { continue }
            let simples = tag.elements(forName: "Simple")
            let staleTitles = simples.filter {
                guard $0.elements(forName: "Name").first?.stringValue?.uppercased() == "TITLE" else { return false }
                if isTrack {
                    // TrackName carries the default title. Keep translations and nested metadata.
                    return $0.elements(forName: "DefaultLanguage").first?.stringValue != "0" && $0.elements(forName: "Simple").isEmpty
                }
                return $0.elements(forName: "String").first?.stringValue != title
            }
            guard !staleTitles.isEmpty else { continue }
            changed = true
            if staleTitles.count == simples.count { tag.detach() }
            else { for staleTitle in staleTitles { staleTitle.detach() } }
        }
        return changed ? xml.xmlData : nil
    }
}
