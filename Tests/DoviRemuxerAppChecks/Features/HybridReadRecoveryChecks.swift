import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridReadRecovery(context configured: RemuxModel, root: URL) async throws {
        try await checkHybridMetadataDrops(context: configured, root: root)
        let context = modelCopy(configured), fm = FileManager.default
        let directory = root.appendingPathComponent("hybrid-read-recovery")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("Base.mkv"), donor = directory.appendingPathComponent("Donor.mkv")
        for file in [base, donor] {
            try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: file)
            try "1\n00:00:01,000 --> 00:00:02,000\nNearby subtitle\n\n".write(
                to: file.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
        }
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.asset?.attachments.isEmpty == false && hybrid.donorAsset?.attachments.isEmpty == false
                   && hybrid.tracks.contains(where: \.isExternal), "Recovery inputs contain attachments and nearby subtitles")
        hybrid.tracks.reverse()
        for i in hybrid.tracks.indices {
            hybrid.tracks[i].title = "Manual track \(i)"
            hybrid.tracks[i].languageOverride = "pol"
            if hybrid.tracks[i].kind == .audio { hybrid.tracks[i].selected = false }
        }
        hybrid.asset?.attachments[0].selected = false
        hybrid.donorAsset?.attachments[0].selected = true
        var draft = hybrid.tracks
        for source in [base, donor] {
            let offline = source.appendingPathExtension("offline")
            try fm.moveItem(at: source, to: offline)
            defer { if fm.fileExists(atPath: offline.path) { try? fm.moveItem(at: offline, to: source) } }
            hybrid.detect(context)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.sourceIssues[source] != nil && hybrid.needsDetection && !hybrid.canRun(context: context),
                       "A failed read stays visible, blocks processing and permits Retry")
            try expect(hybrid.tracks == draft && hybrid.asset?.attachments[0].selected == false
                       && hybrid.donorAsset?.attachments[0].selected == true,
                       "A failed Base or Donor read retains both track drafts and attachment choices")
            let issues = hybrid.sourceIssues
            let temp = hybrid.tempPath
            hybrid.tempPath = root.appendingPathComponent("A.2024.mkv").path
            hybrid.detect(context)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.error == nil && hybrid.sourceIssues == issues,
                       "Metadata reads do not depend on working-directory setup")
            hybrid.tempPath = temp
            hybrid.detect(context); hybrid.cancel(context: context)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.sourceIssues == issues && hybrid.needsDetection && hybrid.tracks == draft,
                       "Cancelling a failed-source retry preserves its failure and draft")
            try fm.moveItem(at: offline, to: source)
            hybrid.detect(context)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.sourceIssues.isEmpty && !hybrid.needsDetection && hybrid.tracks == draft
                       && hybrid.asset?.attachments[0].selected == false && hybrid.donorAsset?.attachments[0].selected == true
                       && hybrid.status == localized("Metadata ready. Configure processing and output."),
                       "Retrying an unchanged source retains order, metadata, selection and attachments")
        }
        for source in [base, donor] {
            let modified = try FileStamp(source).modified
            defer { try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: source.path) }
            try fm.setAttributes([.modificationDate: modified.addingTimeInterval(2)], ofItemAtPath: source.path)
            let stamp = try FileStamp(source)
            hybrid.detect(context)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.tracks.map(\.title) == draft.map(\.title) && hybrid.tracks.map(\.selected) == draft.map(\.selected)
                       && hybrid.asset?.attachments[0].selected == false && hybrid.donorAsset?.attachments[0].selected == true
                       && hybrid.tracks.allSatisfy { $0.source != source || $0.sourceStamp == stamp },
                       "A new date on the same tracks keeps the track draft and attachment choices")
        }
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        draft = hybrid.tracks
        for source in [base, donor] { try fm.moveItem(at: source, to: source.appendingPathExtension("offline")) }
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.sourceIssues.count == 2, "Both input failures are visible")
        for source in [base, donor] {
            try fm.moveItem(at: source.appendingPathExtension("offline"), to: source)
            hybrid.detect(context, source: source)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.sourceIssues[source] == nil, "A per-input Retry recovers that input even while the other source has failed")
            if source == base {
                try expect(hybrid.sourceIssues[donor] != nil && context.analysis.reads[donor]?.status == .failed,
                           "Retrying Base does not retry the failed Donor")
            }
        }
        let inspector = context.inspectorFor(context.tools!, temp: try hybrid.directories.workingDirectory)
        try fm.setAttributes([.posixPermissions: 0o111], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        try expect(inspector.cached(base) != nil && inspector.cached(donor) != nil,
                   "Search-only directory permissions keep source metadata available in cache")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.sourceIssues[base] != nil, "A real read reports the unreadable nearby-subtitle directory")
        hybrid.inherit(context)
        try expect(hybrid.sourceIssues[base] != nil && hybrid.needsDetection && hybrid.tracks == draft,
                   "Valid cached metadata cannot hide a failing nearby-subtitle directory scan")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.sourceIssues.isEmpty && !hybrid.needsDetection && hybrid.tracks == draft,
                   "Successful cache and subtitle checks resolve the source error without rereading the movie")

        // Replacing Tools also replaces its in-memory metadata cache.
        let tools = try Tools(configuration: context.configuration)
        context.tools = tools
        try expect(Inspector(tools: tools, temp: root).cached(base) == nil, "The replacement tool cache starts empty")
        let added = directory.appendingPathComponent("Base.eng.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nNew nearby subtitle\n\n".write(to: added, atomically: true, encoding: .utf8)
        context.session.setDonor(nil)
        hybrid.synchronizeSources(context)
        let baseDraft = draft.filter { $0.source == base || $0.source == base.deletingPathExtension().appendingPathExtension("srt") }
        try expect(hybrid.donor == nil && hybrid.donorAsset == nil, "Cache-miss synchronization removes the Donor")
        try expect(hybrid.tracks.filter { $0.source != added } == baseDraft, "Cache-miss synchronization retains the Base track draft")
        try expect(hybrid.asset?.attachments[0].selected == false, "Cache-miss synchronization retains attachment choices")
        try expect(hybrid.tracks.contains { $0.source == added }, "Cache-miss synchronization discovers new nearby subtitles")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.tracks.filter { $0.source != added } == baseDraft && hybrid.asset?.attachments[0].selected == false,
                   "A fresh metadata read after synchronization preserves the retained Base draft")
        hybrid.setOperation(.base)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: base.path)
        await hybrid.refresh(context: context, queue: JobQueue())
        try expect(hybrid.sourceIssues[base]?.contains("Retry") == true && !hybrid.analyzing && !hybrid.canRun(context: context),
                   "A Base changed on disk offers Retry instead of starting a preview")
        hybrid.detect(context, source: base)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.sourceIssues.isEmpty && !hybrid.needsDetection, "Retry reads the changed Base")
        print("✓ Hybrid read failures and cache misses preserve unchanged-source drafts.")
    }
}
