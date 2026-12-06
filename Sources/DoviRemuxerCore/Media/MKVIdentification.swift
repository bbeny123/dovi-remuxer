import Foundation

extension RemuxRequest {
    /// Resolve tool-specific IDs only for an MKV command, preserving the user's track and attachment choices.
    public func identifyForMKV(tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> RemuxRequest {
        try runner.checkCancellation()
        guard resolvedFormat == .mkv else { return self }
        var result = self
        // A selected dual-track video will be replaced by the joined HEVC before muxing.
        let tracksToMux = chosen.filter { $0.dualTrackDV7 == nil }
        var sources = tracksToMux.filter { $0.mkvID == nil }.map(\.source)
        sources += assets.filter { $0.attachments.contains { $0.selected && $0.mkvID == nil } }.map(\.url)
        let inspector = Inspector(tools: tools, temp: options.tempDirectory)
        for source in Set(sources).sorted(by: { $0.path < $1.path }) {
            let sourceStamp = try FileStamp(source)
            let media = try assets.first { $0.url == source } ?? inspector.inspect(source, runner: runner, log: log)
            for stamp in Set(media.tracks.compactMap(\.sourceStamp)) {
                guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("File changed since metadata was read. Reopen it: \(source.path)")) }
            }
            let data = try tools.metadata.read(source, query: .mkvIdentify, tools: tools, runner: runner, log: log)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let identified = json["tracks"] as? [[String: Any]] else {
                throw DoviRemuxerError(localized("Invalid mkvmerge metadata: \(source.path)"))
            }
            var metadata: [String: (id: Int, languageTag: String?)] = [:]
            for kind in TrackKind.allCases {
                // Identify the other tracks even when the source video is replaced.
                if kind == .video, media.dualTrackDV7 != nil,
                   !tracksToMux.contains(where: { $0.source == source && $0.kind == .video }) { continue }
                let expected = media.tracks.filter { $0.kind == kind }
                let found = identified.filter { $0["type"] as? String == kind.rawValue }
                guard expected.count == found.count else {
                    throw DoviRemuxerError(localized("ffprobe and mkvmerge report different track counts for \(kind.rawValue). Cannot safely match their IDs."))
                }
                for (track, item) in zip(expected, found) {
                    guard let id = item["id"] as? Int else { throw DoviRemuxerError(localized("Invalid mkvmerge metadata: \(source.path)")) }
                    let properties = item["properties"] as? [String: Any]
                    metadata[track.id] = (id, properties?["language_ietf"] as? String)
                }
            }
            func identify(_ track: inout Track) {
                let info = metadata[track.id]
                track.mkvID = info?.id
                if !track.isExternal { track.mkvLanguageTag = info?.languageTag }
            }
            for i in result.tracks.indices where result.tracks[i].source == source {
                identify(&result.tracks[i])
            }
            if let original = assets.first(where: { $0.url == source }) {
                var updated = original
                for i in updated.tracks.indices { identify(&updated.tracks[i]) }
                let attachments = json["attachments"] as? [[String: Any]] ?? []
                guard original.attachments.isEmpty || attachments.count == original.attachments.count else {
                    throw DoviRemuxerError(localized("ffprobe and mkvmerge report different attachment counts. Cannot safely match their IDs."))
                }
                for (i, item) in zip(updated.attachments.indices, attachments) {
                    guard let id = item["id"] as? Int else { throw DoviRemuxerError(localized("Invalid mkvmerge metadata: \(source.path)")) }
                    updated.attachments[i].mkvID = id
                }
                if source == asset.url { result.asset = updated }
                else if let i = result.additionalAssets.firstIndex(where: { $0.url == source }) { result.additionalAssets[i] = updated }
            }
            guard try FileStamp(source) == sourceStamp else { throw DoviRemuxerError(localized("File changed while reading metadata: \(source.path)")) }
        }
        return result
    }
}
