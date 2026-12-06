import Foundation

public struct L5Resolution: Sendable {
    public let configuration: L5Configuration?
    public let source: String
    public let warning: String?
    public let usesDonor: Bool
}

public struct L5ResolutionError: LocalizedError, Sendable {
    public let detail: String
    public let analysis: Bool
    public init(_ detail: String, analysis: Bool = false) { self.detail = detail; self.analysis = analysis }
    public var errorDescription: String? { detail }
}

extension L5Configuration {
    public var hasNonzeroArea: Bool {
        let used = Set(edits.values)
        return presets.contains { used.contains($0.id) && $0.area != ActiveArea() }
    }
    public var isVariable: Bool {
        let used = Set(edits.values)
        return Set(presets.filter { used.contains($0.id) }.map(\.area)).count > 1
    }
}

extension RPUService {
    public func resolveL5(base: L5Configuration?, donor: L5Configuration?, video: URL?, options: RPUFixOptions,
                          analysis: Bool = false, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> L5Resolution {
        func result(_ configuration: L5Configuration?, _ source: String, warning: String? = nil, donor: Bool = false) -> L5Resolution {
            L5Resolution(configuration: configuration, source: source, warning: warning, usesDonor: donor)
        }
        switch options.l5Mode {
        case .keep: return result(nil, localized("Keep"))
        case .manual: return result(L5Configuration(area: options.area), localized("Constant"))
        case .file:
            guard let file = options.l5File else { throw DoviRemuxerError(localized("Choose an L5 JSON file.")) }
            return result(try L5Configuration.read(file), file.lastPathComponent)
        case .base:
            guard let base else { throw DoviRemuxerError(localized("Base has no L5.")) }
            return result(base, localized("Base RPU L5"))
        case .donor:
            guard let donor else { throw DoviRemuxerError(localized("Donor has no L5.")) }
            return result(donor, localized("Donor RPU L5"), donor: true)
        case .auto:
            if let base, base.hasNonzeroArea { return result(base, localized("Base RPU L5")) }
            if let donor, donor.hasNonzeroArea { return result(donor, localized("Donor RPU L5"), donor: true) }
        case .detection: break
        }
        if let area = options.detectionArea {
            return result(L5Configuration(area: area), localized("Detected L5"),
                warning: options.detectionWarning ? localized("Majority result — review in Inspect L5.") : nil)
        }
        guard let video else {
            throw L5ResolutionError(localized("L5 detection requires a video source. Choose a source with L5 or set Constant / Variable"), analysis: analysis)
        }
        let detection: L5Detection
        do {
            detection = try L5Detection.detect(video, settings: options.detection, tools: tools, temp: temp, runner: runner, log: log)
        } catch is CancellationError { throw CancellationError() }
        catch {
            throw L5ResolutionError(localized("L5 detection failed: \(error.localizedDescription)"), analysis: analysis)
        }
        guard let area = detection.majorityArea else {
            throw L5ResolutionError(localized("L5 detection has no majority. Inspect L5 or set Constant"), analysis: analysis)
        }
        return result(L5Configuration(area: area), localized("Detected L5"),
                      warning: detection.consensus == nil ? localized("Majority result — review in Inspect L5.") : nil)
    }
}
