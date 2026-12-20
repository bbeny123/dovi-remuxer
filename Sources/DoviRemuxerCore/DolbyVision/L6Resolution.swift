import Foundation

extension L6Metadata {
    /// Keep a compatible mastering pair; fill absent content-light values without replacing known ones.
    public func fillingMissing(from other: Self) -> Self {
        guard compatible(with: other) else { return self }
        var result = self
        if result.min_display_mastering_luminance == 0 { result.min_display_mastering_luminance = other.min_display_mastering_luminance }
        if result.max_display_mastering_luminance == 0 { result.max_display_mastering_luminance = other.max_display_mastering_luminance }
        if result.max_content_light_level == 0 { result.max_content_light_level = other.max_content_light_level }
        if result.max_frame_average_light_level == 0 { result.max_frame_average_light_level = other.max_frame_average_light_level }
        return result
    }

    public func fillingFromL1(cll: Int, fall: Int) -> Self {
        var result = self
        if result.max_content_light_level == 0 { result.max_content_light_level = cll }
        if result.max_frame_average_light_level == 0 { result.max_frame_average_light_level = fall }
        if result.min_display_mastering_luminance == 0 && result.max_display_mastering_luminance == 0 {
            result.max_display_mastering_luminance = cll >= 2000 ? 4000 : 1000
        }
        return result.safeMastering()
    }
}

package struct L6Resolution: Sendable {
    package let value: L6Metadata
    package let source: String
    let variable: Bool
    package var review = false
    package var approximate = false
}

extension RPUService {
    func resolveL6(_ output: URL, base: URL?, donor: URL?, baseVideo: URL?, donorVideo: URL?, outputDirectory: URL?,
                   options: RPUFixOptions, allowExtraction: Bool, donorShift: Int?, frames: Int,
                   runner: ToolRunner, log: @escaping LogSink) throws -> L6Resolution {
        if options.l6Mode == .constant { return L6Resolution(value: options.l6, source: localized("Constant"), variable: false) }
        func donorRPU() throws -> URL? {
            let source: URL
            if let donor { source = donor }
            else {
                guard let donorVideo else { return nil }
                do { source = try extract(donorVideo, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log) }
                catch is NoRPUMetadata { return nil }
            }
            if allowExtraction, let donorShift, try level6(source, runner: runner, log: log).variable {
                return try sync(source, baseFrames: frames, shift: donorShift, runner: runner, log: log)
            }
            return source
        }
        func rpu(_ url: URL?, title: String, shift: Int = 0) throws -> L6Resolution? {
            guard let url else { return nil }
            let info = try summary(url, runner: runner, log: log)
            let result = try RPUL6(summary: info)
            guard !result.isEmpty else { return nil }
            // Summaries omit frame positions. Only Run sees the aligned values.
            let approximate = !allowExtraction && result.variable && (shift != 0 || info.frames > frames)
            return L6Resolution(value: result.value, source: title, variable: result.variable, approximate: approximate)
        }
        if options.l6Mode == .base || options.l6Mode == .donor {
            let fromBase = options.l6Mode == .base
            guard let source = fromBase ? base : try donorRPU() else { throw DoviRemuxerError(localized("The selected L6 source has no prepared RPU.")) }
            guard let result = try rpu(source, title: options.l6Mode.title, shift: fromBase ? 0 : donorShift ?? 0) else {
                throw DoviRemuxerError(localized("The selected source has no L6."))
            }
            return L6Resolution(value: result.value.fillingFromL1(cll: 0, fall: 0), source: result.source,
                                variable: result.variable, review: !result.value.complete, approximate: result.approximate)
        }
        func hdr(_ url: URL?, title: String) throws -> L6Resolution? {
            guard let url, !["bin", "rpu"].contains(url.pathExtension.lowercased()) else { return nil }
            let report: MediaReport
            do { report = try mediaReport(url, runner: runner, log: log) }
            catch is CancellationError { throw CancellationError() }
            catch {
                // Very short elementary streams may be readable by FFmpeg but unidentified by MediaInfo.
                log(LogEvent(job: url.lastPathComponent, stage: "L6", source: url, level: .warning, message: error.localizedDescription))
                return nil
            }
            func number(_ text: String, _ pattern: String) -> Double {
                guard let range = text.range(of: pattern, options: .regularExpression), let value = Double(text[range]), value.isFinite else { return 0 }
                return value
            }
            func bounded(_ value: Double) throws -> Int {
                guard value.isFinite, (0...65535).contains(value) else { throw DoviRemuxerError(localized("HDR luminance is outside the L6 range.")) }
                return Int(value.rounded())
            }
            let value = try L6Metadata(minimum: bounded(number(report.luminance, #"(?<=min: )[0-9.]+"#) * 10000),
                maximum: bounded(number(report.luminance, #"(?<=max: )[0-9.]+"#)), cll: bounded(number(report.maxCLL, #"[0-9]+"#)), fall: bounded(number(report.maxFALL, #"[0-9]+"#)))
            try value.validate()
            return L6Resolution(value: value, source: title, variable: false)
        }
        // Lazy loaders avoid reading later sources once a complete higher-priority L6 is found.
        let sources: [() throws -> L6Resolution?] = [
            { try rpu(base, title: localized("Base RPU L6")) },
            { try rpu(donorRPU(), title: localized("Donor RPU L6"), shift: donorShift ?? 0) },
            { try hdr(baseVideo, title: localized("Base HDR metadata")) },
            { try hdr(donorVideo, title: localized("Donor HDR metadata")) }
        ]
        var partial: [L6Resolution] = []
        for load in sources {
            if let result = try load() {
                if result.value.complete { return result }
                partial.append(result)
            }
        }
        var value = partial.first?.value ?? L6Metadata(minimum: 0, maximum: 0, cll: 0, fall: 0)
        for result in partial.dropFirst() { value = value.fillingMissing(from: result.value) }
        let text = try summary(output, runner: runner, log: log).text
        let line = text.components(separatedBy: .newlines).first { $0.contains("RPU content light level (L1)") } ?? ""
        func nits(_ label: String) -> Int {
            guard let range = line.range(of: "(?<=\(label): )[0-9.]+", options: .regularExpression),
                  let number = Double(line[range]), number.isFinite else { return 0 }
            return Int(min(65535, max(0, number.rounded())))
        }
        let hadMastering = value.min_display_mastering_luminance > 0 && value.max_display_mastering_luminance > 0
        value = value.fillingFromL1(cll: nits("MaxCLL"), fall: nits("MaxFALL"))
        try value.validate()
        let review = !hadMastering || !value.complete
        let source = [partial.first?.source, localized("L1 fallback"), review ? localized("Estimated mastering / unknown values — review") : nil].compactMap { $0 }.joined(separator: " · ")
        if review { log(LogEvent(job: output.lastPathComponent, stage: "L6", source: output, level: .warning, message: source)) }
        return L6Resolution(value: value, source: source, variable: partial.contains(where: \.variable), review: review,
                            approximate: partial.contains(where: \.approximate))
    }
}
