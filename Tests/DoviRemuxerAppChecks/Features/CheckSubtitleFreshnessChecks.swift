import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleFreshness(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        context.configuration.check.disabled = CheckRule.allCases.filter { ![.externalSubtitles, .subtitleSyntax].contains($0) }
        let directory = root.appendingPathComponent("check-subtitle-freshness")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
        let subtitle = directory.appendingPathComponent("A.pl.srt")
        for file in [a, b] { try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: file) }
        let content = "1\n00:00:01,000 --> 00:00:02,000\nSubtitle\n"
        try content.write(to: subtitle, atomically: true, encoding: .utf8)
        let check = CheckModel()
        check.perform([a, b], context: context)
        try await waitUntil { !check.busy }
        guard case .report(let report) = check.outcomes[a] else { throw DoviRemuxerError("Missing subtitle check report") }
        try expect(report.externalSubtitles?.compactMap(\.stamp) == [FileStamp(subtitle)] && check.outcomes[b] != nil, "Check captures the external SRT files it actually read")

        check.selected = b
        guard case .report(let other) = check.outcomes[b] else { throw DoviRemuxerError("Missing second check report") }
        let commands = context.logs.filter { $0.level == .command }.map(\.message)
        let added = directory.appendingPathComponent("A.en.srt")
        try "Not SRT\n".write(to: added, atomically: true, encoding: .utf8)
        check.refreshSubtitles(a, context: context)
        try await waitUntil { !check.busy }
        guard case .report(let refreshed) = check.outcomes[a], case .report(let untouched) = check.outcomes[b] else {
            throw DoviRemuxerError("Subtitle refresh lost a Check report")
        }
        try expect(refreshed.findings.contains { $0.rule == .subtitleSyntax && $0.status == .error && $0.file == added }
                   && untouched.checkedAt == other.checkedAt && check.selected == b,
                   "Manual subtitle refresh updates only the requested source and preserves selection")
        try expect(context.logs.filter { $0.level == .command }.map(\.message) == commands,
                   "Manual subtitle refresh runs no ffprobe, MediaInfo or dovi_tool commands")
        try fm.removeItem(at: added)

        try (content + "\n").write(to: subtitle, atomically: true, encoding: .utf8)
        check.refresh([a, b], context: context, automatic: false)
        try await waitUntil { check.outcomes[a] == nil }
        try expect(check.outcomes[b] != nil && !check.busy, "An edited SRT invalidates only its source without starting work")

        for action in ["rename", "add", "remove"] {
            check.perform([a], context: context)
            try await waitUntil { !check.busy }
            try expect(check.outcomes[a] != nil, "The current subtitle state can be checked again")
            switch action {
            case "rename": try fm.moveItem(at: subtitle, to: directory.appendingPathComponent("A.en.srt"))
            case "add": try content.write(to: subtitle, atomically: true, encoding: .utf8)
            default: try fm.removeItem(at: subtitle)
            }
            check.refresh([a, b], context: context, automatic: false)
            try await waitUntil { check.outcomes[a] == nil }
            try expect(check.outcomes[b] != nil && !check.busy, "SRT membership changes invalidate the matching report only")
        }
        try Data().write(to: directory.appendingPathComponent("unrelated.txt"))
        check.selected = a
        check.refresh([a, b], context: context)
        try await waitUntil { !check.busy && check.outcomes[a] != nil && check.outcomes[b] != nil }
        try expect(check.outcomes.count == 2, "Selecting an invalidated source automatically checks its current subtitles")

        let unreadable = directory.appendingPathComponent("A.en.srt")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path) }
        check.perform([a], context: context)
        try await waitUntil { !check.busy }
        guard case .failure(let failure) = check.outcomes[a] else { throw DoviRemuxerError("Unreadable SRT should fail Check") }
        try expect(failure.externalSubtitles?.first?.readable == false, "A subtitle read failure retains its input dependencies")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        check.refresh([a, b], context: context)
        try await waitUntil { if case .report = check.outcomes[a] { return !check.busy }; return false }

        try fm.setAttributes([.posixPermissions: 0o111], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        check.perform([a], context: context)
        try await waitUntil { !check.busy }
        guard case .failure = check.outcomes[a] else { throw DoviRemuxerError("An unlistable subtitle directory should fail Check") }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        check.refresh([a, b], context: context)
        try await waitUntil { if case .report = check.outcomes[a] { return !check.busy }; return false }

        let batchDirectory = directory.appendingPathComponent("during-batch")
        let (gated, gate) = try gatedAuditContext(context, tool: "ffprobe", root: batchDirectory, pauseAt: 2)
        defer { gate.release() }
        let first = batchDirectory.appendingPathComponent("First.mkv"), second = batchDirectory.appendingPathComponent("Second.mkv")
        for file in [first, second] { try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: file) }
        let changing = batchDirectory.appendingPathComponent("First.pl.srt")
        try content.write(to: changing, atomically: true, encoding: .utf8)
        let batch = CheckModel()
        batch.perform([first, second], context: gated)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        try (content + "\n").write(to: changing, atomically: true, encoding: .utf8)
        gate.release()
        try await waitUntil { !batch.busy }
        batch.refresh([first, second], context: gated, automatic: false)
        try await waitUntil { batch.outcomes[first] == nil }
        try expect(batch.outcomes[first] == nil && batch.outcomes[second] != nil,
                   "Refreshing streamed results invalidates an earlier report whose SRT changed while another source was read")
        batch.refresh([first, second], context: gated)
        try await waitUntil { if case .report = batch.outcomes[first] { return !batch.busy }; return false }
    }
}
