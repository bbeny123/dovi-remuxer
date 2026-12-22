import Foundation
import DoviRemuxerCore

struct InfoRead: Sendable {
    let action: InfoAction
    let inputs: [URL]
    let sourceStamps: [FileStamp]
    let comparisonInputs: [RPUComparisonInput]
    let sample: RPUSample?
    let overrideFPS: Double?
    let shift: Int?
    let detectedShift: Int?
    let frame: Int, comparisonTrim: Int, plotTrim: Int
    let plot: RPUPlot
    let target: Int
    let comparisonReference: URL?
    let comparedSource: URL?
    let injectLevels: [Int]
    let captureIndex: Int
    let l5Settings: L5DetectionSettings
    let allowZeroFallback: Bool
    let outputDirectory: URL?
    let inspector: Inspector
    let cache: InfoCache
    var previewFiles: [URL]? = nil
    var previewStamps: [FileStamp] = []
    var previewCounts: [Int]? = nil
    var rpuOnly = false
    var originals = false

    func validateSources() throws { try validateSources(inputs) }
    private func validateSources(_ sources: [URL]) throws {
        let selected = Set(sources)
        let current = try zip(inputs, sourceStamps).allSatisfy { source, stamp in
            guard selected.contains(source) else { return true }
            return try FileStamp(source) == stamp
        }
        guard current, try (previewFiles ?? []).map(FileStamp.init) == previewStamps else {
            throw DoviRemuxerError(localized("Inputs changed — read again."))
        }
    }

    private func cacheKey(_ service: RPUService, sources: [URL], rpus: [URL: URL]? = nil) throws -> String {
        let isCapture = action == .capture || action == .detectL5
        let cached = isCapture ? [:] : rpus ?? service.cachedExtractions(Set(sources), sample: sample, outputDirectory: outputDirectory)
        let stamps = try sources.map { source in
            let original = try FileStamp(source).key
            if isCapture { return original }
            return original + "|" + (try cached[source].map { try FileStamp($0).key } ?? "—") + "|\(service.hasNoRPU(source, sample: sample))"
        }
        var settings = [String(rpuOnly), String(originals)] + (try previewFiles?.map { try FileStamp($0).key } ?? []) + [String(describing: action), service.temp.path, String(describing: sample), String(describing: overrideFPS)]
        switch action {
        case .frame: settings += [String(frame)]
        case .plots:
            settings += [String(plotTrim), plot.rawValue]
            if plot != .l1 { settings.append(String(target)) }
        case .capture: settings += [String(captureIndex), String(describing: l5Settings)]
        case .detectL5: settings += [String(describing: l5Settings)]
        case .checksums:
            settings += [String(comparisonTrim), String(allowZeroFallback), injectLevels.map(String.init).joined(separator: ","),
                         comparisonReference?.path ?? "", comparedSource?.path ?? ""]
            settings += comparisonInputs.map { $0.url.path + "|\(String(describing: $0.shift))|\($0.inject)" }
        default: break
        }
        if [.frame, .plots, .cuts].contains(action) { settings += [String(describing: shift), String(allowZeroFallback)] }
        return String(decoding: try JSONEncoder().encode(stamps + settings), as: UTF8.self)
    }
    func cachedValue(_ service: RPUService) throws -> InfoResult? {
        try validateSources()
        guard !cache.isEmpty else { return nil }
        if action == .report {
            var texts: [String] = []
            let rpus = service.cachedExtractions(Set(inputs), sample: sample, outputDirectory: outputDirectory)
            for source in inputs {
                guard case .reports(let text) = cache[try cacheKey(service, sources: [source], rpus: rpus)] else { return nil }
                texts += text
            }
            try validateSources()
            return .reports(texts)
        }
        let value = cache[try cacheKey(service, sources: inputs)]
        if case .comparison(_, let index, _, _) = value, index != frame { return nil }
        if let detectedShift {
            let alignment: SceneCuts.Alignment?
            switch value {
            case .frames(_, let result): alignment = result
            case .plots(let result): alignment = result.alignment
            case .cuts(_, let result): alignment = result
            default: alignment = nil
            }
            if let alignment, alignment.usedFallback || alignment.shift != detectedShift { return nil }
        }
        if value != nil { try validateSources() }
        return value
    }
    func read(_ service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> InfoResult {
        if let value = try cachedValue(service) { return value }
        let key = try cacheKey(service, sources: inputs)
        let value = try readUncached(service, runner: runner, log: log)
        try validateSources()
        if case .plots(let result) = value, result.error != nil { return value }
        if case .levels(_, let errors) = value, !errors.isEmpty { return value }
        if action != .report, try cacheKey(service, sources: inputs) == key {
            cache[key] = value
        }
        return value
    }
    private func readUncached(_ service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> InfoResult {
        let activeFiles = previewFiles ?? inputs
        let leases = try activeFiles.map { try TemporarySourceLease(input: $0, root: service.temp, createDirectory: false) }
        defer { withExtendedLifetime(leases) {} }
        func rpus() throws -> [URL] {
            if let previewFiles { return previewFiles }
            return try inputs.map {
                try service.extract($0, sample: sample, outputDirectory: outputDirectory,
                                    allowExtraction: false, runner: runner, log: log)
            }
        }
        func frameCount(_ file: URL, side: Int) throws -> Int {
            try previewCounts?[side] ?? service.summary(file, runner: runner, log: log).frames
        }
        func frames(_ files: [URL], index: Int, shift: Int) throws -> [String?] {
            try files.enumerated().map { side, file in
                let frame = index.addingReportingOverflow(side == 0 ? 0 : shift)
                let count = try frameCount(file, side: side)
                guard !frame.overflow, frame.partialValue >= 0, frame.partialValue < count else { return nil }
                return try service.frame(file, index: frame.partialValue, runner: runner, log: log)
            }
        }
        switch action {
        case .report:
            return .reports(try inputs.map { source in
                try runner.renewTimeout(30)
                return try report(source, service: service, runner: runner, log: log)
            })
        case .frame:
            let files = try rpus()
            let shift = try alignment(files, service: service, runner: runner, log: log)
            return .frames(try frames(files, index: frame, shift: shift.shift), shift)
        case .cuts:
            let files = try rpus()
            let cuts = try files.enumerated().map { side, file in
                let source = inputs[side]
                let ext = source.pathExtension.lowercased()
                let fps: Double
                if ["bin", "rpu"].contains(ext) { fps = MediaTime.defaultFPS }
                else if ext == "hevc", let overrideFPS { fps = overrideFPS }
                else { fps = try service.videoDetails(source, runner: runner, log: log).fps }
                return try InfoCuts(source: source, cuts: service.cuts(file, runner: runner, log: log),
                                    frameCount: frameCount(file, side: side), fps: fps)
            }
            let shift = try alignment(files, service: service, runner: runner, log: log)
            return .cuts(cuts, shift)
        case .plots:
            return .plots(try readPlots(rpus(), service: service, runner: runner, log: log))
        case .levels:
            var exports: [URL: [Int: RPUComparisonLevel]] = [:]
            var errors: [URL: String] = [:]
            try runner.clearTimeout()
            for (source, rpu) in try zip(inputs, rpus()) {
                do {
                    exports[source] = try runner.withChildRunner(timeout: 60) { child in
                        try service.comparisonLevels(rpu, runner: child, log: log)
                    }
                } catch {
                    try runner.checkCancellation()
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    errors[source] = error.localizedDescription
                }
            }
            return .levels(exports, errors)
        case .checksums:
            let result: [RPUComparisonItem]
            if case .comparison(let values, _, _, _) = cache[try cacheKey(service, sources: inputs)] { result = values }
            else if originals {
                result = try service.originalComparison(comparisonInputs.map(\.url), sampleSeconds: sample?.seconds,
                    outputDirectory: outputDirectory, runner: runner, log: log)
            } else {
                result = try service.compare(comparisonInputs, sampleSeconds: sample?.seconds, trimStart: comparisonTrim, trimEnd: comparisonTrim,
                    allowZeroShiftFallback: allowZeroFallback, levels: injectLevels, allowExtraction: false, outputDirectory: outputDirectory, runner: runner, log: log)
            }
            let reference = result.firstIndex { $0.source == comparisonReference } ?? 0
            let different = result.firstIndex { $0.checksum != result[reference].checksum }
            let selected = result.firstIndex { $0.source == comparedSource }
                ?? different ?? result.indices.first { $0 != reference } ?? reference
            let index = min(max(0, frame), result[reference].frames - 1)
            return .comparison(result, index, result[reference].source, result[selected].source)
        case .detectL5:
            return .l5Detection(try L5Detection.detect(inputs[0], settings: l5Settings,
                tools: service.tools, temp: service.temp, runner: runner, log: log))
        case .capture:
            guard let source = inputs.first, captureIndex >= 0 else { throw DoviRemuxerError(localized("Choose a video source and a non-negative frame number.")) }
            guard !["bin", "rpu"].contains(source.pathExtension.lowercased()) else { throw DoviRemuxerError(localized("Standalone RPU contains no video. Choose a video for the L5 preview.")) }
            let video = try service.videoDetails(source, frameMetadata: l5Settings.toneMap != .none, runner: runner, log: log)
            let rate = source.pathExtension.lowercased() == "hevc" ? overrideFPS ?? video.fps : video.fps
            let frame = try CapturedFrame.keyframe(source, seconds: Double(captureIndex) / rate, toneMap: l5Settings.toneMap, videoDetails: video, tools: service.tools, temp: service.temp, runner: runner, log: log)
            do { return .capture(frame, try frame.detectBars(settings: l5Settings, log: log), nil) }
            catch {
                log(LogEvent(job: source.lastPathComponent, stage: "L5", source: source, level: .warning, message: error.localizedDescription))
                return .capture(frame, nil, error.localizedDescription)
            }
        }
    }
    private func alignment(_ files: [URL], service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> SceneCuts.Alignment {
        guard previewFiles == nil, files.count > 1 else { return .init(shift: 0) }
        if let shift = shift ?? detectedShift { return .init(shift: shift) }
        if files[0] == files[1] { return .init(shift: 0) }
        let base = try service.cuts(files[0], runner: runner, log: log)
        let donor = try service.cuts(files[1], runner: runner, log: log)
        let result = try base.alignment(donor: donor, allowZeroFallback: allowZeroFallback)
        if result.usedFallback {
            log(LogEvent(job: inputs[1].lastPathComponent, stage: "Auto shift", source: inputs[1], level: .warning, message: localized("Could not determine shift — using 0 (fallback).")))
        }
        return result
    }

    private func readPlots(_ files: [URL], service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> InfoPlots {
        let summaries = try files.map { try service.summary($0, runner: runner, log: log) }
        let type = plot == .l1 || summaries.contains(where: { $0.plotTargets(plot).contains(target) }) ? plot : .l1
        var result = InfoPlots(summaries: summaries, type: type)
        do {
            let shift = try alignment(files, service: service, runner: runner, log: log)
            result.alignment = shift
            let range = try SceneCuts.commonRange(baseFrames: summaries[0].frames, donorFrames: summaries.last!.frames, shift: shift.shift,
                                                 trimStart: rpuOnly ? 0 : plotTrim, trimEnd: rpuOnly ? 0 : plotTrim)
            result.files = try files.enumerated().map { side, file in
                guard type == .l1 || summaries[side].plotTargets(type).contains(target) else { return nil }
                let offset = side == 0 ? 0 : shift.shift
                let sourceRange = originals ? 0...(summaries[side].frames - 1) : (range.lowerBound + offset)...(range.upperBound + offset)
                return try service.plot(file, type: type, target: target, range: sourceRange, runner: runner, log: log)
            }
            if originals {
                result.caption = summaries.enumerated().map {
                    "\($0.offset == 0 ? "A" : "B"): 0–\($0.element.frames - 1)"
                }.joined(separator: " · ") + localized(" · Independent Y scales")
            } else {
                result.caption = "A: \(range.lowerBound)–\(range.upperBound)" +
                    (files.count > 1 ? " · B: \(range.lowerBound + shift.shift)–\(range.upperBound + shift.shift)" : "") +
                    localized(" · Independent Y scales")
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            result.error = error.localizedDescription
            result.alignmentFailure = error as? CutAlignmentError
        }
        return result
    }

    private func report(_ source: URL, service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> String {
        var latest = ""
        // Metadata can establish no-DV, or a queued extraction can finish during MediaInfo.
        // Retry once with cached metadata; never attach an old placeholder to a new RPU key.
        for _ in 0..<2 {
            try validateSources([source])
            let key = try cacheKey(service, sources: [source])
            if case .reports(let texts) = cache[key], let text = texts.first {
                try validateSources([source])
                return text
            }
            var sections: [String] = []
            do {
                let rpu: URL
                if let previewFiles, let side = inputs.firstIndex(of: source) { rpu = previewFiles[side] }
                else { rpu = try service.extract(source, sample: sample, outputDirectory: outputDirectory, allowExtraction: false, runner: runner, log: log) }
                let summary = try service.summary(rpu, runner: runner, log: log), cuts = try service.cuts(rpu, runner: runner, log: log)
                let first = cuts.frames.first == 0 ? localized("Yes") : localized("No")
                let start = cuts.consecutiveStartCuts != nil ? localized("Yes") : localized("No")
                let end = cuts.consecutiveEndCuts(lastFrame: summary.frames - 1) != nil ? localized("Yes") : localized("No")
                let sceneReport = [localized("First frame is a scene cut: \(first)"), localized("Consecutive scene cuts at start: \(start)"), localized("Consecutive scene cuts at end: \(end)")]
                sections.append("Dolby Vision RPU\n\n" + summary.text + "\n" + sceneReport.joined(separator: "\n"))
            } catch is RPUExtractionRequired {
                sections.append(localized("Dolby Vision RPU\n\nNo RPU available — select Extract RPU."))
            } catch is NoRPUMetadata {
                sections.append(localized("Dolby Vision RPU\n\nNo Dolby Vision RPU metadata found."))
            }
            if !rpuOnly {
                if ["bin", "rpu"].contains(source.pathExtension.lowercased()) {
                    sections.append(localized("MediaInfo\n\nNot applicable — standalone RPU contains no container metadata."))
                } else {
                    sections.append("MediaInfo\n\n" + (try inspector.fullText(source, runner: runner, log: log)))
                }
            }
            try validateSources([source])
            let text = sections.joined(separator: "\n\n")
            latest = text
            if try cacheKey(service, sources: [source]) == key {
                cache[key] = .reports([text])
                return text
            }
        }
        return latest
    }

}

struct InfoCuts: Sendable {
    let source: URL
    let cuts: SceneCuts
    let frameCount: Int
    let fps: Double

    func edl() throws -> String { try cuts.edl(fps: String(fps), frameCount: frameCount) }
}

struct InfoPlots: Sendable {
    let summaries: [RPUSummary]
    let type: RPUPlot
    var files: [URL?] = []
    var caption = ""
    var alignment: SceneCuts.Alignment?
    var alignmentFailure: CutAlignmentError?
    var error: String?
}

enum InfoResult: Sendable {
    case levels([URL: [Int: RPUComparisonLevel]], [URL: String])
    case reports([String]), frames([String?], SceneCuts.Alignment)
    case cuts([InfoCuts], SceneCuts.Alignment?), plots(InfoPlots)
    case comparison([RPUComparisonItem], Int, URL, URL), capture(CapturedFrame, ActiveArea?, String?)
    case l5Detection(L5Detection)
}

// Reports are cached per source; pair results include the exact inputs and settings.
// This session cache avoids tool calls when only the selected source or layout changes.
final class InfoCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values = LRUCache<String, InfoResult>(capacity: 256)
    var isEmpty: Bool { lock.withLock { values.isEmpty } }
    subscript(key: String) -> InfoResult? {
        get {
            lock.lock(); defer { lock.unlock() }
            let value = values[key]
            if case .levels(let exports, _) = value, !exports.values.allSatisfy({ $0.values.allSatisfy(\.isCurrent) }) { values[key] = nil; return nil }
            if case .plots(let result) = value, !result.files.compactMap({ $0 }).allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { values[key] = nil; return nil }
            if case .capture(let frame, _, _) = value, !FileManager.default.fileExists(atPath: frame.image.path) { values[key] = nil; return nil }
            if case .l5Detection(let result) = value,
               !result.samples.allSatisfy({ $0.area != nil && $0.frame.map { FileManager.default.fileExists(atPath: $0.image.path) } == true }) { values[key] = nil; return nil }
            if case .comparison(let items, _, _, _) = value,
               !items.allSatisfy(\.isCurrent) { values[key] = nil; return nil }
            return value
        }
        set { lock.lock(); defer { lock.unlock() }; values[key] = newValue }
    }
    func clear() { lock.lock(); defer { lock.unlock() }; values = LRUCache(capacity: 256) }
}
