import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkL5(_ info: InfoModel, context: RemuxModel, queue: JobQueue, root: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        try await checkL5Preview(root: root)
        try await checkL5DuringMetadata(context: context, root: root)
        try await checkL5CaptureRetry(context: context, root: root)
        let size = window.contentLayoutRect.size, count = context.configuration.l5SampleCount, toneMap = context.configuration.l5ToneMap
        defer { window.setContentSize(size); context.configuration.l5SampleCount = count; context.configuration.l5ToneMap = toneMap }
        context.configuration.l5ToneMap = .reinhard
        navigation.section = .info
        // The Remux and Hybrid tests can already have persisted samples for the original fixture.
        let source = root.appendingPathComponent("l5-workspace-bars.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        info.setCaptureInput(source, session: context.session); info.tab = .l5
        let workspace = L5Workspace(info: info, context: context, queue: queue, root: root, window: window, source: source)
        let detectionWidth = try await workspace.detects()
        try await workspace.inspects()
        try await workspace.replaces(detectionWidth: detectionWidth)
        try await workspace.edits()
        try await workspace.addsAutomatically()
        try await workspace.removes()
        try await workspace.limits()
        try await workspace.invalidates()
        try await workspace.opensBackgroundSamples()
        print("PASS: L5 workspace model, replacement, duplicate review, session state, source/filter invalidation and raw HEVC")
    }

    /// Colors, tooltips and merging of samples, derived from one real detection.
    @MainActor private static func checkL5Verdicts(_ detection: L5Detection) throws {
        var majority = detection
        let last = majority.samples[2]
        majority.samples[2] = L5Sample(requestedSeconds: last.requestedSeconds, frame: last.frame,
                                     area: ActiveArea(top: 9, bottom: 24, left: 12, right: 20))
        try expect(majority.sampleColor(at: 0) == .green && majority.sampleColor(at: 1) == .green && majority.sampleColor(at: 2) == .orange,
                   "Both L5 workspaces mark majority samples green and the minority orange")
        try expect(majority.detectionHelp == "Sample results\nMatching: 2/3\nDifferent: 1/3",
                   "The detection tooltip identifies the results and counts matching and different samples")
        majority.samples[2] = L5Sample(requestedSeconds: last.requestedSeconds, frame: nil, area: nil)
        try expect(majority.sampleColor(at: 2) == .red && majority.detectionHelp == "Sample results\nMatching: 2/3\nUnresolved: 1/3",
                   "Failed samples remain separate from valid minority results")
        let single = L5Detection(video: majority.video, samples: [majority.samples[0]])
        try expect(single.sampleStatus.symbol == "checkmark" && single.sampleStatus.color == .secondary
                   && single.sampleStatusText == "1 sample" && !single.detectionHelp.contains("No majority"),
                   "One valid sample is neutral, without a warning or a multi-sample consensus claim")
        let failed = L5Detection(video: majority.video, samples: [majority.samples[2]])
        try expect(failed.sampleStatus.color == .red && failed.addingSamples(from: failed).samples.count == 1,
                   "A failed sample remains an error and repeating its automatic request cannot append a duplicate")
        var nearlyFull = single
        nearlyFull.samples += (0..<10).map { L5Sample(requestedSeconds: Double($0 + 100), frame: nil, area: nil) }
        let filled = nearlyFull.addingSamples(from: detection)
        try expect(filled.samples.count == 12 && filled.samples.first?.frame?.seconds == 2
                   && filled.samples.dropFirst().map(\.requestedSeconds) == nearlyFull.samples.map(\.requestedSeconds),
                   "Automatic additions use only the remaining capacity, prepend unique frames and preserve every existing sample")
    }

    @MainActor private static func checkL5SampleCards(_ info: InfoModel, window: NSWindow) async throws {
        guard let result = info.l5Detection else { throw DoviRemuxerError("Missing L5 samples") }
        let samples = (0..<10).map { index in
            let sample = result.samples[index % result.samples.count]
            return L5Sample(requestedSeconds: sample.requestedSeconds, frame: sample.frame, area: ActiveArea())
        }
        info.l5Detection = L5Detection(video: result.video, samples: samples)
        try await waitUntil { controlElement(window.contentView!, title: "L5 sample 10") != nil }
        let smallWidth = controlFrame(controlElement(window.contentView!, title: "L5 sample 1")!).width
        try expect(smallWidth < 220, "L5 cards retain a compact content-based minimum width")
        try await snapshot(window, name: "l5-ten-compact")
        info.l5Detection = L5Detection(video: result.video, samples: samples.map {
            L5Sample(requestedSeconds: $0.requestedSeconds, frame: $0.frame,
                     area: ActiveArea(top: 888, bottom: 888))
        })
        try await waitUntil {
            controlElement(window.contentView!, title: "L5 sample 1").flatMap { controlAttribute($0, "accessibilityValue") as? String }
                == ActiveArea(top: 888, bottom: 888).text
        }
        try expect(abs(controlFrame(controlElement(window.contentView!, title: "L5 sample 1")!).width - smallWidth) < 1,
                   "The minimum sample card accommodates two three-digit margins and two zeros")
        info.l5Detection = L5Detection(video: result.video, samples: samples.map {
            L5Sample(requestedSeconds: $0.requestedSeconds, frame: $0.frame,
                     area: ActiveArea(top: 1000, bottom: 1000, left: 1000, right: 1000))
        })
        try await waitUntil { controlFrame(controlElement(window.contentView!, title: "L5 sample 1")!).width > smallWidth + 10 }
        let frames = (1...10).map { controlFrame(controlElement(window.contentView!, title: "L5 sample \($0)")!) }
        try expect(Set(frames.map { Int($0.midY.rounded()) }).count == 2,
                   "Ten cards with four-digit margins wrap into two rows at minimum window width")
        let bounds = controlFrame(window.contentView!)
        try expect(frames.allSatisfy { $0.minX >= bounds.minX && $0.maxX <= bounds.maxX },
                   "Every L5 sample is visible without horizontal scrolling or clipping")
        try await snapshot(window, name: "l5-ten-wide")
        info.l5Detection = result
    }

    @MainActor private static func checkL5CaptureRetry(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), info = InfoModel(), queue = JobQueue()
        guard let ffmpeg = context.tools?.paths["ffmpeg"] else { throw DoviRemuxerError("Missing FFmpeg") }
        let directory = root.appendingPathComponent("l5-capture-retry")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Retry.mkv")
        let failOnce = directory.appendingPathComponent("fail-once"), wrapper = directory.appendingPathComponent("ffmpeg.py")
        try FileManager.default.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        try Data().write(to: failOnce)
        let paths = String(decoding: try JSONSerialization.data(withJSONObject: [ffmpeg.path, failOnce.path], options: .withoutEscapingSlashes),
                           as: UTF8.self)
        try """
        #!/usr/bin/env python3
        import os, sys
        from pathlib import Path
        tool, marker = \(paths)
        if "-ss" in sys.argv and Path(marker).exists():
            Path(marker).unlink()
            sys.exit("Temporary keyframe capture failure")
        os.execv(tool, [tool, *sys.argv[1:]])
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        context.configuration.tools["ffmpeg"] = wrapper.path
        context.configuration.l5SampleCount = 3
        context.tools = try Tools(configuration: context.configuration)
        info.setCaptureInput(source, session: context.session)
        info.perform(.detectL5, context: context, queue: queue)
        try await waitUntil { !info.busy }
        guard let first = info.l5Detection else { throw DoviRemuxerError("Missing first detection") }
        try expect(first.validCount == 2 && first.samples[0].frame == nil && info.l5PreviewIssue != nil,
                   "Info shows the failed keyframe. Valid: \(first.validCount), issues: \(first.samples.map(\.issue)), preview: \(info.l5PreviewIssue ?? "none")")
        let window = testWindow(240, 100)
        defer { window.close() }
        window.contentView = NSHostingView(rootView: L5DetectionButton(result: first, automatic: info.automaticL5Detection) { adding in
            info.perform(.detectL5, context: context, queue: queue, addingL5Samples: adding)
        }.frame(width: 240, height: 100))
        window.orderFront(nil)
        try await waitUntil { isEnabled(controlElement(window.contentView!, title: "Retry detection", role: .button)) == true }
        try await pressControl("Retry detection", in: window, role: .button)
        try await waitUntil { !info.busy && info.l5Detection?.status == .consistent }
        try expect(info.l5Detection?.status == .consistent && info.l5PreviewIssue == nil,
                   "Retry reads the missing keyframe and clears the old sample error")
        print("PASS: incomplete L5 capture offers Retry detection and recovers the missing keyframe")
    }

    @MainActor private static func checkL5DuringMetadata(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("l5-metadata-arrival")
        let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: directory)
        defer { gate.release() }
        context.configuration.l5SampleCount = 3
        let source = directory.appendingPathComponent("Video.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        let info = InfoModel()
        info.setCaptureInput(source, session: context.session)
        info.prepareL5Preview(context: context)
        info.perform(.detectL5, context: context, queue: JobQueue())
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        _ = try await context.analysis.read(source, context: context)
        info.updateL5Video(context: context)
        try expect(info.busy && info.captureDuration == 4, "Shared metadata arrives while the first L5 detection is still running")
        gate.release()
        try await waitUntil { !info.busy }
        try expect(info.captureError == nil && info.l5Detection?.samples.count == 3 && info.captured != nil,
                   "The first detection publishes samples and preview even when shared metadata arrives during capture")
        info.invalidateTemporaryResults()
        try expect(info.captured == nil && info.captureDuration == 4, "Cleaning working files drops the preview but keeps the position slider usable")

        let opened = InfoModel()
        opened.setCaptureInput(source, session: context.session)
        _ = try await context.analysis.read(source, context: context)
        opened.busy = true
        opened.updateL5Video(context: context)
        try expect(opened.captureIndex == Int(opened.captureDuration! * opened.captureFPS / 2), "L5 opened during another Info read starts in the middle of the video")

        let (switching, switchGate) = try gatedModel(configured, tool: "ffmpeg", root: root.appendingPathComponent("l5-source-switch"))
        defer { switchGate.release(); switching.analysis.cancel() }
        let next = root.appendingPathComponent("l5-bars.mkv"), switched = InfoModel()
        switched.setCaptureInput(source, session: switching.session)
        switched.captureIndex = 3
        switched.prepareL5Preview(context: switching)
        switched.perform(.detectL5, context: switching, queue: JobQueue())
        try await waitUntil { FileManager.default.fileExists(atPath: switchGate.entered.path) }
        switched.setCaptureInput(next, session: switching.session)
        _ = try await switching.analysis.read(next, context: switching)
        switched.prepareL5Preview(context: switching)
        switchGate.release()
        try await waitUntil { !switched.busy }
        try expect(switched.captureSource == next && switched.captureDuration == 4 && switched.captureIndex == 10 && switched.captured == nil,
                   "A source chosen during detection starts at its own middle frame: \(switched.captureIndex)")

        let (shared, sharedGate) = try gatedModel(configured, tool: "ffprobe", root: root.appendingPathComponent("l5-shared-preview"))
        defer { sharedGate.release(); shared.analysis.cancel() }
        shared.session.add([source])
        shared.analysis.synchronize(shared, preferred: [source], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: sharedGate.entered.path) }
        let inspection = L5Inspection(video: source, temp: root.appendingPathComponent("l5-shared-frame"), result: nil, detectionStamp: nil)
        inspection.start(context: shared)
        await Task.yield()
        try expect(inspection.busy && !shared.logs.contains { $0.level == .command && $0.message.contains("-show_frames") },
                   "Inspect joins the running shared analysis instead of launching a competing frame probe")
        sharedGate.release()
        try await waitUntil { !inspection.busy && !shared.analysis.busy }
        let probes = shared.logs.filter { $0.level == .command && ($0.message.contains("-show_streams") || $0.message.contains("-show_entries")) }
        try expect(inspection.frame != nil && probes.count == 1,
                   "Inspect reuses completed shared metadata without repeating ffprobe: \(inspection.captureError ?? "no capture error"), \(probes.map(\.message))")
    }
}

extension DoviRemuxerAppChecks {
    /// The L5 tab with one source; each step continues with the samples that the previous one left.
    @MainActor private struct L5Workspace {
        let info: InfoModel, context: RemuxModel, queue: JobQueue, root: URL, window: NSWindow, source: URL
        let area = ActiveArea(top: 8, bottom: 24, left: 12, right: 20)

        private func samplesMenu(choosing title: String? = nil) async throws -> [(title: String, enabled: Bool)] {
            try await useMenu(choosing: title) { try await pressControl("Auto detect", in: window) }
        }

        func detects() async throws -> CGFloat? {
            window.makeKeyAndOrderFront(nil)
            context.configuration.l5SampleCount = 3
            _ = try await context.analysis.read(source, context: context)
            info.prepareL5Preview(context: context)
            try expect(info.captured == nil && info.captureIndex == 10 && info.captureDuration == 4,
                       "Shared metadata positions the slider without capturing a frame: index=\(info.captureIndex), duration=\(info.captureDuration ?? -1), captured=\(info.captured != nil)")
            try await waitUntil { controlElement(window.contentView!, title: "Auto detect", role: .button) != nil }
            let detectionWidth = controlElement(window.contentView!, title: "Auto detect", role: .button).map { controlFrame($0).width }
            try await pressControl("Preview", in: window)
            try await waitUntil { !info.busy }
            try expect(info.captured != nil && info.l5Detection == nil, "Preview loads the initial frame without adding a sample")
            try expect(controlElement(window.contentView!, title: source.lastPathComponent) != nil
                       && controlElement(window.contentView!, title: source.deletingLastPathComponent().path) != nil,
                       "Info L5 shows the source filename separately from its directory")
            let frame = info.captureIndex
            info.captureIndex = 0
            try await waitUntil { isEnabled(controlElement(window.contentView!, title: "Add sample", role: .button)) == false }
            try expect(controlElement(window.contentView!, title: "Preview", role: .button) == nil,
                       "Changing frame keeps a disabled plus instead of reverting to Preview")
            info.captureIndex = frame
            info.perform(.detectL5, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.captureError == nil && info.l5Detection?.status == .consistent && info.l5Detection?.samples.count == 3 && info.area == area,
                       "L5 auto detection displays the consensus from three real keyframes")
            try expect(info.l5Detection?.samples.map(\.requestedSeconds) == [1,2,3], "Auto detection uses source duration independently of the global sample")
            try checkL5Verdicts(info.l5Detection!)
            try await snapshot(window, name: "l5-autodetect")
            try await checkL5InfoScrolling(context: context, source: source, window: window)
            try await waitUntil { controlElement(window.contentView!, title: "Remove sample") != nil }
            guard let sample = controlElement(window.contentView!, title: "L5 sample 1"),
                  let position = controlElement(window.contentView!, title: "L5 frame number"),
                  let replace = controlElement(window.contentView!, title: "Remove sample") else {
                throw DoviRemuxerError("Missing L5 sample, frame or replacement control")
            }
            try expect(controlFrame(sample).midY > controlFrame(position).midY && controlFrame(replace).width < 128,
                       "Detected samples sit above the timeline and Replace sample stays compact")
            if let detectionWidth, let detected = controlElement(window.contentView!, title: "Detected") {
                try expect(abs(controlFrame(detected).width + 22 - detectionWidth) < 1,
                           "Detected plus its separate status icon reserves the same width as Auto detect")
            }
            try expect(isEnabled(controlElement(window.contentView!, title: "Detected")) == false,
                       "The complete unchanged automatic set disables Detected")
            try await pressControl("L5 sample 2", in: window)
            try await waitUntil { info.selectedL5Sample == 1 }
            try expect(info.captureIndex == 10 && info.captured?.seconds == 2, "Clicking a sample opens its actual keyframe")
            return detectionWidth
        }

        func inspects() async throws {
            info.rememberL5Preview(context: context)
            let inspection = L5Inspection(video: source, temp: try context.directories.info.workingDirectory, result: nil, detectionStamp: nil)
            inspection.start(context: context)
            try expect(!inspection.busy && inspection.frame?.image == info.captured?.image && inspection.result?.samples.count == 3,
                       "Inspect opens the last displayed Info sample and cached detection without launching another capture")
            inspection.frameNumber = 15
            inspection.capture(context: context)
            try await waitUntil { !inspection.busy }
            try expect(inspection.frame?.seconds == 3, "Inspect navigation displays the requested frame")
            info.prepareL5Preview(context: context)
            let reopened = L5Inspection(video: source, temp: root.appendingPathComponent("independent-working"), result: nil, detectionStamp: nil)
            reopened.start(context: context)
            try expect(info.captured?.seconds == 3 && reopened.frame?.image == inspection.frame?.image && !reopened.busy,
                       "Closing and reopening either workspace retains the actual frame, including an independent working directory")
            info.selectL5Sample(1)
            info.rememberL5Preview(context: context)
        }

        func replaces(detectionWidth: CGFloat?) async throws {
            let images = info.l5Detection!.samples.compactMap { $0.frame?.image }
            let stamps = try images.map { try FileStamp($0) }
            info.captureIndex = 0
            info.perform(.capture, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.captureError == nil && info.captured?.seconds == 0 && info.l5Detection?.samples[1].frame?.seconds == 2,
                       "Capturing a preview leaves the selected sample unchanged")
            let captureCommands = commandCount(context)
            info.changeL5Sample(context: context)
            try expect(commandCount(context) == captureCommands, "Replacing a sample uses the displayed cached frame without another tool call")
            try expect(info.captureError == nil && info.l5Detection?.samples[1].frame?.seconds == 0 && info.l5Detection?.status == .consistent,
                       "Replacing one selected sample updates the consensus")
            try expect(try images.map { try FileStamp($0) } == stamps, "Replacement retains the other cached frames without rewriting them")
            info.captureIndex = 5
            info.perform(.capture, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.l5Detection?.status == .consistent, "Slider/Enter preview navigation cannot change the detection verdict")
            info.changeL5Sample(context: context)
            try expect(info.l5SampleActions.changeIssue != nil && info.l5Detection?.status == .consistent
                       && info.l5Detection?.samples[1].frame?.seconds == 0,
                       "A duplicate preview cannot replace a sample or change the detection verdict")
            try await snapshot(window, name: "l5-duplicate")
            if let detectionWidth, let menu = controlElement(window.contentView!, title: "Auto detect", role: .button) {
                try expect(abs(controlFrame(menu).width + 22 - detectionWidth) < 1,
                           "The detection menu and result icon retain the original total width")
            }
            info.perform(.detectL5, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.l5Detection?.status == .consistent && info.l5Detection?.samples[1].frame?.seconds == 2,
                       "Auto detection restores the time-distributed sample set from cache")
        }

        func edits() async throws {
            info.captureIndex = 0
            info.perform(.capture, context: context, queue: queue)
            try await waitUntil { !info.busy }
            let freshPreview = info.captured?.image
            try expect(info.l5SampleActions.addIssue == nil,
                       "A unique preview can be added while another sample remains selected")
            info.area.top = 9
            let beforeAdd = commandCount(context)
            try await pressControl("Add sample", in: window)
            try await waitUntil { info.l5Detection?.samples.count == 4 }
            try expect(info.captured?.image == freshPreview && commandCount(context) == beforeAdd
                       && info.selectedL5Sample == 3 && info.l5Detection?.majorityArea == area,
                       "Plus saves the current preview without tools and selects the appended sample")
            let edited = L5Inspection(video: source, temp: root, result: nil, detectionStamp: nil)
            edited.start(context: context)
            try expect(!edited.busy && edited.result?.samples.count == 4 && edited.selectedSample == 3
                       && edited.area.top == 9 && edited.sampleActions.removesSample,
                       "Inspect restores the expanded set and offers removal for the unchanged selected sample")
            edited.area.top = 10
            try expect(!edited.sampleActions.removesSample && edited.sampleActions.changeIssue == nil,
                       "Changing only margins offers replacement on the same frame")
            edited.changeSample(context: context)
            info.prepareL5Preview(context: context)
            try expect(info.l5Detection?.samples.count == 4 && info.area.top == 10 && info.l5Detection?.samples[3].area?.top == 10,
                       "Replacing margins in Inspect updates the shared set without appending another tile")
            edited.frameNumber = 5
            edited.capture(context: context)
            try await waitUntil { !edited.busy }
            edited.changeSample(context: context); edited.addSample(context: context)
            try expect(edited.sampleActions.changeIssue != nil && edited.sampleActions.addIssue != nil
                       && edited.result?.samples[3].frame?.seconds == 0 && edited.result?.samples.count == 4,
                       "Another sample's keyframe blocks both addition and replacement")
            edited.selectSample(3, context: context)
            let margins = edited.area
            let leftNeighbor = edited.result!.samples[2]
            edited.changeSample(context: context)
            try expect(edited.result?.samples.count == 3 && edited.selectedSample == 2
                       && edited.frame?.image == leftNeighbor.frame?.image && edited.area == leftNeighbor.area,
                       "Removing an Inspect sample selects its left neighbor and opens that sample's preview")
            edited.frameNumber = 0
            edited.capture(context: context)
            try await waitUntil { !edited.busy }
            edited.area = margins
            try expect(edited.frame?.seconds == 0 && edited.captureError == nil,
                       "The deleted frame can be previewed again: \(edited.frame?.seconds.description ?? "none"), \(edited.captureError ?? "no error")")
            edited.addSample(context: context)
            try expect(edited.result?.samples.count == 4 && edited.selectedSample == 3 && edited.area.top == 10,
                       "Inspect plus adds a unique retained preview independently of selection")
        }

        func addsAutomatically() async throws {
            let edited = L5Inspection(video: source, temp: root, result: nil, detectionStamp: nil)
            edited.start(context: context)
            let manual = edited.result!.samples[3]
            info.l5Detection = L5Detection(video: edited.result!.video, samples: [manual])
            let beforeAutomaticAdd = commandCount(context)
            _ = try await samplesMenu(choosing: "Add automatic samples")
            try await waitUntil { !info.busy && info.l5Detection?.samples.count == 4 }
            try expect(info.l5Detection?.samples.compactMap { $0.frame?.seconds } == [1, 2, 3, 0]
                       && info.l5Detection?.samples.last?.area?.top == 10,
                       "Adding automatic samples in Info prepends unique frames and preserves the manually corrected sample")
            let actions = try await samplesMenu()
            try expect(actions.contains { $0.0 == "Add automatic samples" && !$0.1 }
                       && actions.contains { $0.0 == "Replace all with automatic samples" && $0.1 },
                       "All automatic frames already present disables additions even with extra manual samples, while replacement stays available")
            let supplemented = L5Inspection(video: source, temp: root, result: nil, detectionStamp: nil)
            supplemented.start(context: context)
            supplemented.detect(context: context, addingSamples: true)
            try expect(!supplemented.busy && supplemented.frame != nil,
                       "Cached sample-menu actions update immediately without disabling or blanking the inspector")
            try await waitUntil { !supplemented.busy }
            try expect(supplemented.result?.samples.count == 4 && supplemented.result?.samples.last?.area?.top == 10
                       && commandCount(context) == beforeAutomaticAdd,
                       "Inspect shares the augmented set, skips existing automatic frames and reuses the detection cache")
            _ = try await samplesMenu(choosing: "Replace all with automatic samples")
            try await waitUntil { !info.busy }
            try expect(info.l5Detection?.samples.count == 3 && info.l5Detection?.samples.allSatisfy { $0.area == area } == true,
                       "Explicit automatic replacement discards manual changes and restores the original time-distributed set")
            try expect(info.l5Detection?.matchesAutomatic(info.automaticL5Detection) == true,
                       "Restoring the full automatic set returns to Detected")
        }

        func removes() async throws {
            let complete = info.l5Detection!
            var partial = complete
            partial.samples[0] = L5Sample(requestedSeconds: 1, frame: nil, area: nil, issue: "Unavailable frame")
            context.l5Preview.remember(partial, source: source, settings: context.configuration.l5Settings)
            let unresolved = L5Inspection(video: source, temp: root, result: nil, detectionStamp: nil)
            unresolved.start(context: context); unresolved.selectSample(1, context: context)
            unresolved.changeSample(context: context)
            try expect(unresolved.selectedSample == 0 && unresolved.frame == nil && unresolved.frameNumber == 5
                       && unresolved.sampleActions.removesSample,
                       "Removing a sample also selects an unresolved left neighbor and updates the requested frame position")
            try expect(unresolved.issue == "Unavailable frame", "A sample without a frame explains its issue")
            unresolved.captureError = "Preview failed"
            try expect(unresolved.issue == "Preview failed", "A failed preview is shown instead of the selected sample's older issue")
            unresolved.changeSample(context: context)
            try expect(unresolved.selectedSample == 0 && unresolved.frame?.image == complete.samples[2].frame?.image,
                       "Removing the unresolved first sample selects the valid sample to its right")
            context.l5Preview.remember(complete, source: source, settings: context.configuration.l5Settings)
            info.selectL5Sample(1)
            let previousPreview = info.l5Detection?.samples[0].frame?.image
            try await pressControl("Remove sample", in: window)
            try expect(info.l5Detection?.samples.count == 2 && info.selectedL5Sample == 0 && info.captured?.image == previousPreview
                       && info.l5Detection?.matchesAutomatic(info.automaticL5Detection) == false,
                       "Deleting an automatic sample selects its left neighbor and re-enables Auto detect")
            _ = try await samplesMenu(choosing: "Add automatic samples")
            try await waitUntil { !info.busy && info.l5Detection?.samples.count == 3 }
            try expect(info.l5Detection?.samples.compactMap { $0.frame?.seconds } == [2, 1, 3]
                       && info.l5Detection?.matchesAutomatic(info.automaticL5Detection) == true,
                       "Restoring a missing automatic sample returns to Detected even when prepending changes the order")
            let rightPreview = info.l5Detection?.samples[1].frame?.image
            info.selectL5Sample(0); info.changeL5Sample(context: context)
            try expect(info.selectedL5Sample == 0 && info.captured?.image == rightPreview,
                       "Removing the first sample selects its right neighbor")
            for _ in 0..<2 { info.selectL5Sample(0); info.changeL5Sample(context: context) }
            let lastPreview = info.captured?.image
            info.prepareL5Preview(context: context)
            try expect(info.l5Detection?.samples.isEmpty == true && info.captured?.image == lastPreview
                       && info.l5SampleActions.addIssue == nil,
                       "Removing the last Info sample retains its preview and cannot resurrect the cached automatic set")
            try await pressControl("Auto detect", in: window)
            try await waitUntil { !info.busy && info.l5Detection?.samples.count == 3 }
        }

        func limits() async throws {
            let image = info.captured?.image
            info.area.top = 9; info.tab = .information; info.sampleSeconds = 1; info.tab = .l5
            try expect(info.captured?.image == image && info.area.top == 9 && info.l5Detection?.samples.count == 3,
                       "Navigation and global RPU sample changes preserve L5 samples and manual margins")
            var limited = info.l5Detection!
            limited.samples += (0..<9).map { L5Sample(requestedSeconds: Double($0 + 100), frame: nil, area: nil) }
            info.l5Detection = limited
            info.selectL5Sample(0); info.area.top = 9
            info.addL5Sample(context: context)
            try expect(info.selectedL5Sample == 0 && info.l5SampleActions.changeIssue == nil && info.l5Detection?.samples.count == 12,
                       "At twelve samples Info blocks new samples while retaining replacement of the selected sample")
            try await waitUntil { isEnabled(controlElement(window.contentView!, title: "Add sample")) == false }
            let limitedActions = try await samplesMenu()
            try expect(limitedActions.contains { $0.0 == "Add automatic samples" && !$0.1 }
                       && limitedActions.contains { $0.0 == "Replace all with automatic samples" && $0.1 },
                       "At twelve samples the menu disables additions while retaining automatic replacement")
            context.l5Preview.remember(limited, source: source, settings: context.configuration.l5Settings)
            let capped = L5Inspection(video: source, temp: root, result: nil, detectionStamp: nil)
            capped.start(context: context); capped.selectSample(0, context: context)
            capped.area.top = 9; capped.addSample(context: context); capped.changeSample(context: context)
            try expect(capped.selectedSample == 0 && capped.result?.samples.count == 12 && capped.result?.samples[0].area?.top == 9,
                       "Inspect permits replacement at the limit without starting or appending a thirteenth sample")
            let cappedWindow = testWindow(960, 720)
            cappedWindow.contentView = NSHostingView(rootView: L5InspectionView(inspection: capped, context: context, apply: { _ in })
                .preferredColorScheme(.dark))
            cappedWindow.makeKeyAndOrderFront(nil)
            try await waitUntil { controlElement(cappedWindow.contentView!, title: "12", role: .button) != nil }
            try expect(isEnabled(controlElement(cappedWindow.contentView!, title: "Add sample", role: .button)) == false, "Inspect retains a disabled plus at the twelve-sample limit")
            cappedWindow.close()
            context.configuration.l5SampleCount = 12
            info.perform(.detectL5, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.l5Detection?.samples.count == 12 && info.l5Detection?.status == .inconclusive, "The next run supports twelve automatic samples and flags repeated keyframes in short movies")
            window.setContentSize(NSSize(width: 1050, height: 800))
            try await snapshot(window, name: "l5-twelve-small")
            try await checkL5SampleCards(info, window: window)
        }

        func invalidates() async throws {
            context.configuration.l5ToneMap = .none
            info.prepareL5Preview(context: context)
            try expect(info.captured == nil && info.l5Detection == nil && info.selectedL5Sample == nil, "Changing HDR filters clears the complete L5 analysis")
            context.configuration.l5SampleCount = 2
            info.perform(.detectL5, context: context, queue: queue)
            context.configuration.l5ToneMap = .clip
            try await waitUntil { !info.busy }
            try expect(info.l5Detection == nil && info.captured == nil, "A late auto detection cannot restore results from a previous HDR filter")
            info.perform(.detectL5, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.l5Detection?.samples.count == 2 && info.l5Detection?.status == .consistent, "Two samples work after an invalidated operation")
            info.setCaptureInput(root.appendingPathComponent("replacement.HEVC"), session: context.session)
            try expect(info.l5Detection == nil && info.captured == nil, "Changing the source clears previous sample results")
            info.perform(.detectL5, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.captureError?.contains("no index") == true, "Raw HEVC auto detection explains the seeking limitation")
            info.captureIndex = 0
            info.perform(.capture, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.captured != nil && info.captureError == nil, "Raw HEVC retains its manual first-frame preview")
        }

        func opensBackgroundSamples() async throws {
            let backgroundSource = root.appendingPathComponent("l5-background.mkv")
            try FileManager.default.copyItem(at: source, to: backgroundSource)
            let tools = context.tools!, settings = context.configuration.l5Settings
            _ = try await Task.detached {
                try L5Detection.detect(backgroundSource, settings: settings, tools: tools, temp: root, runner: ToolRunner())
            }.value
            let fresh = InfoModel()
            fresh.setCaptureInput(backgroundSource, session: context.session)
            fresh.prepareL5Preview(context: context)
            fresh.area.top = 9
            try expect(fresh.selectedL5Sample == 0 && fresh.captured?.seconds == 1 && fresh.l5SampleActions.changeIssue == nil,
                       "Info opens and permits editing the first cached sample detected outside the L5 workspace")
            let sharedOrder = context.session.inputs
            fresh.setCaptureInput(source, session: context.session)
            try expect(fresh.captureSource == source && !fresh.captureChoice.isAutomatic && context.session.inputs == sharedOrder,
                       "Selecting an existing L5 source is local and preserves the shared reference and source order")
        }
    }
}
