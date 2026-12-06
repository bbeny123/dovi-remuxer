import Foundation

extension CheckReport {
    public static func read(_ source: URL, inspector: Inspector, service: RPUService, options: CheckOptions,
                            languages: [String], outputDirectory: URL? = nil, cachedRPUOnly: Bool = false,
                            metadata: MediaAsset? = nil, metadataStamp: FileStamp? = nil, videoDetails: VideoDetails? = nil,
                            runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> CheckReport {
        var subtitleStamps: [CheckSubtitleInput]?
        do {
            try runner.checkCancellation()
            let stamp = try FileStamp(source)
            if let metadataStamp, metadataStamp != stamp { throw DoviRemuxerError(localized("Source changed during checks. Run Check again.")) }
            let lease = try TemporarySourceLease(input: source, root: service.temp, createDirectory: false)
            defer { withExtendedLifetime(lease) {} }
            let ext = source.pathExtension.lowercased()
            let rawRPU = ["bin", "rpu"].contains(ext)
            let raw = rawRPU || ext == "hevc"
            let container = ["mkv", "mp4"].contains(ext)
            var facts = CheckFacts()
            facts.asset = metadata
            facts.videoDetails = videoDetails
            var rpuStamp: FileStamp?
            var noRPU = false
            let assetRules: [CheckRule] = [.lossless, .compatibility, .audioOrder, .trackNames, .languages]
                + (container ? [.internalSubtitles, .containerTitle] : [])
            if !raw && (assetRules.contains(where: options.enabled) || options.enabled(.dv)) {
                facts.asset = try metadata ?? inspector.inspect(source, runner: runner, log: log)
            }
            let rpuRules = CheckRule.allCases.filter { $0.group == .rpu && options.enabled($0) }
            if !rpuRules.isEmpty {
                if cachedRPUOnly {
                    if let existing = service.cachedExtractionFile(source, outputDirectory: outputDirectory, expectedProfile: facts.dvProfile) {
                        rpuStamp = existing
                        try facts.readCachedRPUMetadata(URL(fileURLWithPath: existing.path), service: service, options: options, runner: runner)
                    } else {
                        let codec = facts.asset?.tracks.first(where: { $0.kind == .video })?.codec
                        noRPU = service.hasNoRPU(source) || (codec != nil && codec != "hevc")
                        if !noRPU { facts.pendingRPU = Set(rpuRules) }
                    }
                } else { do {
                    let rpu = try service.extract(source, outputDirectory: outputDirectory, allowExtraction: false, runner: runner, log: log)
                    rpuStamp = try FileStamp(rpu)
                    try facts.readRPUMetadata(rpu, source: source, service: service, options: options, runner: runner, log: log)
                } catch is RPUExtractionRequired { facts.pendingRPU = Set(rpuRules) }
                catch is NoRPUMetadata { noRPU = true }
                }
            }
            if container && options.checksExternalSubtitles {
                facts.subtitles = try readSubtitles(source, options: options, stamps: &subtitleStamps, runner: runner)
            }
            try runner.checkCancellation()
            if facts.summary == nil, facts.dvProfile == nil, facts.videoDetails == nil, !rawRPU {
                facts.videoDetails = try service.videoDetails(source, runner: runner, log: log)
            }
            let video: String
            if let summary = facts.summary { video = summary.profileName }
            else if let profile = facts.dvProfile { video = "DV \(profile)" }
            else if rawRPU { video = "" }
            else {
                video = ["smpte2084", "arib-std-b67"].contains(facts.videoDetails?.transfer ?? "") ? "HDR" : "SDR"
            }
            guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Source changed during checks. Run Check again.")) }
            if let rpuStamp, try FileStamp(URL(fileURLWithPath: rpuStamp.path)) != rpuStamp {
                throw DoviRemuxerError(localized("RPU changed during checks. Run Check again."))
            }
            if let subtitleStamps, try Subtitles.discover(beside: source).map({ CheckSubtitleInput($0.source, readContents: options.checksExternalSubtitleContents) }) != subtitleStamps {
                throw DoviRemuxerError(localized("Source changed during checks. Run Check again."))
            }
            let findings = facts.evaluate(source: source, options: options, languages: languages)
            let audio = facts.asset?.tracks.filter { $0.kind == .audio } ?? []
            let audioText: String
            if raw { audioText = "" }
            else if let first = audio.first {
                audioText = first.automaticTitle ?? [first.codec.uppercased(), first.profile ?? "", first.channels.map { "\($0) ch" } ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            } else { audioText = facts.asset == nil ? localized("Audio not checked") : localized("No audio") }
            return CheckReport(source: source, stamp: stamp, rpuStamp: rpuStamp, noRPU: noRPU, rpuUnchecked: !facts.pendingRPU.isEmpty, externalSubtitles: subtitleStamps, findings: findings,
                                     video: video,
                                     cm: facts.summary == nil ? "" : facts.cm, audio: audioText,
                                     duration: facts.asset?.duration.flatMap { $0.isFinite && $0 > 0 && $0 < 10_000_000_000 ? $0 : nil },
                                     checkedAt: Date(), options: options, languages: languages)
        } catch is CancellationError { throw CancellationError() }
        catch { throw CheckReadFailure(error.localizedDescription, externalSubtitles: subtitleStamps) }
    }

    public func refreshingSubtitles(metadata: MediaAsset?, runner: ToolRunner) throws -> CheckReport {
        guard externalSubtitles != nil else { return self }
        var subtitleStamps: [CheckSubtitleInput]?
        do {
            try runner.checkCancellation()
            guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Source changed during checks. Run Check again.")) }
            var facts = CheckFacts()
            facts.asset = metadata
            facts.subtitles = try Self.readSubtitles(source, options: options, stamps: &subtitleStamps, runner: runner)
            try runner.checkCancellation()
            guard try FileStamp(source) == stamp,
                  try Subtitles.discover(beside: source).map({ CheckSubtitleInput($0.source, readContents: options.checksExternalSubtitleContents) }) == subtitleStamps else {
                throw DoviRemuxerError(localized("Source changed during checks. Run Check again."))
            }
            // Filename and language checks also include nearby SRT files.
            let rules: Set<CheckRule> = [.externalSubtitles, .subtitleEncoding, .subtitleSyntax, .italics, .topAlignment, .filename, .languages]
            let updated = Dictionary(grouping: facts.evaluate(source: source, options: options, languages: languages), by: \.rule)
            let previous = Dictionary(grouping: findings, by: \.rule)
            let findings = CheckRule.allCases.flatMap { (rules.contains($0) ? updated[$0] : previous[$0]) ?? [] }
            return CheckReport(source: source, stamp: stamp, rpuStamp: rpuStamp, noRPU: noRPU, rpuUnchecked: rpuUnchecked,
                               externalSubtitles: subtitleStamps, findings: findings, video: video, cm: cm, audio: audio,
                               duration: duration, checkedAt: Date(), options: options, languages: languages)
        } catch is CancellationError { throw CancellationError() }
        catch { throw CheckReadFailure(error.localizedDescription, externalSubtitles: subtitleStamps) }
    }

    private static func readSubtitles(_ source: URL, options: CheckOptions, stamps: inout [CheckSubtitleInput]?, runner: ToolRunner) throws -> [CheckedSubtitle] {
        let tracks = try Subtitles.discover(beside: source)
        let inputs = tracks.map { CheckSubtitleInput($0.source, readContents: options.checksExternalSubtitleContents) }
        stamps = inputs
        return try zip(tracks, inputs).map { track, before in
            try runner.checkCancellation()
            let data = options.checksExternalSubtitleContents ? try Data(contentsOf: track.source) : Data()
            guard before.isCurrent else { throw DoviRemuxerError(localized("Subtitles changed while reading: \(track.source.lastPathComponent)")) }
            return CheckedSubtitle(track: track, data: data)
        }
    }
}

private extension CheckFacts {
    mutating func readCachedRPUMetadata(_ rpu: URL, service: RPUService, options: CheckOptions, runner: ToolRunner) throws {
        summary = service.cachedSummary(rpu)
        let cutRules: [CheckRule] = [.firstCut, .lastCut, .startCuts, .endCuts]
        if cutRules.contains(where: options.enabled) {
            do { cuts = try service.readCachedExport(rpu, type: .cuts, runner: runner) { try SceneCuts.read($0) } }
            catch is CancellationError { throw CancellationError() }
            catch { for rule in cutRules { failures[rule] = error.localizedDescription } }
        }
        if options.enabled(.l5) {
            do { l5 = try service.readCachedExport(rpu, type: .l5, runner: runner) { try L5Configuration(data: Data(contentsOf: $0)) } }
            catch is CancellationError { throw CancellationError() }
            catch { failures[.l5] = error.localizedDescription }
        }
        if options.enabled(.l6) || options.enabled(.variableL6), let summary {
            do { l6 = try RPUL6(summary: summary) }
            catch { failures[.l6] = error.localizedDescription; failures[.variableL6] = error.localizedDescription }
        }
        for rule in CheckRule.allCases where rule.group == .rpu && options.enabled(rule) && failures[rule] == nil {
            let pending: Bool
            switch rule {
            case .dv, .cm: pending = summary == nil
            case .lastCut, .endCuts: pending = cuts == nil || summary == nil
            case .firstCut, .startCuts: pending = cuts == nil
            case .l5: pending = summary == nil || (summary!.hasL5 && l5 == nil)
            case .l6, .variableL6: pending = l6 == nil
            default: pending = false
            }
            if pending { pendingRPU.insert(rule) }
        }
    }
    mutating func readRPUMetadata(_ rpu: URL, source: URL, service: RPUService, options: CheckOptions,
                                 runner: ToolRunner, log: @escaping LogSink) throws {
        let summary = try service.summary(rpu, runner: runner, log: log)
        self.summary = summary
        let cutRules: [CheckRule] = [.firstCut, .startCuts, .endCuts, .lastCut]
        let needsCuts = cutRules.contains(where: options.enabled)
        let needsL5 = options.enabled(.l5) && summary.hasL5
        if needsCuts && needsL5 {
            do { _ = try service.exportMetadata(rpu, types: [.cuts, .l5], runner: runner, log: log) }
            catch is CancellationError { throw CancellationError() }
            catch {
                // A broken export must not hide otherwise readable groups of findings.
                log(LogEvent(job: source.lastPathComponent, stage: "Check", source: source, level: .warning,
                             message: localized("Combined export failed; checking data separately. \(error.localizedDescription)")))
            }
        }
        if needsCuts {
            do { cuts = try service.cuts(rpu, runner: runner, log: log) }
            catch is CancellationError { throw CancellationError() }
            catch { for rule in cutRules { failures[rule] = error.localizedDescription } }
        }
        if needsL5 {
            do { l5 = try service.activeArea(rpu, runner: runner, log: log) }
            catch is CancellationError { throw CancellationError() }
            catch { failures[.l5] = error.localizedDescription }
        }
        if options.enabled(.l6) || options.enabled(.variableL6) {
            do { l6 = try RPUL6(summary: summary) }
            catch {
                failures[.l6] = error.localizedDescription
                failures[.variableL6] = error.localizedDescription
            }
        }
    }
}
