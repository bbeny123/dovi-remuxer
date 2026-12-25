import Foundation

public struct L5Sample: Equatable, Sendable {
    public let requestedSeconds: Double
    public let frame: CapturedFrame?
    public let area: ActiveArea?
    public let issue: String?

    public init(requestedSeconds: Double, frame: CapturedFrame?, area: ActiveArea?, issue: String? = nil) {
        self.requestedSeconds = requestedSeconds; self.frame = frame; self.area = area; self.issue = issue
    }

    public func matchesFrame(_ other: CapturedFrame) -> Bool {
        frame.map { abs($0.seconds - other.seconds) < 0.001 } ?? false
    }
}

public struct L5Detection: Equatable, Sendable {
    public enum Status: Sendable { case consistent, different, inconclusive }
    public let video: VideoDetails
    public var samples: [L5Sample]

    public init(video: VideoDetails, samples: [L5Sample]) { self.video = video; self.samples = samples }

    public func issue(at index: Int) -> String? {
        let sample = samples[index]
        if let issue = sample.issue { return issue }
        guard let frame = sample.frame, sample.area != nil else { return localized("Could not analyse this frame.") }
        if samples[..<index].contains(where: { $0.matchesFrame(frame) }) {
            return localized("Duplicate keyframe. Choose another frame")
        }
        return nil
    }

    public var validCount: Int { samples.indices.filter { issue(at: $0) == nil }.count }
    public var status: Status {
        let areas = Set(samples.indices.filter { issue(at: $0) == nil }.compactMap { samples[$0].area })
        if areas.count > 1 { return .different }
        return samples.count >= 2 && validCount == samples.count ? .consistent : .inconclusive
    }
    public var consensus: ActiveArea? { status == .consistent ? samples.first?.area : nil }
    public var statusText: String {
        switch status {
        case .consistent: localized("Consistent · \(samples.count)/\(samples.count)")
        case .different: localized("Different results")
        case .inconclusive: localized("Inconclusive · \(validCount)/\(samples.count)")
        }
    }

    /// Failed and repeated samples still count in the denominator, never as votes.
    public var majorityArea: ActiveArea? {
        var counts: [ActiveArea: Int] = [:]
        for index in samples.indices where issue(at: index) == nil {
            if let area = samples[index].area {
                counts[area, default: 0] += 1
                if counts[area, default: 0] > samples.count / 2 { return area }
            }
        }
        return nil
    }

    public static func times(duration: Double, count: Int) throws -> [Double] {
        guard L5DetectionSettings.sampleCountRange.contains(count) else { throw DoviRemuxerError(localized("L5 sample count must be between 2 and 12.")) }
        guard duration.isFinite, duration > 0 else { throw DoviRemuxerError(localized("A known video duration is required for L5 auto detection.")) }
        return (1...count).map { duration * (Double($0) / Double(count + 1)) }
    }

    public static func validatePixelTolerance(_ tolerance: Double) throws {
        guard tolerance.isFinite, (0...1).contains(tolerance), abs(tolerance * 10 - (tolerance * 10).rounded()) < 1e-8 else {
            throw DoviRemuxerError(localized("L5 pixel tolerance must be between 0 and 1% in steps of 0.1%"))
        }
    }

    public static func cached(_ source: URL, settings: L5DetectionSettings, tools: Tools) -> Self? {
        guard let stamp = try? FileStamp(source) else { return nil }
        return tools.l5.detection(source: stamp, settings: settings)
    }

    public static func detect(_ source: URL, settings: L5DetectionSettings = .init(), tools: Tools, temp: URL, runner: ToolRunner,
                              log: @escaping LogSink = { _ in }) throws -> Self {
        try settings.validate()
        guard source.pathExtension.lowercased() != "hevc" else {
            throw DoviRemuxerError(localized("Raw HEVC has no index for fast seeking. Use a video in a container for L5 auto detection."))
        }
        try runner.checkCancellation()
        let stamp = try FileStamp(source)
        if let cached = tools.l5.detection(source: stamp, settings: settings) {
            log(LogEvent(job: source.lastPathComponent, stage: "L5", source: source, level: .reused, message: localized("Using cached L5 detection · \(cached.samples.count) samples")))
            try runner.checkCancellation()
            guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while detecting L5.")) }
            return cached
        }
        let video = try VideoDetails.read(source, frameMetadata: settings.toneMap != .none, tools: tools, runner: runner, log: log)
        let times = try times(duration: video.duration ?? 0, count: settings.samples)
        let samples = try times.map { seconds -> L5Sample in
            try runner.checkCancellation()
            var frame: CapturedFrame?
            do {
                let captured = try CapturedFrame.keyframe(source, seconds: seconds, toneMap: settings.toneMap, videoDetails: video, tools: tools, temp: temp, runner: runner, log: log)
                frame = captured
                return L5Sample(requestedSeconds: seconds, frame: captured, area: try captured.detectBars(settings: settings, log: log))
            } catch is CancellationError { throw CancellationError() }
            catch {
                try runner.checkCancellation()
                log(LogEvent(job: source.lastPathComponent, stage: "L5", source: source, level: .warning, message: error.localizedDescription))
                return L5Sample(requestedSeconds: seconds, frame: frame, area: nil, issue: error.localizedDescription)
            }
        }
        try runner.checkCancellation()
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while detecting L5.")) }
        let result = Self(video: video, samples: samples)
        tools.l5.remember(result, source: stamp, settings: settings)
        return result
    }
}
