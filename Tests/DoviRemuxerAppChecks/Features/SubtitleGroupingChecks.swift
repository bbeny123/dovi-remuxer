import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleGrouping(context: RemuxModel, root: URL) async throws {
        let files = (0..<4).map { root.appendingPathComponent("Grouping-\($0).srt") }
        for file in files {
            try "1\n00:00:01,000 --> 00:00:02,000\nOriginal dialogue\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let model = SubtitleModel()
        try expect(model.acceptDrop(files, session: context.session), "Grouping accepts four real SRT sources")
        try await waitUntil { !model.anyLoading && model.sources.dropFirst().allSatisfy { $0.groupMatch?.sameText == true } }
        let sources = model.sources
        let groupBeforeEdit = sources[0].group
        model.setShift("1000", for: sources[0]); sources[0].fps = "25"
        try expect(sources.dropFirst().allSatisfy { $0.groupMatch?.sameText == true }, "Timing changes preserve text-only grouping comparisons")

        sources[0].setText("Changed before cancellation", cueID: sources[0].cues[0].id)
        try expect(model.isGrouping, "A text edit schedules a subtitle grouping update")
        model.cancel()
        try expect(!model.isGrouping && !model.busy, "Cancelling subtitle work also stops a pending grouping update")
        try await Task.sleep(for: .milliseconds(300))
        try expect(sources[0].cues[0].text == "Changed before cancellation"
                   && sources.dropFirst().allSatisfy { $0.group == groupBeforeEdit && $0.groupMatch == nil },
                   "Cancelled grouping retains the text and group without showing obsolete similarities")
        sources[0].setText("Completely different text", cueID: sources[0].cues[0].id)
        try await waitUntil { sources.dropFirst().allSatisfy { $0.groupMatch?.percentage == 0 } }
        try expect(sources.allSatisfy { $0.group == groupBeforeEdit }, "Editing updates similarity without moving any source")

        model.setGroup(3, source: sources[1])
        try await waitUntil { sources[1].group == 3 && sources[1].groupMatch == nil }
        let extra = root.appendingPathComponent("Grouping-extra.srt")
        try FileManager.default.copyItem(at: files[1], to: extra)
        try expect(model.acceptDrop([extra], session: context.session), "Adding another subtitle groups it with a matching representative")
        try await waitUntil { model.sources.last?.group == 3 && model.sources.last?.groupMatch?.sameText == true }
        try expect(sources[2].group == groupBeforeEdit && sources[3].group == groupBeforeEdit,
                   "A newly imported match joins an existing group without rearranging files")

        model.remove(sources[0])
        try await waitUntil { sources[3].groupMatch?.reference == sources[2].url && sources[3].groupMatch?.sameText == true }
        try expect(sources[2].groupMatch == nil && sources[2].group == groupBeforeEdit && sources[3].group == groupBeforeEdit,
                   "Removing a representative promotes a remaining source in the same group")

        let many = SubtitleModel()
        let distinct = (0...27).map { root.appendingPathComponent("Alphabet groups \($0).srt") }
        for (index, file) in distinct.enumerated() {
            let dialogue = index == 27 ? 0 : index
            try "1\n00:00:01,000 --> 00:00:02,000\nDialogue version \(dialogue)\n".write(to: file, atomically: true, encoding: .utf8)
        }
        try expect(many.acceptDrop(distinct, session: context.session), "Alphabet grouping accepts the full list")
        try await waitUntil { !many.anyLoading && many.existingGroups.count == 26 && many.sources[27].groupMatch?.sameText == true }
        let representative = many.sources[0], overflow = many.sources[26]
        try expect(many.existingGroups.map(SubtitleModel.groupName) == (65...90).map { String(UnicodeScalar($0)!) }
                   && overflow.group == nil && many.sources[27].group == representative.group,
                   "Distinct sources past Z stay ungrouped while matches still join their group")

        many.setGroup(26, source: overflow)
        try expect(overflow.group == nil, "Manual assignment cannot exceed Z")
        guard let group = representative.group else { throw DoviRemuxerError("Missing source group") }
        let previousGroups = many.sources.map(\.group)
        many.setGroup(group, source: overflow)
        try await waitUntil { overflow.groupMatch != nil }
        try expect(overflow.groupMatch?.reference == representative.url && overflow.groupMatch?.percentage == 0
                   && many.sources.enumerated().allSatisfy { $0.offset == 26 || $0.element.group == previousGroups[$0.offset] },
                   "Moving a different file into an existing group compares with the established representative and preserves other groups")
    }
}
