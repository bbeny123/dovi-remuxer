import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxRunL5(context: RemuxModel, root: URL, movie: URL) async throws {
        let file = root.appendingPathComponent("run-l5-config.json")
        var config = context.configuration
        config.tempDirectory = root.appendingPathComponent("run-l5-temp").path
        config.createSubfolder = false; config.remux.rpu.enabled = true; config.remux.useDetectedL5 = true
        config.l5SampleCount = 3
        config.l5BlackThreshold = 6 // Exercise a non-default threshold in the Run/preflight fixture.
        config.remux.keepAttachments = false
        try config.save(to: file)
        let original = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
        setenv("DOVI_REMUXER_CONFIG", file.path, 1)
        defer { if let original { setenv("DOVI_REMUXER_CONFIG", original, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
        let model = await readyModel(), draft = model.remux
        draft.outputPath = root.appendingPathComponent("run-l5-output").path
        let a = root.appendingPathComponent("Run A.mkv"), b = root.appendingPathComponent("Run B.mkv"), c = root.appendingPathComponent("Run C.mkv")
        for input in [a,b,c] { try FileManager.default.copyItem(at: movie, to: input) }
        try await drop(model, [a,b,c])
        func captures() -> Int { model.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count }
        try expect(captures() == 0 && draft.useDetectedL5 && draft.items.allSatisfy { !$0.hasL5DetectionAttempt },
                   "A saved Detection rule performs no video analysis on import")
        draft.items[1].useConstantL5(ActiveArea(top: 2, bottom: 2))
        draft.items[2].selected = false
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(model.canRun, "Pending Detection is startable")
        var noDV = draft.items[0]
        noDV.tracks = [Track(source: a, index: 0, kind: .video, codec: "h264")]
        noDV.l5DetectionActive = true; noDV.customRules.insert(.l5)
        try expect(!noDV.needsL5Detection(rules: draft.rules, count: config.l5SampleCount), "Non-applicable video does not start L5 analysis")
        let matching = try await model.prepareSubmissions()
        try expect(matching.count == 2 && captures() == 3
                   && draft.items[0].detectedL5Area?.top == 4 && draft.items[1].l5Detection == nil && draft.items[2].l5Detection == nil,
                   "Run detects only the pending selected source; all matching samples continue and manual/unchecked sources stay intact")
        try expect(!model.logs.contains { $0.tool == "dovi_tool" }, "L5 preflight does not extract RPU")
        let initialCaptures = captures()
        func unresolvedResult() throws {
            guard let detection = draft.items[0].l5Detection else { throw DoviRemuxerError("Missing L5 result") }
            draft.items[0].l5Detection = L5Detection(video: detection.video, samples: detection.samples.map {
                L5Sample(requestedSeconds: $0.requestedSeconds, frame: $0.frame, area: nil, issue: "Ambiguous test sample")
            })
        }
        guard let detection = draft.items[0].l5Detection else { throw DoviRemuxerError("Missing real L5 result") }
        var samples = detection.samples
        samples[2] = L5Sample(requestedSeconds: samples[2].requestedSeconds, frame: samples[2].frame, area: nil, issue: "Ambiguous test sample")
        draft.items[0].l5Detection = L5Detection(video: detection.video, samples: samples)
        let majority = try await model.prepareSubmissions()
        try expect(majority.count == 2 && !model.busy && model.error == nil
                   && majority[0].plan.request.options.rpu.l5 == .constant
                   && captures() == initialCaptures, "A majority continues on the first Run without repeating analysis")
        draft.items[1].selected = false
        let changedBatch = try await model.prepareSubmissions()
        try expect(changedBatch.count == 1 && captures() == initialCaptures,
                   "Changing the batch preserves usable L5 without an acknowledgment gate")
        model.configuration.l5SampleCount = 2
        let resampled = try await model.prepareSubmissions()
        try expect(resampled.count == 1 && captures() == initialCaptures + 2 && draft.items[0].l5SampleCount == 2,
                   "Changing the configured sample count invalidates cached analysis and uses the new count")
        let beforeThreshold = captures(), manualArea = draft.items[1].rpu.area
        model.configuration.l5BlackThreshold = 5
        try expect(!draft.items[0].hasL5DetectionAttempt && draft.items[1].rpu.area == manualArea,
                   "Changing the global threshold invalidates derived L5 without altering manual Constant values")
        let reanalysed = try await model.prepareSubmissions()
        try expect(reanalysed.count == 1 && draft.items[0].detectedL5Area?.top == 4 && captures() == beforeThreshold,
                   "Run uses the changed threshold while reusing captured frames")
        model.configuration.l5PixelTolerance = 0.9
        try expect(!draft.items[0].hasL5DetectionAttempt && draft.items[1].rpu.area == manualArea,
                   "Changing global pixel tolerance invalidates derived L5 and preserves manual Constant values")
        let afterTolerance = try await model.prepareSubmissions()
        try expect(afterTolerance.count == 1 && draft.items[0].detectedL5Area?.top == 4 && captures() == beforeThreshold,
                   "Run uses changed pixel tolerance without recapturing frames")
        try unresolvedResult()
        let beforeFailure = captures()
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(!model.canRun, "Shared unsuccessful Detection disables Run")
        do { _ = try await model.prepareSubmissions(); throw NSError(domain: "Shared unresolved Detection was accepted", code: 1) }
        catch is DoviRemuxerError { }
        try expect(captures() == beforeFailure, "Known failed Detection does not recapture when submission is rejected")
        draft.items[0].l5DetectionActive = true; draft.items[0].customRules.insert(.l5)
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(!model.canRun, "Custom unresolved Detection remains invalid and cannot be accepted by another Run")
        if case .failure(let failure) = draft.previews[a] {
            try expect(failure is RemuxL5Error && failure.localizedDescription.contains("Ambiguous test sample"),
                       "Failed individual detection reports the actual sample issue instead of a generic unresolved error")
        } else { throw DoviRemuxerError("Missing individual L5 error") }
        do { _ = try await model.prepareSubmissions(); throw NSError(domain: "Custom unresolved was accepted", code: 1) }
        catch is DoviRemuxerError { }
        draft.items[0].clearL5Detection()
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(draft.items[0].usesDetectedL5 && model.canRun, "Invalidation preserves the custom Detection selection as pending")
        let individual = try await model.prepareSubmissions()
        try expect(individual.count == 1 && draft.items[0].usesDetectedL5 && draft.items[0].detectedL5Area?.top == 4,
                   "Run also resolves a pending per-source Detection")
        draft.items[0].customRules.remove(.l5)
        try unresolvedResult()
        let beforeChange = captures()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: a.path)
        let changedInput = try await model.prepareSubmissions()
        try expect(changedInput.count == 1 && captures() == beforeChange + 2 && draft.items[0].detectedL5Area?.top == 4,
                   "An input FileStamp change discards the old analysis before preparing jobs")
        draft.items[0].clearL5Detection()
        // Force uncached metadata so preparation has real asynchronous work to cancel.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(4)], ofItemAtPath: a.path)
        let cancellation = Task { @MainActor in model.cancel() }
        do { _ = try await model.prepareSubmissions(); throw NSError(domain: "Cancelled preparation succeeded", code: 1) }
        catch is CancellationError { }
        await cancellation.value
        try expect(!model.busy && !draft.items[0].hasL5DetectionAttempt,
                   "Cancellation cannot turn an incomplete analysis into accepted jobs or a stored result")
        var replacement = Track(source: c, index: 0, kind: .video, codec: "hevc")
        replacement.dvProfile = 8; replacement.sourceStamp = try FileStamp(c)
        draft.items[0].tracks.append(replacement); draft.items[0].selectVideo(replacement.id)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(6)], ofItemAtPath: c.path)
        let beforeStale = captures()
        model.detectRemuxL5(source: a)
        try await waitUntil { !model.busy }
        try expect(draft.items[0].l5DetectionError?.contains("File changed since metadata was read") == true
                   && draft.items[0].tracks.first(where: { $0.id == replacement.id })?.sourceStamp == replacement.sourceStamp
                   && captures() == beforeStale,
                   "Detection rejects stale auxiliary metadata without masking its old FileStamp or capturing frames")
        try await checkRunShortcut(model, source: b)
        print("PASS: L5 at Run — matching/majority, shared and individual failure, exact reuse, count/file invalidation and cancellation")
    }

    @MainActor private static func checkRunShortcut(_ model: RemuxModel, source: URL) async throws {
        let draft = model.remux, queue = JobQueue()
        draft.useDetectedL5 = false; draft.rpu.l5 = .constant; draft.rpu.area = ActiveArea(top: 2, bottom: 0)
        for index in draft.items.indices {
            draft.items[index].selected = draft.items[index].url == source
            draft.items[index].customRules.remove(.l5)
        }
        let host = NSHostingView(rootView: AppView(model: model, queue: queue, section: .constant(.remux)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { queue.stopAll(); window.close() }
        func fields(_ view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        func top() -> NSTextField? { fields(host).first { $0.placeholderString == "0" && $0.stringValue == "2" } }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return top() != nil && model.canRun }
        window.makeFirstResponder(top())
        try await Task.sleep(for: .milliseconds(50))
        guard let editor = window.firstResponder as? NSTextView else { throw DoviRemuxerError("Missing L5 editor") }
        editor.insertText("6", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(50))
        try expect(draft.rpu.area.top == 2, "Typing does not save the value before leaving the field")
        let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        NSApp.sendEvent(shortcut)
        try expect(draft.rpu.area.top == 6, "Command-Return saves the edited value before preparing the job")
        try await waitUntil { !queue.jobs.isEmpty || model.error != nil }
        try expect(queue.jobs.first?.value?.request.options.rpu.area.top == 6,
                   "Command-Return runs with the value still being edited: \(model.error ?? "")")
        queue.stopAll()
        try await waitUntil { !queue.hasWork }
    }
}
