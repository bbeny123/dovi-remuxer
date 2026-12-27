import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkUnifiedRemux(model: RemuxModel, queue: JobQueue, root: URL, a: URL, b: URL, c: URL,
                                            srt: URL, hevc: URL, hevc2: URL, one: URL, many: URL, only: URL,
                                            window: NSWindow, navigation: CheckNavigation) async throws {
        let journey = RemuxJourney(model: model, queue: queue, root: root, a: a, b: b, c: c, srt: srt, hevc: hevc, hevc2: hevc2,
                                   one: one, many: many, only: only, window: window, navigation: navigation)
        try await journey.reads()
        try await journey.editing()
        try await journey.rules()
        try await journey.resets()
        try await journey.drops()
        try await journey.runs()
        print("PASS: unified Remux cards, independent overrides, scoped/bulk rule resets, targeted drops, metadata reuse, folder scans, collisions and real single/multiple queue output")
    }
}

/// One session of the whole Remux workspace. Each step continues with the sources and rules left by the previous one.
@MainActor private struct RemuxJourney {
    typealias Checks = DoviRemuxerAppChecks
    let model: RemuxModel, queue: JobQueue, root: URL
    let a: URL, b: URL, c: URL, srt: URL, hevc: URL, hevc2: URL
    let one: URL, many: URL, only: URL
    let window: NSWindow, navigation: CheckNavigation
    var draft: RemuxWorkspace { model.remux }

    /// A source is read once and keeps its draft while the list changes.
    func reads() async throws {
        try Checks.expect(model.dropInputs([a]), "Initial drop accepted")
        try Checks.expect(!model.dropInputs([b]), "Concurrent discovery is rejected")
        try await Checks.waitUntil { !model.busy }
        try Checks.expect(draft.items.count == 1 && draft.items[0].asset?.url == a && draft.items[0].expanded && model.error == nil,
                   "One input opens its full editor")
        model.session.add([b])
        model.synchronizeRemuxInputs()
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        try Checks.expect(model.canRun, "A selected unread source can be analysed during Run")
        draft.items[1].selected = false
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        try Checks.expect(model.canRun, "An unchecked pending source does not block ready sources")
        model.session.add([c])
        model.synchronizeRemuxInputs()
        draft.items[0].expanded = false
        model.inheritRemuxInputs()
        try await Checks.waitUntil { !model.busy }
        model.inheritRemuxInputs()
        try await Checks.waitUntil { !model.busy && draft.items.allSatisfy { $0.status == .ready } }
        try Checks.expect(!draft.items[1].selected && draft.items[2].asset != nil,
                   "Shared analysis reads unchecked inputs without changing inclusion")
        let afterAnalysis = Checks.commandCount(model)
        try await Checks.pressControl("Details: \(b.lastPathComponent)", in: window)
        try Checks.expect(draft.items[1].expanded, "An unchecked source can open its ready editor")
        try await Checks.pressControl("Details: \(b.lastPathComponent)", in: window)
        try await Checks.pressControl("Details: \(b.lastPathComponent)", in: window)
        try Checks.expect(!model.busy && Checks.commandCount(model) == afterAnalysis,
                   "Reopening a detected source preserves its draft without another metadata read")
        draft.items[2].selected = false
        model.inheritRemuxInputs()
        try Checks.expect(!model.busy, "Changing inclusion does not repeat completed metadata")
        draft.items[2].selected = true
        model.session.remove([b, c])
        model.synchronizeRemuxInputs()
        draft.items[0].expanded = true
    }

    /// Editing tracks in a card.
    func editing() async throws {
        func languageFields(_ value: Any) -> [NSObject] {
            guard let node = value as? NSObject else { return [] }
            let matches = Checks.controlAttribute(node, "accessibilityRole") as? String == NSAccessibility.Role.textField.rawValue
                && Checks.controlAttribute(node, "accessibilityPlaceholderValue") as? String == "eng"
            return (matches ? [node] : []) + (Checks.controlAttribute(node, "accessibilityChildren") as? [Any] ?? []).flatMap(languageFields)
        }
        try await Checks.waitUntil {
            Checks.controlElement(window.contentView!, title: "Details: " + b.lastPathComponent) == nil
                && Checks.controlElement(window.contentView!, title: "Details: " + c.lastPathComponent) == nil
                && !languageFields(window.contentView!).isEmpty
        }
        guard let audio = draft.items[0].tracks.first(where: { $0.kind == .audio && $0.language == "eng" }) else {
            throw DoviRemuxerError("Missing English audio track")
        }
        func focusLanguage() async throws -> NSTextView {
            window.makeKeyAndOrderFront(nil)
            try await Checks.waitUntil { window.isKeyWindow && !model.busy }
            window.makeFirstResponder(nil)
            let host = window.contentView!
            host.layoutSubtreeIfNeeded()
            guard let current = draft.items[0].tracks.first(where: { $0.id == audio.id }),
                  let toggle = Checks.controlElement(host, title: "Keep \(current.displayName), track \(current.index)", role: .checkBox) else {
                throw DoviRemuxerError("Missing English audio checkbox")
            }
            let audioY = Checks.controlFrame(toggle).midY
            guard let field = languageFields(host).min(by: {
                abs(Checks.controlFrame($0).midY - audioY) < abs(Checks.controlFrame($1).midY - audioY)
            }) else { throw DoviRemuxerError("Missing audio language field") }
            let frame = Checks.controlFrame(field)
            Checks.click(window, at: window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY)), throughApplication: true)
            try await Checks.waitUntil { window.firstResponder is NSTextView }
            return window.firstResponder as! NSTextView
        }
        let editor = try await focusLanguage()
        try Checks.expect(editor.string.isEmpty, "Detected language is an empty field's placeholder")
        editor.insertText("pl", replacementRange: editor.selectedRange()); editor.insertNewline(nil)
        try await Checks.waitUntil { draft.items[0].tracks.contains { $0.kind == .audio && $0.language == "eng" && $0.languageOverride == "pl" } }
        let resetEditor = try await focusLanguage()
        resetEditor.selectAll(nil); resetEditor.deleteBackward(nil); resetEditor.insertNewline(nil)
        try await Checks.waitUntil { draft.items[0].tracks.allSatisfy { $0.languageOverride.isEmpty } }
        try Checks.expect(queue.jobs.isEmpty, "Editing a language must not start a remux")
        let title = "Select video " + a.lastPathComponent
        window.makeKeyAndOrderFront(nil)
        try await Checks.waitUntil { Checks.controlElement(window.contentView!, title: title) != nil }
        try await Checks.snapshot(window, name: "remux-video-checkbox")
        guard let video = Checks.controlElement(window.contentView!, title: title) else { throw DoviRemuxerError("Missing video checkbox") }
        try Checks.expect(Checks.controlAttribute(video, "accessibilityRole") as? String == NSAccessibility.Role.checkBox.rawValue,
                   "Video uses the same native checkbox style as other tracks")
        try await Checks.pressControl(title, in: window)
        try await Checks.waitUntil { Checks.controlAttribute(video, "accessibilityValue") as? Int == 1 }
        try Checks.expect(draft.items[0].tracks.filter { $0.kind == .video && $0.selected }.count == 1,
                   "Clicking the active video preserves exactly one selected track")
    }

    /// Shared rules, sidecars and overrides of single sources.
    func rules() async throws {
        try Checks.expect(model.session.inputs == [a], "Editing a source preserves the shared input list")
        try Checks.expect(!model.logs.contains { $0.level == .command && $0.tool == "mkvmerge" }, "Adding a Remux source does not identify MKV tracks before commands are needed")
        let discovered = root.appendingPathComponent("A.eng.srt")
        try "1\n00:00:00,000 --> 00:00:00,400\nNew subtitle\n".write(to: discovered, atomically: true, encoding: .utf8)
        let metadataCommands = Checks.commandCount(model)
        try await Checks.drop(model, [a])
        try Checks.expect(draft.items[0].tracks.contains { $0.source == discovered } && Checks.commandCount(model) == metadataCommands, "Refresh discovers new sidecars without rereading video metadata")
        try FileManager.default.removeItem(at: discovered)
        try await Checks.drop(model, [a])
        try Checks.expect(!draft.items[0].tracks.contains { $0.source == discovered }, "Refresh removes missing auto-discovered sidecars")
        let first = try draft.items[0].request(rules: draft.rules)
        try Checks.expect(first.chosen.filter { $0.kind == .audio }.count == 1 && first.chosen.filter { $0.kind == .video }.count == 1, "Shared defaults select first audio and exactly one video")
        let savedAudioLanguages = draft.audioLanguages
        try await Checks.pressControl("All languages: Additional audio languages", in: window)
        try await Checks.waitUntil { draft.audioAllLanguages }
        try Checks.expect(try draft.items[0].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.count == first.tracks.filter { $0.kind == .audio }.count,
                   "All audio includes every source audio track")
        try await Checks.waitUntil {
            guard let field = Checks.controlElement(window.contentView!, title: "Additional audio languages") else { return false }
            return Checks.controlAttribute(field, "isAccessibilityEnabled") as? Bool == false
        }
        try await Checks.pressControl("All languages: Additional audio languages", in: window)
        try await Checks.waitUntil { !draft.audioAllLanguages }
        try Checks.expect(draft.audioLanguages == savedAudioLanguages && (try draft.items[0].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.count) == 1,
                   "Turning All off restores the preserved language filter")
        let audio = first.tracks.filter { $0.kind == .audio }
        var edited = audio[0]; edited.selected = false; edited.title = "Manual audio"; edited.isDefault = true
        draft.items[0].updateTrack(edited, rules: draft.rules)
        draft.items[0].move(audio[1].id, by: -1)
        draft.items[0].filename = "Manual filename"; draft.items[0].title = "Manual title"
        draft.items[0].selectAttachment(draft.items[0].asset!.attachments[0].id, selected: false, rules: draft.rules)
        draft.items[0].keepChapters = false; draft.items[0].customRules.insert(.chapters)
        try await Checks.drop(model, [only, b, c])
        try Checks.expect(draft.items.count == 4 && draft.items.first { $0.url == a }!.expanded && draft.items.filter { $0.url != a }.allSatisfy { !$0.expanded }, "Adding multiple inputs preserves the open editor and collapses new cards")
        let ai = draft.items.firstIndex { $0.url == a }!, oi = draft.items.firstIndex { $0.url == only }!
        try await Checks.pressControl("Sources · 4/4", in: window)
        try await Checks.waitUntil { draft.items.allSatisfy { !$0.selected } }
        try await Checks.pressControl("Sources · 0/4", in: window)
        try await Checks.waitUntil { draft.items.allSatisfy(\.selected) }
        draft.items[ai].selected = false
        try await Checks.pressControl("Sources · 3/4", in: window)
        try await Checks.waitUntil { draft.items.allSatisfy(\.selected) }
        var ordered = draft.items[oi]
        ordered.move(ordered.tracks.first { $0.kind == .audio && $0.language == "pol" }!.id, by: -1)
        try Checks.expect(try ordered.request(rules: draft.rules).chosen.first { $0.kind == .audio }?.language == "eng", "Reordering tracks preserves the source's default audio choice")
        draft.audioLanguages = "pol"
        let custom = try draft.items[ai].request(rules: draft.rules), automatic = try draft.items[oi].request(rules: draft.rules)
        try Checks.expect(custom.chosen.filter { $0.kind == .audio }.isEmpty && automatic.chosen.filter { $0.kind == .audio }.count == 2,
                   "Changing shared languages preserves manual audio selection and updates automatic sources")
        try Checks.expect(custom.tracks.filter { $0.kind == .audio }.map(\.id) == audio.reversed().map(\.id), "Manual track order survives rule changes")
        draft.audioAllLanguages = true; draft.srtAllLanguages = true; draft.pgsAllLanguages = true
        var excludedTracks = draft.items[oi]
        excludedTracks.customRules.formUnion([.audio, .subtitles])
        for i in excludedTracks.tracks.indices where excludedTracks.tracks[i].kind != .video { excludedTracks.tracks[i].selected = false }
        try Checks.expect(try excludedTracks.request(rules: draft.rules).chosen.allSatisfy { $0.kind == .video },
                   "All language rules preserve per-source audio and subtitle exclusions")
        try Checks.expect(try draft.items[ai].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.isEmpty,
                   "All preserves a manual source's audio choices")
        draft.audioAllLanguages = false; draft.srtAllLanguages = false; draft.pgsAllLanguages = false
        try await Checks.drop(model, [srt], onto: a)
        try await Checks.drop(model, [hevc], onto: a)
        try await Checks.drop(model, [hevc2], onto: a)
        try await Checks.drop(model, [hevc2], onto: a)
        try Checks.expect(draft.items[ai].tracks.filter { $0.kind == .video }.count == 3 && draft.items[ai].tracks.filter { $0.kind == .video && $0.selected }.map(\.source) == [hevc2], "Targeted HEVC is deduplicated and replaces only the active video")
        try Checks.expect(!draft.items[oi].tracks.contains { $0.source == srt || $0.source == hevc }, "Auxiliary drops never leak into another source")
        let before = draft.items[ai].tracks
        try await Checks.drop(model, [hevc], success: false)
        try await Checks.drop(model, [hevc, hevc2], onto: a, success: false)
        try await Checks.drop(model, [a, b, srt], success: false)
        try Checks.expect(draft.items[ai].tracks == before, "Ambiguous or invalid additions preserve drafts")
        draft.items[ai].selected = false
        let applyAudio = "Apply Audio to all sources"
        try await Checks.pressControl(applyAudio, in: window, role: .button)
        try await Checks.waitUntil { !draft.items[ai].customRules.contains(.audio) }
        try await Checks.waitUntil { Checks.controlElement(window.contentView!, title: applyAudio, role: .button) == nil }
        let reset = try draft.items[ai].request(rules: draft.rules)
        try Checks.expect(reset.chosen.filter { $0.kind == .audio }.count == 2 && !draft.items[ai].customRules.contains(.audio), "Apply audio to all resets unchecked sources too")
        try Checks.expect(reset.tracks.first { $0.id == audio[0].id }?.title == "Manual audio" && reset.tracks.first { $0.id == audio[0].id }?.isDefault == true && reset.options.title == "Manual title" && reset.options.filename == "Manual filename",
                   "Bulk rules preserve names, flags and metadata")
        try Checks.expect(!reset.options.keepChapters && !reset.asset.attachments.contains(where: \.selected) && reset.chosen.contains { $0.source == hevc2 }, "Bulk audio preserves chapter, attachment and video choices")
        draft.items[ai].format = .mkv; draft.items[ai].customRules.insert(.container); draft.format = .mp4
        try Checks.expect(try draft.items[ai].request(rules: draft.rules).options.format == .mkv && draft.items[oi].request(rules: draft.rules).options.format == .mp4, "Container overrides inherit independently")
        draft.applyToAll(.container)
        try Checks.expect(try draft.items[ai].request(rules: draft.rules).options.format == .mp4, "Bulk container restores inheritance")
        draft.format = .mkv
        draft.applyToAll(.chapters); draft.applyToAll(.attachments)
        try Checks.expect(try draft.items[ai].request(rules: draft.rules).options.keepChapters && draft.items[ai].request(rules: draft.rules).asset.attachments.allSatisfy(\.selected), "Chapter and attachment actions restore their own defaults")
        var subtitle = try draft.items[ai].request(rules: draft.rules).tracks.first { $0.source == srt }!
        subtitle.selected = false; subtitle.forced = true
        draft.items[ai].updateTrack(subtitle, rules: draft.rules)
        draft.srtLanguages = "eng"; draft.autoSubtitles = false
        try Checks.expect(try !draft.items[ai].request(rules: draft.rules).chosen.contains { $0.source == srt }, "Manual subtitle exclusion survives shared changes")
        draft.applyToAll(.subtitles)
        try Checks.expect(try draft.items[ai].request(rules: draft.rules).chosen.contains { $0.source == srt && $0.forced }, "Applying subtitle rules keeps manually added SRT and its flags")
    }

    /// Restoring the shared rules of one source, then navigation and naming conflicts.
    func resets() async throws {
        let ai = draft.items.firstIndex { $0.url == a }!, oi = draft.items.firstIndex { $0.url == only }!
        let beforeReset = draft.items[ai], otherBeforeReset = draft.items[oi]
        draft.items[ai].expanded = false
        draft.items[ai].format = .mp4; draft.items[ai].keepChapters = false
        draft.items[ai].customRules.formUnion([.container, .chapters])
        draft.items[oi].customRules.insert(.chapters)
        try await Checks.pressControl("Use rules for " + a.lastPathComponent, in: window)
        try await Checks.waitUntil { draft.items[ai].customRules.isEmpty }
        let inherited = try draft.items[ai].request(rules: draft.rules)
        try Checks.expect(inherited.options.format == .mkv && inherited.options.keepChapters && !draft.items[ai].expanded,
                   "The collapsed source header restores all shared rules without opening its editor")
        try Checks.expect(inherited.options.title == "Manual title" && inherited.options.filename == "Manual filename"
                   && draft.items[ai].tracks == beforeReset.tracks && draft.items[ai].manualSubtitles == beforeReset.manualSubtitles
                   && inherited.chosen.contains { $0.source == hevc2 } && inherited.chosen.contains { $0.source == srt && $0.forced },
                   "Restoring shared rules preserves names, track metadata, added files and the selected video")
        try Checks.expect(draft.items[oi].customRules.contains(.chapters), "A source-wide reset leaves other sources unchanged")
        try await Checks.waitUntil { Checks.controlElement(window.contentView!, title: "Use rules for " + a.lastPathComponent) == nil }
        try await Checks.pressControl("Details: " + a.lastPathComponent, in: window)
        let sectionLabel = "Use rules: Container · " + a.lastPathComponent
        try await Checks.waitUntil {
            draft.items[ai].expanded && Checks.controlElement(window.contentView!, title: sectionLabel, role: .button) == nil
        }
        draft.items[ai] = beforeReset; draft.items[oi] = otherBeforeReset
        let commands = Checks.commandCount(model)
        try await Checks.drop(model, [a])
        try Checks.expect(Checks.commandCount(model) == commands && draft.items.count == 4, "Repeated additions reuse metadata without duplicate sources or tool reads")
        let saved = draft.items[ai].tracks
        try await Checks.select(.export, window: window, navigation: navigation)
        try await Checks.select(.settings, window: window, navigation: navigation)
        try await Checks.select(.remux, window: window, navigation: navigation)
        try Checks.expect(draft.items[ai].tracks == saved && draft.items[ai].filename == "Manual filename", "Navigation preserves full per-source drafts")
        draft.items[ai].selected = true
        draft.createSubfolder = false
        draft.items[oi].filename = draft.items[ai].filename
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        try Checks.expect((try? draft.previews[a]?.get()) == nil && (try? draft.previews[only]?.get()) == nil, "Renamed output collisions flag both sources")
        try Checks.expect(!model.canRun, "A selected naming conflict blocks the complete submission")
        if case .failure(let conflict) = draft.previews[a] { try Checks.expect(conflict is RemuxConflict, "Naming conflicts remain identifiable without parsing translated messages") }
        else { throw DoviRemuxerError("Missing naming conflict") }
        try await Checks.snapshot(window, name: "remux-collision-badges")
        draft.items[oi].filename = "Only"
        try await Checks.snapshot(window, name: "unified-remux-multiple")
    }

    /// Folder scans, repeated, combined, invalid and cancelled drops.
    func drops() async throws {
        draft.clear(); model.session.recursive = false
        try await Checks.drop(model, [one])
        try Checks.expect(draft.items.map(\.url) == [only] && draft.items[0].expanded, "A shallow folder with one input opens its editor")
        draft.remove(only)
        try await Checks.drop(model, [one])
        try Checks.expect(draft.items.map(\.url) == [only], "Dropping a folder again restores its removed source")
        draft.clear()
        try await Checks.drop(model, [b])
        try await Checks.drop(model, [a])
        try Checks.expect(draft.items.map(\.url) == [b, a] && draft.items[0].expanded && !draft.items[1].expanded, "New sources append without reordering or collapsing existing cards")
        draft.clear()
        try await Checks.drop(model, [many])
        try Checks.expect(draft.items.count == 2 && draft.items.allSatisfy { !$0.expanded }, "A fresh multi-input folder starts with collapsed cards")
        draft.clear()
        try await Checks.drop(model, [a, srt, hevc])
        try Checks.expect(draft.items.count == 1 && draft.items[0].tracks.contains { $0.source == srt } && draft.items[0].tracks.contains { $0.source == hevc && $0.selected }, "Combined source and auxiliary drop prepares one full draft")
        let savedTracks = draft.items[0].tracks
        try await Checks.drop(model, [root.appendingPathComponent("invalid.txt")], success: false)
        try await Checks.drop(model, [root.appendingPathComponent("missing.mkv")], success: false)
        try Checks.expect(draft.items[0].tracks == savedTracks, "Invalid discovery preserves source edits")
        try Checks.expect(model.dropInputs([many]), "Cancellable scan accepted")
        model.cancel(); try await Checks.waitUntil { !model.busy }
        try Checks.expect(draft.items.count == 1 && draft.items[0].tracks == savedTracks && model.error == nil, "Cancelled discovery preserves drafts")
    }

    /// Existing outputs, resuming and batches.
    func runs() async throws {
        draft.outputPath = root.appendingPathComponent("unified-single-output").path
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        let plan = try draft.previews[a]!.get()
        try FileManager.default.createDirectory(at: plan.output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = Data("Unowned output".utf8)
        try sentinel.write(to: plan.output)
        do { _ = try await model.prepareSubmissions(); throw NSError(domain: "Unowned output was accepted", code: 1) }
        catch is DoviRemuxerError { }
        try Checks.expect(try Data(contentsOf: plan.output) == sentinel, "Fresh preflight preserves a conflict that appeared after a valid preview")
        await draft.refreshPreviews()
        try await Checks.waitUntil { if case .failure(let error) = draft.previews[a] { return error is RemuxConflict }; return false }
        try Checks.expect(!model.canRun, "An existing unowned output disables Run")
        try FileManager.default.removeItem(at: plan.output)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
        try await Checks.waitUntil { model.canRun }
        try await Checks.pressControl("Run / resume", in: window)
        try await Checks.waitUntil { queue.jobs.count == 1 && !queue.hasWork }
        try Checks.expect(queue.jobs.last?.status == .done && FileManager.default.fileExists(atPath: plan.output.path) && plan.subtitles.allSatisfy { FileManager.default.fileExists(atPath: $0.destination.path) }, "Unified one-source job remuxes HEVC and copies SRT: \(queue.jobs.last?.error ?? model.error ?? model.status)")
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        try Checks.expect(model.canRun && (try? draft.previews[a]?.get()) != nil, "Our verified published output remains resumable")
        try await Checks.snapshot(window, name: "unified-remux-single")
        try await Checks.drop(model, [b, c])
        try await Checks.drop(model, [srt], onto: b)
        let bi = draft.items.firstIndex { $0.url == b }!
        draft.items[bi].format = .mp4; draft.items[bi].customRules.insert(.container)
        draft.outputPath = root.appendingPathComponent("unified-many-output").path
        draft.items[bi].asset = nil; draft.items[bi].stamp = nil; draft.items[bi].status = .pending
        await draft.refreshPreviews()
        try await Checks.waitUntil { draft.currentPlanning != nil }
        try Checks.expect(model.canRun, "A selected unread source can be analysed during batch submission")
        let start = queue.jobs.count
        try await Checks.pressControl("Run / resume", in: window)
        try await Checks.waitUntil { queue.jobs.count > start }
        try await Checks.waitUntil { !queue.hasWork }
        try Checks.expect(queue.jobs.count == start + 3, "Every selected source is enqueued: \(queue.jobs.count - start) jobs, \(draft.items.count) sources; \(model.error ?? model.status)")
        let completed = Array(queue.jobs[start...]), batchID = completed.first?.batchID
        try Checks.expect(batchID != nil && completed.allSatisfy { $0.status == .done && $0.batchID == batchID }, "Every selected source becomes an independent successful job: \(completed.map { $0.error ?? $0.status.rawValue })")
        try Checks.expect(completed.compactMap { $0.value?.format } == [.mkv, .mp4, .mkv], "One queue preserves different per-source containers, including MP4 with mov_text and copied SRT")
        draft.keepChapters.toggle(); draft.items[0].title = "Changed after enqueue"
        try Checks.expect(completed.allSatisfy { $0.value?.request.options.keepChapters == true } && completed.first?.value?.request.options.title != "Changed after enqueue", "Queue snapshots do not follow later rule or card edits")
        model.status = "Jobs added to queue"
        try await Checks.pressControl("Clear sources", in: window)
        try await Checks.waitUntil { Checks.controlElement(window.contentView!, title: "Add a video to prepare a remux") != nil }
        try await Checks.select(.export, window: window, navigation: navigation)
        try await Checks.select(.remux, window: window, navigation: navigation)
        try Checks.expect(draft.items.isEmpty && model.status == "Add a video to prepare a remux",
                   "Clearing stays empty after navigation and resets the footer despite session history")
    }
}
