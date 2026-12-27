import Foundation
import DoviRemuxerCore

extension RemuxModel {
    func readRemuxCommands(_ requests: [RemuxRequest], tools: Tools?, log: @escaping LogSink,
                           receive: (URL, Result<[String], Error>) -> Void) async throws {
        guard let tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings → Tools.")) }
        // Keep Stop active between reads while each source retains its own timeout.
        let id = UUID(), cancellation = ToolRunner()
        lightRunners[id] = cancellation
        lightInputs[id] = requests.flatMap { $0.assets.map(\.url) + $0.chosen.map(\.source) }
        defer { lightRunners.removeValue(forKey: id); lightInputs.removeValue(forKey: id) }
        try await withTaskCancellationHandler {
            for (index, request) in requests.enumerated() {
                do {
                    try Task.checkCancellation()
                    try cancellation.checkCancellation()
                    let readID = UUID(), runner = ToolRunner(timeout: 20)
                    lightRunners[readID] = runner
                    defer { lightRunners.removeValue(forKey: readID) }
                    let result = await withTaskCancellationHandler {
                        await Task.detached {
                            Result<[String], Error> {
                                if try request.plan().convertsP7 { return [] }
                                var unchanged = request
                                unchanged.options.rpu.enabled = false
                                let plan = try unchanged.plan()
                                if plan.rebuildsMKVVideo || plan.clipsMKVSubtitles { return [] }
                                let identified = try unchanged.identifyForMKV(tools: tools, runner: runner, log: log)
                                return try RemuxExecution(plan: identified.plan(), tools: tools, runner: runner, log: log).commands.map(\.shellDescription)
                            }
                        }.value
                    } onCancel: { runner.cancel() }
                    try Task.checkCancellation()
                    try cancellation.checkCancellation()
                    receive(request.asset.url, result)
                } catch {
                    if !Task.isCancelled {
                        for pending in requests[index...] { receive(pending.asset.url, .failure(error)) }
                    }
                    throw error
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    func detectRemuxSource(_ url: URL) {
        guard !busy, let tools, let source = remux.items.first(where: { $0.url == url }), source.needsAnalysis else { return }
        if source.status == .failed { analysis.retry(url, context: self) }
        error = nil
        startMetadataRead([source], missingOnly: true, tools: tools)
    }
    func startMetadataRead(_ sources: [RemuxSource], missingOnly: Bool = false, tools: Tools) {
        busy = true; readingMetadata = true
        let runner = ToolRunner(); self.runner = runner
        Task {
            defer { finish(runner) }
            do {
                try await readRemuxMetadata(tools: tools, runner: runner, sources: sources, missingOnly: missingOnly)
                if self.runner === runner { statusMessage = nil }
            } catch is CancellationError {
                if self.runner === runner { status = localized("Metadata reading cancelled") }
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Returns whether changed tracks discarded the user's choices.
    @discardableResult
    func readRemuxMetadata(tools: Tools, runner: ToolRunner, sources requested: [RemuxSource]? = nil, missingOnly: Bool = false) async throws -> Bool {
        var resetsChoices = false
        let sources = requested ?? remux.items.filter(\.selected)
        defer { remux.planningRevision += 1 }
        // Retire the whole requested batch, including sources not reached before cancellation.
        remux.deferredInheritance.subtract(sources.map { ObjectIdentifier($0.inclusion) })
        for requested in sources {
            let url = requested.url
            guard let i = remux.items.firstIndex(where: { $0.url == url && $0.inclusion === requested.inclusion }) else { continue }
            try runner.checkCancellation()
            let source = remux.items[i]
            if missingOnly && !source.needsAnalysis, let metadata = analysis.cachedMetadata(url, tools: tools),
               metadata.stamp == source.stamp && metadata.asset == source.asset { continue }
            defer {
                if let i = remux.items.firstIndex(where: { $0.url == source.url && $0.inclusion === source.inclusion }), remux.items[i].status == .reading {
                    remux.items[i].status = source.status; remux.items[i].error = source.error
                }
            }
            do {
                let stamp = try FileStamp(source.url)
                remux.items[i].status = .reading; remux.items[i].error = nil; status = localized("Metadata: \(source.url.lastPathComponent)")
                let metadata = try await analysis.read(source.url, context: self, runner: runner)
                let subtitles = try await Task.detached { try metadata.asset.map { try Subtitles.discover(beside: $0.url) } ?? [] }.value
                try runner.checkCancellation()
                guard let i = remux.items.firstIndex(where: { $0.url == source.url && $0.inclusion === source.inclusion }) else { continue }
                guard tools === self.tools else { return resetsChoices }
                guard let asset = metadata.asset else { remux.items[i].status = .pending; continue }
                let source = remux.items[i]
                var updated = source
                if source.stamp != stamp { updated.clearL5Detection() }
                if source.asset?.hasSameTracks(as: asset) == true {
                    let stamps = Dictionary(uniqueKeysWithValues: asset.tracks.map { ($0.id, $0.sourceStamp) })
                    for i in updated.tracks.indices {
                        if let stamp = stamps[updated.tracks[i].id] { updated.tracks[i].sourceStamp = stamp }
                    }
                    let discovered = Set(subtitles.map(\.id))
                    updated.tracks.removeAll { $0.isExternal && !source.manualSubtitles.contains($0.source) && !discovered.contains($0.id) }
                    for var track in subtitles where !updated.tracks.contains(where: { $0.id == track.id }) {
                        track.selected = remux.autoSubtitles
                        updated.tracks.append(track)
                    }
                } else {
                    let additions = source.tracks.filter { $0.source != source.url && ($0.kind == .video || source.manualSubtitles.contains($0.source)) }
                    updated.tracks = asset.tracks + subtitles
                    if configuration.clearVideoTitle { updated.tracks.clearVideoTitles() }
                    for track in additions where !updated.tracks.contains(where: { $0.id == track.id }) { updated.tracks.append(track) }
                    if let video = additions.first(where: { $0.kind == .video && $0.selected }) ?? asset.tracks.video {
                        updated.selectVideo(video.id)
                    }
                    updated.customRules.subtract([.audio, .subtitles, .attachments])
                    if source.hasTrackChoices(clearedVideoTitle: configuration.clearVideoTitle) { resetsChoices = true }
                    if source.asset != nil { append(LogEvent(job: source.url.lastPathComponent, stage: LogStage.metadata, source: source.url, level: .warning, message: localized("Source tracks changed. Track selection was reset to the shared rules."))) }
                }
                guard try FileStamp(source.url) == stamp else { throw DoviRemuxerError(localized("Source changed while reading metadata. Retry to update it.")) }
                updated.asset = asset; updated.stamp = stamp; updated.status = .ready; updated.error = nil
                remux.items[i] = updated
            } catch is CancellationError {
                guard let i = remux.items.firstIndex(where: { $0.url == source.url && $0.inclusion === source.inclusion }) else {
                    // Removing a source cancels only its own read.
                    try runner.checkCancellation()
                    continue
                }
                remux.items[i].status = .failed; remux.items[i].error = localized("Analysis cancelled. Retry to read metadata.")
                throw CancellationError()
            }
            catch {
                guard tools === self.tools else { return resetsChoices }
                if let i = remux.items.firstIndex(where: { $0.url == source.url && $0.inclusion === source.inclusion }) {
                    remux.items[i].status = .failed; remux.items[i].error = error.localizedDescription
                }
                append(LogEvent(job: source.url.lastPathComponent, stage: LogStage.metadata, source: source.url, level: .error, message: error.localizedDescription))
            }
        }
        return resetsChoices
    }
}
