import Foundation
import Observation
import DoviRemuxerCore

@MainActor @Observable final class L5Inspection {
    let video: URL
    let temp: URL
    private(set) var result: L5Detection?
    private(set) var automaticResult: L5Detection?
    var selectedSample: Int? = 0
    var area = ActiveArea()
    private(set) var manualFrame: CapturedFrame?
    private(set) var manualArea: ActiveArea?
    private(set) var videoDetails: VideoDetails?
    private(set) var started = false
    var frameNumber = 0
    var captureError: String?
    private var sourceStamp: FileStamp?
    private var settings: L5DetectionSettings?
    private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var runner: ToolRunner?

    init(video: URL, temp: URL, result: L5Detection?, detectionStamp: FileStamp?) {
        self.video = video; self.temp = temp
        let stamp = try? FileStamp(video)
        sourceStamp = stamp
        self.result = stamp != nil && stamp == detectionStamp && result?.samples.allSatisfy({ $0.frame?.isCurrent != false }) == true ? result : nil
    }
    var frame: CapturedFrame? {
        if let manualFrame { return manualFrame }
        guard let index = selectedSample, let result, result.samples.indices.contains(index) else { return nil }
        return result.samples[index].frame
    }
    var fps: Double { manualFrame?.video.fps ?? result?.video.fps ?? videoDetails?.fps ?? MediaTime.defaultFPS }
    var duration: Double? { manualFrame?.video.duration ?? result?.video.duration ?? videoDetails?.duration }
    var busy: Bool { captureTask != nil }
    var issue: String? { manualFrame == nil ? selectedSample.flatMap { result?.issue(at: $0) } ?? captureError : captureError }
    var canUse: Bool { (try? validatedArea()) != nil }
    var hasPreview: Bool { frame.map { $0.isCurrent && frameNumber == Int(($0.seconds * $0.video.fps).rounded()) } ?? false }
    var sampleActions: L5SampleActions {
        L5SampleActions(result: result, selectedIndex: selectedSample, frame: frame, frameNumber: frameNumber,
                        area: area, hasPreview: hasPreview, sourceIsCurrent: sourceStamp != nil && (try? FileStamp(video)) == sourceStamp)
    }

    func validatedArea() throws -> ActiveArea {
        guard let sourceStamp, try FileStamp(video) == sourceStamp else { throw Self.changedSource() }
        guard let frame, frame.isCurrent else { throw DoviRemuxerError(localized("Choose a bright scene to check L5")) }
        try area.validate(width: frame.video.width, height: frame.video.height, includeL5Prefix: false)
        return area
    }
    func start(context: RemuxModel) {
        guard !started else { return }
        defer { started = true }
        settings = context.configuration.l5Settings
        if case .success(let metadata) = context.analysis.reads[video]?.result, metadata.stamp == sourceStamp {
            videoDetails = metadata.videoDetails
        }
        result = context.l5Preview.detection(video, settings: context.configuration.l5Settings) ?? result
        if let tools = context.tools { automaticResult = L5Detection.cached(video, settings: context.configuration.l5Settings, tools: tools) }
        if result == nil { result = automaticResult }
        if let last = context.l5Preview.lastFrame(video, settings: context.configuration.l5Settings) {
            selectedSample = result?.samples.firstIndex { $0.frame?.image == last.frame.image }
            if selectedSample == nil { manualFrame = last.frame; manualArea = last.area }
            area = last.area ?? ActiveArea()
            frameNumber = Int((last.frame.seconds * last.frame.video.fps).rounded())
        } else if let result, !result.samples.isEmpty { selectSample(0, context: context) }
        else { selectedSample = nil; capture(context: context, atMiddle: true) }
    }
    func remember(context: RemuxModel) {
        guard settings == context.configuration.l5Settings, let frame, (try? FileStamp(video)) == sourceStamp else { return }
        context.l5Preview.remember(frame, area: manualFrame != nil ? manualArea : selectedSample.flatMap { result?.samples[$0].area },
                                  source: video, settings: context.configuration.l5Settings)
    }
    func selectSample(_ index: Int, context: RemuxModel) {
        guard let result, result.samples.indices.contains(index) else { return }
        manualFrame = nil; manualArea = nil; captureError = nil
        selectedSample = index; area = result.samples[index].area ?? ActiveArea()
        let seconds = frame?.seconds ?? result.samples[index].requestedSeconds
        frameNumber = Int(min(Double(Int.max / 2), max(0, seconds * result.video.fps)).rounded())
        remember(context: context)
    }
    func addSample(context: RemuxModel) {
        guard !busy, sampleActions.addIssue == nil, settings == context.configuration.l5Settings, let frame else { return }
        var result = result ?? L5Detection(video: frame.video, samples: [])
        result.samples.append(L5Sample(requestedSeconds: frame.seconds, frame: frame, area: area))
        self.result = result
        context.l5Preview.remember(result, source: video, settings: context.configuration.l5Settings)
        selectSample(result.samples.count - 1, context: context)
    }
    func changeSample(context: RemuxModel) {
        let actions = sampleActions
        guard !busy, actions.changeIssue == nil, settings == context.configuration.l5Settings,
              let index = selectedSample, var result else { return }
        if actions.removesSample {
            manualFrame = frame; manualArea = area
            result.samples.remove(at: index)
            self.result = result; selectedSample = nil; captureError = nil
            context.l5Preview.remember(result, source: video, settings: context.configuration.l5Settings)
            if result.samples.isEmpty { remember(context: context) }
            else { selectSample(max(0, index - 1), context: context) }
        } else if let frame {
            result.samples[index] = L5Sample(requestedSeconds: frame.seconds, frame: frame, area: area)
            self.result = result
            context.l5Preview.remember(result, source: video, settings: context.configuration.l5Settings)
            selectSample(index, context: context)
        }
    }
    func cancel() { captureTask?.cancel(); runner?.cancel() }

    private enum Read: Sendable {
        case frame(CapturedFrame, ActiveArea?, String?)
        case detection(L5Detection, addingSamples: Bool)
    }
    func capture(context: RemuxModel, atMiddle: Bool = false) {
        let video = video, temp = temp, seconds = Double(frameNumber) / fps
        let currentSource = (try? FileStamp(video)) == sourceStamp
        read(context: context) { tools, runner, settings, details in
            let log: LogSink = { event in Task { @MainActor in context.append(event) } }
            let time = atMiddle || !currentSource ? (details.duration ?? 0) / 2 : seconds
            let frame = try CapturedFrame.keyframe(video, seconds: time, toneMap: settings.toneMap, videoDetails: details, tools: tools, temp: temp, runner: runner, log: log)
            do { return .frame(frame, try frame.detectBars(settings: settings, log: log), nil) }
            catch {
                log(LogEvent(job: video.lastPathComponent, stage: "L5 frame", source: video, level: .warning, message: error.localizedDescription))
                return .frame(frame, nil, error.localizedDescription)
            }
        }
    }
    func detect(context: RemuxModel, addingSamples: Bool = false) {
        guard !busy, let tools = context.tools, !addingSamples || result?.hasSampleCapacity != false else { return }
        let settings = context.configuration.l5Settings
        if self.settings == settings, (try? FileStamp(video)) == sourceStamp,
           let cached = L5Detection.cached(video, settings: settings, tools: tools) {
            useDetection(cached, addingSamples: addingSamples, context: context)
            return
        }
        let video = video, temp = temp
        read(context: context) { tools, runner, settings, _ in
            let log: LogSink = { event in Task { @MainActor in context.append(event) } }
            return .detection(try L5Detection.detect(video, settings: settings, tools: tools, temp: temp, runner: runner, log: log), addingSamples: addingSamples)
        }
    }
    private func useDetection(_ automatic: L5Detection, addingSamples: Bool, context: RemuxModel) {
        automaticResult = automatic
        let result = addingSamples ? result?.addingSamples(from: automatic) ?? automatic : automatic
        self.result = result
        context.l5Preview.remember(result, source: video, settings: context.configuration.l5Settings)
        selectSample(0, context: context)
    }
    private func read(context: RemuxModel, operation: @escaping @Sendable (Tools, ToolRunner, L5DetectionSettings, VideoDetails) throws -> Read) {
        guard !busy, let tools = context.tools else { return }
        let stamp: FileStamp
        let lease: WorkingSourceLock?
        do {
            lease = try WorkingSourceLock.protecting(video)
            stamp = try FileStamp(video)
        }
        catch { captureError = error.localizedDescription; return }
        if stamp != sourceStamp || self.settings != context.configuration.l5Settings {
            result = nil; automaticResult = nil; manualFrame = nil; manualArea = nil; area = ActiveArea(); selectedSample = nil
        }
        if stamp != sourceStamp { videoDetails = nil }
        sourceStamp = stamp
        let video = video, settings = context.configuration.l5Settings
        self.settings = settings
        let runner = ToolRunner(); self.runner = runner; captureError = nil
        let id = UUID()
        context.lightRunners[id] = runner; context.lightInputs[id] = [video]
        captureTask = Task {
            defer {
                withExtendedLifetime(lease) {}
                context.lightRunners.removeValue(forKey: id); context.lightInputs.removeValue(forKey: id)
                captureTask = nil; self.runner = nil
            }
            if context.session.infoInputs.contains(video) {
                if let metadata = try? await context.analysis.read(video, context: context), metadata.stamp == stamp {
                    videoDetails = metadata.videoDetails
                }
            }
            guard !Task.isCancelled else { return }
            let existingDetails = frame?.video ?? result?.video
            let details = await Task.detached {
                Result { try existingDetails ?? VideoDetails.read(video, frameMetadata: settings.toneMap != .none, tools: tools, runner: runner,
                    log: { event in Task { @MainActor in context.append(event) } }) }
            }.value
            guard !Task.isCancelled, settings == context.configuration.l5Settings, tools === context.tools else { return }
            guard (try? FileStamp(video)) == stamp else { captureError = Self.changedSource().localizedDescription; return }
            let resolvedDetails: VideoDetails
            switch details {
            case .success(let details): videoDetails = details; resolvedDetails = details
            case .failure(let error): captureError = error.localizedDescription; return
            }
            let captured = await Task.detached { Result { try operation(tools, runner, settings, resolvedDetails) } }.value
            guard !Task.isCancelled, settings == context.configuration.l5Settings, tools === context.tools else { return }
            guard (try? FileStamp(video)) == stamp else { captureError = Self.changedSource().localizedDescription; return }
            switch captured {
            case .success(.frame(let frame, let proposal, let issue)):
                manualFrame = frame; manualArea = proposal; area = proposal ?? ActiveArea()
                frameNumber = Int((frame.seconds * frame.video.fps).rounded()); captureError = issue
                remember(context: context)
            case .success(.detection(let automatic, let addingSamples)):
                useDetection(automatic, addingSamples: addingSamples, context: context)
            case .failure(let error): captureError = error.localizedDescription
            }
        }
    }
    private nonisolated static func changedSource() -> DoviRemuxerError {
        DoviRemuxerError(localized("L5 source changed — capture or detect again."))
    }
}
