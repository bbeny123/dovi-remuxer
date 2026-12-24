import Foundation
import DoviRemuxerCore

extension InfoModel {
    func prepareL5Preview(context: RemuxModel) {
        let settings = context.configuration.l5Settings
        if preparedL5Settings != settings { clearL5(keepingVideoDetails: true); preparedL5Settings = settings }
        updateL5Video(context: context)
        guard let source = captureSource else { return }
        if !capturing, let result = context.l5Preview.detection(source, settings: settings) {
            l5Detection = result; captureStamp = try? FileStamp(source)
        }
        if let tools = context.tools { automaticL5Detection = L5Detection.cached(source, settings: settings, tools: tools) }
        if l5Detection == nil, let automaticL5Detection {
            l5Detection = automaticL5Detection; captureStamp = try? FileStamp(source)
        }
        // Restoring a frame would discard the one being read.
        guard !capturing else { return }
        if let last = context.l5Preview.lastFrame(source, settings: settings) {
            if captured?.image != last.frame.image { captureIssue = nil }
            // Margins typed on an undetected frame are not saved, so keep the ones already shown.
            let keepsArea = last.area == nil && !captureDetected && captured?.image == last.frame.image
            captureStamp = last.source; captured = last.frame
            if !keepsArea { area = last.area ?? ActiveArea() }
            captureDetected = last.area != nil
            selectedL5Sample = l5Detection?.samples.firstIndex { $0.frame?.image == last.frame.image }
            captureIndex = Int((last.frame.seconds * last.frame.video.fps).rounded())
        } else if captured == nil, l5Detection != nil { selectL5Sample(0) }
    }
    func updateL5Video(context: RemuxModel) {
        guard let source = captureSource, let metadata = try? context.analysis.reads[source]?.result?.get(),
              (try? FileStamp(source)) == metadata.stamp else { return }
        let needsInitialPosition = captureVideo == nil && captured == nil && l5Detection == nil
        captureVideo = metadata.videoDetails
        // Metadata arriving during capture/detection must not invalidate that operation.
        if needsInitialPosition && !busy {
            captureIndex = source.pathExtension.lowercased() == "hevc" ? 0
                : Int(min(Double(Int.max / 2), max(0, (captureVideo?.duration ?? 0) * captureFPS / 2)))
        }
    }
    func rememberL5Preview(context: RemuxModel) {
        guard let source = captureSource, let frame = captured, let captureStamp,
              (try? FileStamp(source)) == captureStamp, preparedL5Settings == context.configuration.l5Settings else { return }
        context.l5Preview.remember(frame, area: captureDetected ? area : nil, source: source, settings: context.configuration.l5Settings)
    }
    var hasL5Preview: Bool {
        guard let frame = captured, frame.isCurrent else { return false }
        return captureIndex == Int((frame.seconds * frame.video.fps).rounded())
    }
    var l5PreviewIssue: String? {
        guard let index = selectedL5Sample, let result = l5Detection, result.samples.indices.contains(index),
              result.samples[index].frame?.image == captured?.image else { return captureIssue }
        return captureIssue ?? result.issue(at: index)
    }
    var l5SampleActions: L5SampleActions {
        L5SampleActions(result: l5Detection, selectedIndex: selectedL5Sample, frame: captured, frameNumber: captureIndex,
                        area: area, hasPreview: hasL5Preview,
                        sourceIsCurrent: captureStamp != nil && captureSource.flatMap({ try? FileStamp($0) }) == captureStamp)
    }
    func addL5Sample(context: RemuxModel) {
        invalidateStaleL5()
        guard !busy, l5SampleActions.addIssue == nil,
              preparedL5Settings == context.configuration.l5Settings, let frame = captured else { return }
        var result = l5Detection ?? L5Detection(video: frame.video, samples: [])
        result.samples.append(L5Sample(requestedSeconds: frame.seconds, frame: frame, area: area))
        l5Detection = result; selectedL5Sample = result.samples.count - 1; captureDetected = true; captureIssue = nil
        saveL5Samples(context: context)
    }
    func changeL5Sample(context: RemuxModel) {
        invalidateStaleL5()
        let actions = l5SampleActions
        guard !busy, actions.changeIssue == nil, preparedL5Settings == context.configuration.l5Settings,
              let index = selectedL5Sample else { return }
        if actions.removesSample {
            l5Detection?.samples.remove(at: index); selectedL5Sample = nil
            if l5Detection?.samples.isEmpty == false { selectL5Sample(max(0, index - 1)) }
        } else if let frame = captured {
            l5Detection?.samples[index] = L5Sample(requestedSeconds: frame.seconds, frame: frame, area: area)
            captureDetected = true; captureIssue = nil
        }
        saveL5Samples(context: context)
    }
    private func saveL5Samples(context: RemuxModel) {
        status = l5Status
        if let source = captureSource, let result = l5Detection {
            context.l5Preview.remember(result, source: source, settings: context.configuration.l5Settings)
        }
        rememberL5Preview(context: context)
    }
    var l5Status: String {
        l5Detection.flatMap { $0.samples.isEmpty ? nil : $0.sampleStatusText } ?? localized("Not analysed")
    }
    var captureDuration: Double? { l5Detection?.video.duration ?? captured?.video.duration ?? captureVideo?.duration }
    var captureSliderMaximum: Double {
        min(Double(Int.max / 2), max(1, (captureDuration ?? 0) * captureFPS))
    }
    func clearL5(keepingVideoDetails: Bool = false) {
        captureGeneration += 1; captureError = nil
        captureVideo = keepingVideoDetails ? (captureVideo ?? captured?.video ?? l5Detection?.video) : nil
        captureStamp = nil
        captured = nil; captureDetected = false; captureIssue = nil; area = ActiveArea()
        l5Detection = nil; automaticL5Detection = nil; selectedL5Sample = nil
    }
    func selectL5Sample(_ index: Int) {
        invalidateStaleL5()
        guard let result = l5Detection, result.samples.indices.contains(index) else { return }
        selectedL5Sample = index
        let sample = result.samples[index]
        captured = sample.frame; captureDetected = sample.area != nil; captureIssue = nil
        area = sample.area ?? ActiveArea()
        let seconds = sample.frame?.seconds ?? sample.requestedSeconds
        captureIndex = Int(min(Double(Int.max / 2), max(0, seconds * result.video.fps)).rounded())
    }
}
