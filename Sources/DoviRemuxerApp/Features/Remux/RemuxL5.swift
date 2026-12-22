import AppKit
import DoviRemuxerCore

extension RemuxModel {
    func chooseRemuxL5(_ source: URL) {
        let panel = NSOpenPanel(); panel.message = localized("Choose an L5 JSON file")
        if panel.runModal() == .OK, let file = panel.url, let i = remux.items.firstIndex(where: { $0.url == source }) {
            remux.items[i].rpu.l5File = file; remux.items[i].rpu.l5 = .file; remux.items[i].customRules.insert(.l5)
            remux.items[i].l5DetectionActive = false
        }
    }
    func saveRemuxL5Example() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "variable-L5.json"
        if panel.runModal() == .OK, let file = panel.url {
            do { try L5Configuration.example.data().write(to: file, options: .atomic) }
            catch { self.error = error.localizedDescription }
        }
    }
    func detectRemuxL5(source: URL? = nil) {
        guard !busy, tools != nil else { return }
        let rules = remux.rules
        let inputs = remux.items.filter {
            (source == $0.url || source == nil && $0.selected)
                && $0.canDetectL5(rules: rules, preservingManual: source == nil)
        }.compactMap { item in
            item.tracks.first(where: { $0.kind == .video && $0.selected }).map { (source: item.url, track: $0) }
        }
        guard !inputs.isEmpty else { return }
        if source == nil { remux.useDetectedL5 = true }
        remux.detectingL5 = source
        busy = true; error = nil
        let runner = ToolRunner(); self.runner = runner
        Task {
            defer { remux.detectingL5 = nil; finish(runner) }
            do {
                let completed = try await analyseRemuxL5(inputs, individual: source != nil, runner: runner)
                if completed {
                    let analyzed = Set(inputs.map(\.source))
                    let failed = remux.items.contains { analyzed.contains($0.url) && $0.l5DetectionFailure != nil }
                    status = failed ? localized("Review the source errors.") : localized("L5 analysis complete")
                } else {
                    status = localized("Inputs or settings changed. Detect L5 again.")
                }
            } catch is CancellationError { status = localized("L5 analysis cancelled") }
            catch { self.error = error.localizedDescription }
        }
    }

    /// nil preserves the selected rule during Run; explicit Detect actions choose their scope.
    func analyseRemuxL5(_ inputs: [(source: URL, track: Track)], individual: Bool? = nil, runner: ToolRunner) async throws -> Bool {
        guard let tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings → Tools.")) }
        let settings = configuration.l5Settings
        let temp = try remux.directories.workingDirectory
        for (source, track) in inputs {
            try runner.checkCancellation()
            guard let item = remux.items.first(where: { $0.url == source }), item.tracks.first(where: { $0.kind == .video && $0.selected })?.id == track.id else { continue }
            let video = track.source, before = try? FileStamp(track.source)
            status = localized("Detecting L5: \(source.lastPathComponent)")
            let result = await Task.detached { [weak self] in
                Result { () throws -> L5Detection in
                    guard let before else { throw DoviRemuxerError(localized("Cannot read video: \(video.path)")) }
                    guard track.sourceStamp == nil || track.sourceStamp == before else {
                        throw DoviRemuxerError(localized("File changed since metadata was read. Reopen it: \(video.path)"))
                    }
                    let value = try L5Detection.detect(video, settings: settings, tools: tools, temp: temp, runner: runner) { event in
                        Task { @MainActor in self?.append(event) }
                    }
                    guard try FileStamp(video) == before else { throw DoviRemuxerError(localized("Input changed while detecting L5.")) }
                    return value
                }
            }.value
            try runner.checkCancellation()
            guard tools === self.tools, settings == configuration.l5Settings else { return false }
            guard let i = remux.items.firstIndex(where: { $0.url == source && $0.inclusion === item.inclusion }),
                  let v = remux.items[i].tracks.firstIndex(where: { $0.kind == .video && $0.selected }),
                  remux.items[i].tracks[v].id == track.id else { continue }
            if case .failure(let failure) = result, failure is CancellationError { throw CancellationError() }
            if let individual {
                if individual {
                    remux.items[i].rpu.l5 = .keep
                    remux.items[i].customRules.insert(.l5)
                    remux.items[i].l5DetectionActive = true
                } else {
                    remux.items[i].customRules.remove(.l5)
                    remux.items[i].l5DetectionActive = false
                }
            }
            remux.items[i].l5SampleCount = settings.samples
            remux.items[i].l5DetectionStamp = before
            switch result {
            case .success(let detection):
                remux.items[i].l5Detection = detection; remux.items[i].l5DetectionError = nil
                l5Preview.remember(detection, source: track.source, settings: settings)
            case .failure(let failure):
                remux.items[i].l5Detection = nil; remux.items[i].l5DetectionError = failure.localizedDescription
            }
        }
        return true
    }
}
