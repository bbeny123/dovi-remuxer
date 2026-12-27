import Foundation
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleReload(context: RemuxModel, root: URL) async throws {
        try await checkSubtitleImportSelection(context: context, root: root)
        let url = root.appendingPathComponent("Reload target.srt")
        let text = "<i>Hello…</i>\n<i>Again</i>"
        let content = "1\n00:00:01,000 --> 00:00:02,000\n\(text)\n\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        let model = SubtitleModel()
        _ = model.acceptDrop([url], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy && model.difference != nil }
        guard let source = model.target else { throw DoviRemuxerError("Missing reload target") }

        source.undoManager.beginUndoGrouping()
        source.setText("Redo survives reload", cueID: 0)
        source.undoManager.endUndoGrouping()
        source.undoManager.undo()
        try await waitUntil { !model.busy }
        let encoding = source.encoding
        try expect(!source.modified && source.undoManager.canRedo, "Undo to the original text retains Redo")
        model.reloadEncoding(source, encoding: .utf16BE)
        model.cancel()
        try expect(source.isReady && source.cues[0].text == text && source.encoding == encoding
                   && source.detectedEncoding == .utf8 && source.undoManager.canRedo && model.difference != nil && !model.busy,
                   "Cancelled encoding reload restores the ready editor without restarting comparison")
        source.undoManager.redo()
        try expect(source.cues[0].text == "Redo survives reload", "Redo works after cancelling an encoding reload")
        source.undoManager.undo()
        model.reloadEncoding(source, encoding: .utf16BE)
        try await waitUntil { !source.loading && !model.busy }
        try expect(source.failure != nil && source.isReady && source.cues[0].text == text
                   && source.encoding == encoding && source.undoManager.canRedo && model.difference != nil,
                   "Failed decoding retains the valid document, encoding, preview and Redo")
        let host = NSHostingView(rootView: SubtitleView(model: model, context: context))
        let window = testWindow(1000, 700, content: host)
        window.orderFront(nil)
        defer { window.close() }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return subtitleEditors(host).contains { $0.source === source && $0.cueID == 0 }
        }
        model.cancel()
        try expect(model.difference != nil && source.undoManager.canRedo,
                   "Idle Stop preserves a valid preview even when its source has a reload warning")
        source.undoManager.redo()
        try expect(source.cues[0].text == "Redo survives reload", "Redo works after a decoding failure")
        source.undoManager.undo()

        try await waitUntil { !model.busy }
        model.reloadEncoding(source, encoding: .utf16BE)
        model.setShift("20", for: source)
        model.cancel()
        try expect(model.difference == nil && !model.busy,
                   "Changing timing during reload invalidates the retired preview instead of restoring stale timestamps")
        model.setShift("0", for: source)
        try await waitUntil { !model.busy && model.difference != nil }

        model.setShift("1", for: source)
        model.reloadEncoding(source, encoding: .utf8)
        try expect(source.loading && model.difference == nil && !model.busy,
                   "Encoding reload immediately retires the old comparison and its editors")
        source.setText("Late edit", cueID: 0)
        try expect(source.cues[0].text == text && !source.modified,
                   "A stale editor callback cannot change a document being reloaded")
        let output = root.appendingPathComponent("Reload target.Edited.srt")
        do {
            try model.export(source, to: output)
            throw DoviRemuxerError("Exported the old decoding during reload")
        } catch {
            try expect(error.localizedDescription == "Wait for subtitle reading to finish."
                       && !FileManager.default.fileExists(atPath: output.path),
                       "Export rejects the old decoding until reload finishes")
        }
        try await waitUntil { !source.loading && !model.busy && model.difference != nil }
        source.undoManager.beginUndoGrouping()
        source.toggleTopPlacement(cueID: 0)
        source.undoManager.endUndoGrouping()
        try expect(source.cues[0].text == "{\\an8}" + text,
                   "Placement changes only the alignment tag, retaining ellipsis and italic markup")
        try await waitUntil { !model.busy }
        try expect(model.left[0].text == "{\\an8}<i>Hello...\nAgain</i>",
                   "Current normalization remains a live preview transformation")
        var original = SubtitleNormalization(); original.ellipsis = .off; original.italics = .off
        model.configure(original)
        try await waitUntil { !model.busy }
        try model.export(source, to: output)
        let exported = try SRTDocument(String(contentsOf: output, encoding: .utf8))
        try expect(model.left[0].text == "{\\an8}" + text && exported.cues[0].text == "{\\an8}" + text,
                   "Keep original restores the original formatting after adding placement")
        let bytes = try Data(contentsOf: output)
        try expect(!bytes.starts(with: [0xef, 0xbb, 0xbf]) && String(data: bytes, encoding: .utf8) != nil,
                   "Published subtitles are UTF-8 without a BOM")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        var rejected = false
        do { try model.export(source, to: output) } catch { rejected = true }
        try expect(try rejected && Data(contentsOf: output) == bytes
                   && Set(FileManager.default.contentsOfDirectory(atPath: root.path)) == Set(files),
                   "Failed publication preserves the existing export and leaves no staging file")
        source.undoManager.undo()
        try expect(source.cues[0].text == text && !source.modified, "Placement Undo restores the original text")
        source.undoManager.redo()
        try expect(source.cues[0].text == "{\\an8}" + text && source.modified, "Placement Redo retains the original formatting")
        model.reloadEncoding(source, encoding: .windows1252)
        try expect(!source.loading && source.cues[0].text == "{\\an8}" + text,
                   "Reload cannot discard already accepted edits")
        model.cancel()

        let pending = SubtitleModel(), otherURL = root.appendingPathComponent("Ready second.srt")
        try content.write(to: otherURL, atomically: true, encoding: .utf8)
        _ = pending.acceptDrop([url, otherURL], session: context.session)
        // Model the completed second read before the first read has delivered its result.
        let first = pending.sources[0], second = pending.sources[1]
        second.loaded(data: Data(content.utf8), document: try SRTDocument(content), images: nil, encoding: .utf8)
        try expect(pending.target == nil && first.loading, "The first unresolved import reserves automatic target selection")
        pending.remove(first)
        try expect(pending.target === second, "Removing the earlier import promotes the ready SRT to target")
        pending.cancel()
    }

    @MainActor private static func checkSubtitleImportSelection(context: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("late-subtitle-import")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = root.appendingPathComponent("Selection A.srt"), b = root.appendingPathComponent("Selection B.srt")
        let c = folder.appendingPathComponent("Selection C.srt")
        for file in [a, b, c] {
            try "1\n00:00:01,000 --> 00:00:02,000\nSelection\n".write(to: file, atomically: true, encoding: .utf8)
        }
        try await concurrently(["reference", "target", "target reselect", "pending target", "pending target reselect"]) { scenario in
            let model = SubtitleModel()
            _ = model.acceptDrop([a, b], session: context.session)
            try await waitUntil { !model.anyLoading && !model.busy }
            let original = model.sources[0], other = model.sources[1]
            let asTarget = scenario != "reference"
            try expect(model.acceptDrop([scenario.hasPrefix("pending") ? c : folder], session: context.session, asTarget: asTarget),
                       "Subtitles accepts a late import: " + scenario)
            if scenario == "target" { model.setTarget(other) }
            else if scenario.hasSuffix("reselect") { model.setTarget(original) }
            else { model.select(original) }
            let target = model.targetID, reference = model.selectedID
            try await waitUntil { !model.scanning && !model.anyLoading && !model.busy }
            try expect(model.sources.count == 3 && model.sources[2].document != nil
                       && model.targetID == target && model.selectedID == reference,
                       "Late discovery and decoding import data without overriding the newer selection: " + scenario)
        }
        for removedIndex in 0..<2 {
            let model = SubtitleModel()
            _ = model.acceptDrop([a, b], session: context.session)
            try await waitUntil { !model.anyLoading && !model.busy }
            let removed = model.sources[removedIndex], remaining = model.sources[1 - removedIndex]
            try expect(model.acceptDrop([folder, a, b], session: context.session), "Start folder discovery containing existing sources")
            model.remove(removed)
            let target = model.targetID, reference = model.selectedID
            try await waitUntil { !model.scanning && !model.anyLoading && !model.busy }
            try expect(model.sources.count == 2 && !model.inputs.contains(removed.url)
                       && model.sources.contains { $0 === remaining }
                       && model.sources.contains { $0.url == c && $0.document != nil }
                       && model.targetID == target && model.selectedID == reference,
                       "Folder discovery retains newer removals and existing source identity while importing new subtitles")
        }
    }

    @MainActor static func checkSubtitlePreviewCancellation(context: RemuxModel, root: URL) async throws {
        let a = root.appendingPathComponent("Cancelled target.srt"), b = root.appendingPathComponent("Cancelled reference.srt")
        let content = "1\n00:00:01,000 --> 00:00:02,000\nSubtitle\n\n"
        for file in [a, b] { try content.write(to: file, atomically: true, encoding: .utf8) }
        let subtitles = SubtitleModel()
        try expect(subtitles.acceptDrop([a, b], session: context.session), "Subtitle pair is accepted")
        try await waitUntil { !subtitles.anyLoading && !subtitles.busy && subtitles.difference != nil }
        guard let target = subtitles.target, let reference = subtitles.reference else { throw DoviRemuxerError("Missing subtitle pair") }
        let original = target.cues
        subtitles.setOffset("invalid", for: reference)
        try await waitUntil { !subtitles.busy }
        try expect(subtitles.difference != nil && subtitles.error != nil && target.cues == original,
                   "An invalid offset reports an error and keeps the last preview")
        subtitles.setOffset("0", for: reference)
        try await waitUntil { !subtitles.busy }
        try expect(subtitles.difference != nil && subtitles.error == nil, "Correcting the offset clears the error")

        subtitles.setShift("1000", for: target)
        try expect(subtitles.busy && subtitles.difference != nil, "A pending timing edit retains the old preview only while recomputing")
        subtitles.cancel()
        try expect(!subtitles.busy && subtitles.difference == nil && target.shift == "1000" && target.cues == original,
                   "Cancelling a timing recomputation removes the stale preview without discarding edits")
        subtitles.refresh()
        try await waitUntil { !subtitles.busy && subtitles.difference != nil }
        try expect(subtitles.left.first?.start == 2000, "A new comparison uses the preserved timing edit")
        subtitles.cancel()
        try expect(subtitles.difference != nil && subtitles.left.first?.start == 2000,
                   "An idle cancellation preserves an already current comparison")
        subtitles.reloadEncoding(target, encoding: .auto)
        try expect(target.loading && !subtitles.busy, "Encoding reload starts independently of comparison work")
        subtitles.cancel()
        try expect(subtitles.difference != nil && subtitles.left.first?.start == 2000 && target.failure != nil && !subtitles.busy,
                   "Cancelling a reload restores its unchanged completed preview without restarting comparison")
        subtitles.reloadEncoding(target, encoding: .auto)
        try expect(subtitles.difference == nil, "An encoding retry cannot show the cancelled document's preview")
        try await waitUntil { !subtitles.anyLoading && !subtitles.busy && subtitles.difference != nil }
        try expect(subtitles.left.first?.start == 2000, "An encoding retry restores the edited timing with its newly loaded document")
    }

    @MainActor static func checkSubtitleFileChange(context: RemuxModel, root: URL) async throws {
        let url = root.appendingPathComponent("Changed on disk.srt"), model = SubtitleModel()
        func write(_ text: String) throws { try "1\n00:00:01,000 --> 00:00:02,000\n\(text)\n".write(to: url, atomically: true, encoding: .utf8) }
        func add() async throws {
            _ = model.acceptDrop([url], session: context.session)
            try await waitUntil { !model.anyLoading && !model.busy }
        }
        try write("Old"); try await add()
        guard let source = model.target else { throw DoviRemuxerError("Missing changed subtitle target") }
        try write("New text"); try await add()
        try expect(model.sources.count == 1 && source.cues[0].text == "New text", "Adding a changed file again reads its new text")
        source.setText("Edited", cueID: 0)
        try write("Newest text"); try await add()
        try expect(source.cues[0].text == "Edited" && source.failure != nil, "Adding a changed file again keeps edits and explains why")
    }
}
