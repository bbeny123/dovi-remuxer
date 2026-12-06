import Foundation
import Observation
import DoviRemuxerCore

/// Preview adjustments live only in RAM, shared by every L5 workspace and inspection sheet.
@MainActor @Observable final class L5PreviewPreferences {
    enum Mode: String, CaseIterable {
        case full, corners, topLeft, topRight, bottomLeft, bottomRight
        var title: String {
            switch self {
            case .full: localized("Full")
            case .corners: localized("Corners")
            case .topLeft: localized("Top Left")
            case .topRight: localized("Top Right")
            case .bottomLeft: localized("Bottom Left")
            case .bottomRight: localized("Bottom Right")
            }
        }
        var cornerIndex: Int? {
            switch self { case .topLeft: 0; case .topRight: 1; case .bottomLeft: 2; case .bottomRight: 3; default: nil }
        }
    }
    struct Adjustment {
        var zoom: Double
        var shadows: Double
    }
    private struct Modes {
        var fullZoom: Double
        var cornerZoom: Double
        var shadows: Double
        init(_ defaults: L5PreviewDefaults) {
            fullZoom = defaults.fullZoom; cornerZoom = defaults.cornerZoom; shadows = defaults.shadows
        }
    }
    private var sources: [URL: Modes] = [:]
    private var shared: Modes?
    private let initialMode: Mode
    private var previewModes: [URL: Mode] = [:]
    @ObservationIgnored private var fullCenters: [URL: CGPoint] = [:]
    private var frames = LRUCache<URL, LastFrame>(capacity: 128)
    private var detections: [URL: SampleSet] = [:]

    init(initialView: L5PreviewDefaults.InitialView = .corners) {
        initialMode = initialView == .full ? .full : .corners
    }

    func mode(_ source: URL) -> Mode { previewModes[source.standardizedFileURL] ?? initialMode }
    func setMode(_ mode: Mode, source: URL) { previewModes[source.standardizedFileURL] = mode }
    func fullCenter(_ source: URL) -> CGPoint? { fullCenters[source.standardizedFileURL] }
    func setFullCenter(_ center: CGPoint?, source: URL) { fullCenters[source.standardizedFileURL] = center }

    func prepare(_ source: URL, defaults: L5PreviewDefaults) {
        let source = source.standardizedFileURL
        if defaults.perSource {
            if sources[source] == nil { sources[source] = Modes(defaults) }
        } else if shared == nil { shared = Modes(defaults) }
    }
    func value(_ source: URL, full: Bool, defaults: L5PreviewDefaults) -> Adjustment {
        let source = source.standardizedFileURL
        let modes = (defaults.perSource ? sources[source] : shared) ?? Modes(defaults)
        return Adjustment(zoom: full ? modes.fullZoom : modes.cornerZoom, shadows: modes.shadows)
    }
    func set(_ value: Adjustment, source: URL, full: Bool, defaults: L5PreviewDefaults) {
        let source = source.standardizedFileURL
        var modes = (defaults.perSource ? sources[source] : shared) ?? Modes(defaults)
        if full { modes.fullZoom = value.zoom } else { modes.cornerZoom = value.zoom }
        modes.shadows = value.shadows
        if defaults.perSource { sources[source] = modes } else { shared = modes }
    }
}

extension L5PreviewPreferences {
    private struct SampleSet {
        let source: FileStamp
        let settings: L5DetectionSettings
        let result: L5Detection
    }
    func detection(_ source: URL, settings: L5DetectionSettings) -> L5Detection? {
        guard let value = detections[source.standardizedFileURL], value.settings == settings,
              (try? FileStamp(source)) == value.source,
              value.result.samples.allSatisfy({ $0.frame?.isCurrent != false }) else { return nil }
        return value.result
    }
    func remember(_ result: L5Detection, source: URL, settings: L5DetectionSettings) {
        guard let stamp = try? FileStamp(source) else { return }
        detections[source.standardizedFileURL] = SampleSet(source: stamp, settings: settings, result: result)
    }
    struct LastFrame {
        let source: FileStamp
        let settings: L5DetectionSettings
        let frame: CapturedFrame
        let area: ActiveArea?
    }
    func lastFrame(_ source: URL, settings: L5DetectionSettings) -> LastFrame? {
        guard let value = frames[source.standardizedFileURL], value.settings == settings,
              (try? FileStamp(source)) == value.source, value.frame.isCurrent else { return nil }
        return value
    }
    func remember(_ frame: CapturedFrame, area: ActiveArea?, source: URL, settings: L5DetectionSettings) {
        guard frame.isCurrent, let stamp = try? FileStamp(source) else { return }
        frames[source.standardizedFileURL] = LastFrame(source: stamp, settings: settings, frame: frame, area: area)
    }
}
