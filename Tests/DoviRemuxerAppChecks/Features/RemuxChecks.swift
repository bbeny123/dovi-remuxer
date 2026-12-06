import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkUnifiedRemux(model: RemuxModel, queue: JobQueue, root: URL, a: URL, b: URL, c: URL,
                                            srt: URL, hevc: URL, hevc2: URL, one: URL, nested: URL, many: URL, only: URL,
                                            window: NSWindow, navigation: CheckNavigation, interactive: Bool = true) async throws {
        let draft = model.remux
        func submit() async throws {
            if interactive { try await pressControl("Run / resume", in: window) }
            else {
                try await model.enqueueRemux(queue: queue)
            }
        }
        try expect(model.dropInputs([a]), "Initial drop accepted")
        try expect(!model.dropInputs([b]), "Concurrent discovery is rejected")
        try await waitUntil { !model.busy }
        try expect(draft.items.count == 1 && draft.items[0].asset?.url == a && draft.items[0].expanded && model.error == nil,
                   "One input opens its full editor")
        model.session.add([b])
        model.synchronizeRemuxInputs()
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(model.canRun, "A selected unread source can be analysed during Run")
        draft.items[1].selected = false
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(model.canRun, "An unchecked pending source does not block ready sources")
        model.session.add([c])
        model.synchronizeRemuxInputs()
        draft.items[0].expanded = false
        model.inheritRemuxInputs()
        try await waitUntil { !model.busy }
        model.inheritRemuxInputs()
        try await waitUntil { !model.busy && draft.items.allSatisfy { $0.status == .ready } }
        try expect(!draft.items[1].selected && draft.items[2].asset != nil,
                   "Shared analysis reads unchecked inputs without changing inclusion")
        let afterAnalysis = model.logs.filter { $0.level == .command }.count
        if interactive {
            try await pressControl("Details: \(b.lastPathComponent)", in: window)
            try expect(draft.items[1].expanded, "An unchecked source can open its ready editor")
            try await pressControl("Details: \(b.lastPathComponent)", in: window)
            try await pressControl("Details: \(b.lastPathComponent)", in: window)
        }
        try expect(!model.busy && model.logs.filter { $0.level == .command }.count == afterAnalysis,
                   "Reopening a detected source preserves its draft without another metadata read")
        draft.items[2].selected = false
        model.inheritRemuxInputs()
        try expect(!model.busy, "Changing inclusion does not repeat completed metadata")
        draft.items[2].selected = true
        model.session.remove([b, c])
        model.synchronizeRemuxInputs()
        draft.items[0].expanded = true
        if interactive {
            func languageFields(_ value: Any) -> [NSObject] {
                guard let node = value as? NSObject else { return [] }
                let matches = controlAttribute(node, "accessibilityRole") as? String == NSAccessibility.Role.textField.rawValue
                    && controlAttribute(node, "accessibilityPlaceholderValue") as? String == "eng"
                return (matches ? [node] : []) + (controlAttribute(node, "accessibilityChildren") as? [Any] ?? []).flatMap(languageFields)
            }
            try await waitUntil {
                controlElement(window.contentView!, title: "Details: " + b.lastPathComponent) == nil
                    && controlElement(window.contentView!, title: "Details: " + c.lastPathComponent) == nil
                    && !languageFields(window.contentView!).isEmpty
            }
            guard let audio = draft.items[0].tracks.first(where: { $0.kind == .audio && $0.language == "eng" }) else {
                throw DoviRemuxerError("Missing English audio track")
            }
            func focusLanguage() async throws -> NSTextView {
                NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
                try await waitUntil { NSApp.isActive && window.isKeyWindow && !model.busy }
                window.makeFirstResponder(nil)
                let host = window.contentView!
                host.layoutSubtreeIfNeeded()
                guard let current = draft.items[0].tracks.first(where: { $0.id == audio.id }),
                      let toggle = controlElement(host, title: "Keep \(current.displayName), track \(current.index)", role: .checkBox) else {
                    throw DoviRemuxerError("Missing English audio checkbox")
                }
                let audioY = controlFrame(toggle).midY
                guard let field = languageFields(host).min(by: {
                    abs(controlFrame($0).midY - audioY) < abs(controlFrame($1).midY - audioY)
                }) else { throw DoviRemuxerError("Missing audio language field") }
                let frame = controlFrame(field)
                click(window, at: window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY)), throughApplication: true)
                try await waitUntil { window.firstResponder is NSTextView }
                return window.firstResponder as! NSTextView
            }
            let editor = try await focusLanguage()
            try expect(editor.string.isEmpty, "Detected language is an empty field's placeholder")
            editor.insertText("pl", replacementRange: editor.selectedRange()); editor.insertNewline(nil)
            try await waitUntil { draft.items[0].tracks.contains { $0.kind == .audio && $0.language == "eng" && $0.languageOverride == "pl" } }
            let resetEditor = try await focusLanguage()
            resetEditor.selectAll(nil); resetEditor.deleteBackward(nil); resetEditor.insertNewline(nil)
            try await waitUntil { draft.items[0].tracks.allSatisfy { $0.languageOverride.isEmpty } }
            try expect(queue.jobs.isEmpty, "Editing a language must not start a remux")
            let title = "Select video " + a.lastPathComponent
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            try await waitUntil { controlElement(window.contentView!, title: title) != nil }
            try await snapshot(window, name: "remux-video-checkbox")
            guard let video = controlElement(window.contentView!, title: title) else { throw DoviRemuxerError("Missing video checkbox") }
            try expect(controlAttribute(video, "accessibilityRole") as? String == NSAccessibility.Role.checkBox.rawValue,
                       "Video uses the same native checkbox style as other tracks")
            try await pressControl(title, in: window)
            try await waitUntil { controlAttribute(video, "accessibilityValue") as? Int == 1 }
            try expect(draft.items[0].tracks.filter { $0.kind == .video && $0.selected }.count == 1,
                       "Clicking the active video preserves exactly one selected track")
        }
        try expect(model.session.inputs == [a], "Editing a source preserves the shared input list")
        try expect(!model.logs.contains { $0.level == .command && $0.tool == "mkvmerge" }, "Adding a Remux source does not identify MKV tracks before commands are needed")
        if interactive { try await checkLazyRemuxCommands(model, window: window) }
        if interactive { try await checkWindow(window, navigation: navigation) }
        let discovered = root.appendingPathComponent("A.eng.srt")
        try "1\n00:00:00,000 --> 00:00:00,400\nNew subtitle\n".write(to: discovered, atomically: true, encoding: .utf8)
        let metadataCommands = model.logs.filter { $0.level == .command }.count
        try await drop(model, [a])
        try expect(draft.items[0].tracks.contains { $0.source == discovered } && model.logs.filter { $0.level == .command }.count == metadataCommands, "Refresh discovers new sidecars without rereading video metadata")
        try FileManager.default.removeItem(at: discovered)
        try await drop(model, [a])
        try expect(!draft.items[0].tracks.contains { $0.source == discovered }, "Refresh removes missing auto-discovered sidecars")
        let first = try draft.items[0].request(rules: draft.rules)
        try expect(first.chosen.filter { $0.kind == .audio }.count == 1 && first.chosen.filter { $0.kind == .video }.count == 1, "Shared defaults select first audio and exactly one video")
        let savedAudioLanguages = draft.audioLanguages
        if interactive { try await pressControl("All languages: Additional audio languages", in: window) }
        else { draft.audioAllLanguages = true }
        try await waitUntil { draft.audioAllLanguages }
        try expect(try draft.items[0].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.count == first.tracks.filter { $0.kind == .audio }.count,
                   "All audio includes every source audio track")
        if interactive {
            try await waitUntil {
                guard let field = controlElement(window.contentView!, title: "Additional audio languages") else { return false }
                return controlAttribute(field, "isAccessibilityEnabled") as? Bool == false
            }
            try await pressControl("All languages: Additional audio languages", in: window)
        } else { draft.audioAllLanguages = false }
        try await waitUntil { !draft.audioAllLanguages }
        try expect(draft.audioLanguages == savedAudioLanguages && (try draft.items[0].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.count) == 1,
                   "Turning All off restores the preserved language filter")
        let audio = first.tracks.filter { $0.kind == .audio }
        var edited = audio[0]; edited.selected = false; edited.title = "Manual audio"; edited.isDefault = true
        draft.items[0].updateTrack(edited, rules: draft.rules)
        draft.items[0].move(audio[1].id, by: -1)
        draft.items[0].filename = "Manual filename"; draft.items[0].title = "Manual title"
        draft.items[0].selectAttachment(draft.items[0].asset!.attachments[0].id, selected: false, rules: draft.rules)
        draft.items[0].keepChapters = false; draft.items[0].customRules.insert(.chapters)
        try await drop(model, [only, b, c])
        try expect(draft.items.count == 4 && draft.items.first { $0.url == a }!.expanded && draft.items.filter { $0.url != a }.allSatisfy { !$0.expanded }, "Adding multiple inputs preserves the open editor and collapses new cards")
        let ai = draft.items.firstIndex { $0.url == a }!, oi = draft.items.firstIndex { $0.url == only }!
        if interactive {
            try await pressControl("Sources · 4/4", in: window)
            try await waitUntil { draft.items.allSatisfy { !$0.selected } }
            try await pressControl("Sources · 0/4", in: window)
            try await waitUntil { draft.items.allSatisfy(\.selected) }
            draft.items[ai].selected = false
            try await pressControl("Sources · 3/4", in: window)
            try await waitUntil { draft.items.allSatisfy(\.selected) }
        }
        var ordered = draft.items[oi]
        ordered.move(ordered.tracks.first { $0.kind == .audio && $0.language == "pol" }!.id, by: -1)
        try expect(try ordered.request(rules: draft.rules).chosen.first { $0.kind == .audio }?.language == "eng", "Reordering tracks preserves the source's default audio choice")
        draft.audioLanguages = "pol"
        let custom = try draft.items[ai].request(rules: draft.rules), automatic = try draft.items[oi].request(rules: draft.rules)
        try expect(custom.chosen.filter { $0.kind == .audio }.isEmpty && automatic.chosen.filter { $0.kind == .audio }.count == 2,
                   "Changing shared languages preserves manual audio selection and updates automatic sources")
        try expect(custom.tracks.filter { $0.kind == .audio }.map(\.id) == audio.reversed().map(\.id), "Manual track order survives rule changes")
        draft.audioAllLanguages = true; draft.srtAllLanguages = true; draft.pgsAllLanguages = true
        var excludedTracks = draft.items[oi]
        excludedTracks.customRules.formUnion([.audio, .subtitles])
        for i in excludedTracks.tracks.indices where excludedTracks.tracks[i].kind != .video { excludedTracks.tracks[i].selected = false }
        try expect(try excludedTracks.request(rules: draft.rules).chosen.allSatisfy { $0.kind == .video },
                   "All language rules preserve per-source audio and subtitle exclusions")
        try expect(try draft.items[ai].request(rules: draft.rules).chosen.filter { $0.kind == .audio }.isEmpty,
                   "All preserves a manual source's audio choices")
        draft.audioAllLanguages = false; draft.srtAllLanguages = false; draft.pgsAllLanguages = false
        try await drop(model, [srt], onto: a)
        try await drop(model, [hevc], onto: a)
        try await drop(model, [hevc2], onto: a)
        try await drop(model, [hevc2], onto: a)
        try expect(draft.items[ai].tracks.filter { $0.kind == .video }.count == 3 && draft.items[ai].tracks.filter { $0.kind == .video && $0.selected }.map(\.source) == [hevc2], "Targeted HEVC is deduplicated and replaces only the active video")
        try expect(!draft.items[oi].tracks.contains { $0.source == srt || $0.source == hevc }, "Auxiliary drops never leak into another source")
        let before = draft.items[ai].tracks
        try await drop(model, [hevc], success: false)
        try await drop(model, [hevc, hevc2], onto: a, success: false)
        try await drop(model, [a, b, srt], success: false)
        try expect(draft.items[ai].tracks == before, "Ambiguous or invalid additions preserve drafts")
        draft.items[ai].selected = false
        let applyAudio = "Apply Audio to all sources"
        if interactive { try await pressControl(applyAudio, in: window, role: .button) }
        else { draft.applyToAll(.audio) }
        try await waitUntil { !draft.items[ai].customRules.contains(.audio) }
        if interactive {
            try await waitUntil { controlElement(window.contentView!, title: applyAudio, role: .button) == nil }
        }
        let reset = try draft.items[ai].request(rules: draft.rules)
        try expect(reset.chosen.filter { $0.kind == .audio }.count == 2 && !draft.items[ai].customRules.contains(.audio), "Apply audio to all resets unchecked sources too")
        try expect(reset.tracks.first { $0.id == audio[0].id }?.title == "Manual audio" && reset.tracks.first { $0.id == audio[0].id }?.isDefault == true && reset.options.title == "Manual title" && reset.options.filename == "Manual filename",
                   "Bulk rules preserve names, flags and metadata")
        try expect(!reset.options.keepChapters && !reset.asset.attachments.contains(where: \.selected) && reset.chosen.contains { $0.source == hevc2 }, "Bulk audio preserves chapter, attachment and video choices")
        draft.items[ai].format = .mkv; draft.items[ai].customRules.insert(.container); draft.format = .mp4
        try expect(try draft.items[ai].request(rules: draft.rules).options.format == .mkv && draft.items[oi].request(rules: draft.rules).options.format == .mp4, "Container overrides inherit independently")
        draft.applyToAll(.container)
        try expect(try draft.items[ai].request(rules: draft.rules).options.format == .mp4, "Bulk container restores inheritance")
        draft.format = .mkv
        draft.applyToAll(.chapters); draft.applyToAll(.attachments)
        try expect(try draft.items[ai].request(rules: draft.rules).options.keepChapters && draft.items[ai].request(rules: draft.rules).asset.attachments.allSatisfy(\.selected), "Chapter and attachment actions restore their own defaults")
        var subtitle = try draft.items[ai].request(rules: draft.rules).tracks.first { $0.source == srt }!
        subtitle.selected = false; subtitle.forced = true
        draft.items[ai].updateTrack(subtitle, rules: draft.rules)
        draft.srtLanguages = "eng"; draft.autoSubtitles = false
        try expect(try !draft.items[ai].request(rules: draft.rules).chosen.contains { $0.source == srt }, "Manual subtitle exclusion survives shared changes")
        draft.applyToAll(.subtitles)
        try expect(try draft.items[ai].request(rules: draft.rules).chosen.contains { $0.source == srt && $0.forced }, "Applying subtitle rules keeps manually added SRT and its flags")
        let beforeReset = draft.items[ai], otherBeforeReset = draft.items[oi]
        draft.items[ai].expanded = false
        draft.items[ai].format = .mp4; draft.items[ai].keepChapters = false
        draft.items[ai].customRules.formUnion([.container, .chapters])
        draft.items[oi].customRules.insert(.chapters)
        if interactive { try await pressControl("Use rules for " + a.lastPathComponent, in: window) }
        else { draft.items[ai].customRules.removeAll() }
        try await waitUntil { draft.items[ai].customRules.isEmpty }
        let inherited = try draft.items[ai].request(rules: draft.rules)
        try expect(inherited.options.format == .mkv && inherited.options.keepChapters && !draft.items[ai].expanded,
                   "The collapsed source header restores all shared rules without opening its editor")
        try expect(inherited.options.title == "Manual title" && inherited.options.filename == "Manual filename"
                   && draft.items[ai].tracks == beforeReset.tracks && draft.items[ai].manualSubtitles == beforeReset.manualSubtitles
                   && inherited.chosen.contains { $0.source == hevc2 } && inherited.chosen.contains { $0.source == srt && $0.forced },
                   "Restoring shared rules preserves names, track metadata, added files and the selected video")
        try expect(draft.items[oi].customRules.contains(.chapters), "A source-wide reset leaves other sources unchanged")
        if interactive {
            try await waitUntil { controlElement(window.contentView!, title: "Use rules for " + a.lastPathComponent) == nil }
            try await pressControl("Details: " + a.lastPathComponent, in: window)
            let sectionLabel = "Use rules: Container · " + a.lastPathComponent
            try await waitUntil {
                draft.items[ai].expanded && controlElement(window.contentView!, title: sectionLabel, role: .button) == nil
            }
        }
        draft.items[ai] = beforeReset; draft.items[oi] = otherBeforeReset
        let commands = model.logs.filter { $0.level == .command }.count
        try await drop(model, [a])
        try expect(model.logs.filter { $0.level == .command }.count == commands && draft.items.count == 4, "Repeated additions reuse metadata without duplicate sources or tool reads")
        let saved = draft.items[ai].tracks
        if interactive {
            try await select(.export, window: window, navigation: navigation)
            try await select(.settings, window: window, navigation: navigation)
            try await select(.remux, window: window, navigation: navigation)
        }
        try expect(draft.items[ai].tracks == saved && draft.items[ai].filename == "Manual filename", "Navigation preserves full per-source drafts")
        draft.items[ai].selected = true
        draft.createSubfolder = false
        draft.items[oi].filename = draft.items[ai].filename
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect((try? draft.previews[a]?.get()) == nil && (try? draft.previews[only]?.get()) == nil, "Renamed output collisions flag both sources")
        try expect(!model.canRun, "A selected naming conflict blocks the complete submission")
        if case .failure(let conflict) = draft.previews[a] { try expect(conflict is RemuxConflict, "Naming conflicts remain identifiable without parsing translated messages") }
        else { throw DoviRemuxerError("Missing naming conflict") }
        if interactive { try await snapshot(window, name: "remux-collision-badges") }
        draft.items[oi].filename = "Only"
        if interactive { try await snapshot(window, name: "unified-remux-multiple") }
        draft.clear(); model.session.recursive = false
        try await drop(model, [one])
        try expect(draft.items.map(\.url) == [only] && draft.items[0].expanded, "A shallow folder with one input opens its editor")
        draft.remove(only)
        try await drop(model, draft.roots)
        try expect(draft.items.isEmpty, "Refresh does not resurrect a removed folder item")
        try await drop(model, [only])
        try expect(draft.items.map(\.url) == [only], "Explicitly adding a removed source restores it")
        draft.clear()
        try await drop(model, [nested])
        try expect(model.session.recursive && draft.items.count == 1, "Empty shallow drop automatically enables subfolders and imports the nested video")
        try await waitUntil { !model.busy && draft.items.count == 1 && draft.items[0].asset != nil }
        if interactive { try await pressControl("Subfolders", in: window) }
        else {
            model.session.recursive = false
            try expect(model.dropInputs(draft.roots, searchSubfoldersIfEmpty: false), "Manual shallow scan accepted")
        }
        try await waitUntil { !model.busy && draft.items.isEmpty }
        try expect(draft.items.isEmpty, "Turning off recursive scanning removes nested-only sources")
        draft.clear()
        try await drop(model, [b])
        try await drop(model, [a])
        try expect(draft.items.map(\.url) == [b, a] && draft.items[0].expanded && !draft.items[1].expanded, "New sources append without reordering or collapsing existing cards")
        draft.clear()
        try await drop(model, [many])
        try expect(draft.items.count == 2 && draft.items.allSatisfy { !$0.expanded }, "A fresh multi-input folder starts with collapsed cards")
        for url in draft.items.map(\.url) { draft.remove(url) }
        try await drop(model, [a])
        try expect(draft.items.count == 1 && draft.items[0].expanded, "Excluded folder inputs do not stop a sole new source from opening")
        draft.clear()
        try await drop(model, [a, srt, hevc])
        try expect(draft.items.count == 1 && draft.items[0].tracks.contains { $0.source == srt } && draft.items[0].tracks.contains { $0.source == hevc && $0.selected }, "Combined source and auxiliary drop prepares one full draft")
        let savedTracks = draft.items[0].tracks
        try await drop(model, [root.appendingPathComponent("invalid.txt")], success: false)
        try await drop(model, [root.appendingPathComponent("missing.mkv")], success: false)
        try expect(draft.items[0].tracks == savedTracks, "Invalid discovery preserves source edits")
        try expect(model.dropInputs([many]), "Cancellable scan accepted")
        model.cancel(); try await waitUntil { !model.busy }
        try expect(draft.items.count == 1 && draft.items[0].tracks == savedTracks && model.error == nil, "Cancelled discovery preserves drafts")
        draft.outputPath = root.appendingPathComponent("unified-single-output").path
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        let plan = try draft.previews[a]!.get()
        try FileManager.default.createDirectory(at: plan.output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = Data("Unowned output".utf8)
        try sentinel.write(to: plan.output)
        do { _ = try await model.prepareSubmissions(); throw NSError(domain: "Unowned output was accepted", code: 1) }
        catch is DoviRemuxerError { }
        try expect(try Data(contentsOf: plan.output) == sentinel, "Fresh preflight preserves a conflict that appeared after a valid preview")
        await draft.refreshPreviews()
        try await waitUntil { if case .failure(let error) = draft.previews[a] { return error is RemuxConflict }; return false }
        try expect(!model.canRun, "An existing unowned output disables Run")
        try FileManager.default.removeItem(at: plan.output)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
        if !interactive { await draft.refreshPreviews() }
        try await waitUntil { model.canRun }
        try await submit()
        try await waitUntil { queue.jobs.count == 1 && !queue.hasWork }
        try expect(queue.jobs.last?.status == .done && FileManager.default.fileExists(atPath: plan.output.path) && plan.subtitles.allSatisfy { FileManager.default.fileExists(atPath: $0.destination.path) }, "Unified one-source job remuxes HEVC and copies SRT: \(queue.jobs.last?.error ?? model.error ?? model.status)")
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(model.canRun && (try? draft.previews[a]?.get()) != nil, "Our verified published output remains resumable")
        if interactive { try await snapshot(window, name: "unified-remux-single") }
        try await drop(model, [b, c])
        try await drop(model, [srt], onto: b)
        let bi = draft.items.firstIndex { $0.url == b }!
        draft.items[bi].format = .mp4; draft.items[bi].customRules.insert(.container)
        draft.outputPath = root.appendingPathComponent("unified-many-output").path
        draft.items[bi].asset = nil; draft.items[bi].stamp = nil; draft.items[bi].status = .pending
        await draft.refreshPreviews()
        try await waitUntil { draft.currentPlanning != nil }
        try expect(model.canRun, "A selected unread source can be analysed during batch submission")
        let start = queue.jobs.count
        try await submit()
        try await waitUntil { queue.jobs.count > start }
        try await waitUntil { !queue.hasWork }
        try expect(queue.jobs.count == start + 3, "Every selected source is enqueued: \(queue.jobs.count - start) jobs, \(draft.items.count) sources; \(model.error ?? model.status)")
        let completed = Array(queue.jobs[start...]), batchID = completed.first?.batchID
        try expect(batchID != nil && completed.allSatisfy { $0.status == .done && $0.batchID == batchID }, "Every selected source becomes an independent successful job: \(completed.map { $0.error ?? $0.status.rawValue })")
        try expect(completed.compactMap { $0.value?.format } == [.mkv, .mp4, .mkv], "One queue preserves different per-source containers, including MP4 with mov_text and copied SRT")
        draft.keepChapters.toggle(); draft.items[0].title = "Changed after enqueue"
        try expect(completed.allSatisfy { $0.value?.request.options.keepChapters == true } && completed.first?.value?.request.options.title != "Changed after enqueue", "Queue snapshots do not follow later rule or card edits")
        draft.remove(b)
        try await drop(model, draft.roots)
        try expect(!draft.items.contains { $0.url == b }, "Refresh does not restore an explicitly removed file input")
        if interactive {
            model.status = "Jobs added to queue"
            try await pressControl("Clear sources", in: window)
            try await waitUntil { controlElement(window.contentView!, title: "Add a video to prepare a remux") != nil }
            try await select(.export, window: window, navigation: navigation)
            try await select(.remux, window: window, navigation: navigation)
        } else { draft.clear() }
        try expect(draft.items.isEmpty && model.status == "Add a video to prepare a remux",
                   "Clearing stays empty after navigation and resets the footer despite session history")
        print("PASS: unified Remux cards, independent overrides, scoped/bulk rule resets, targeted drops, metadata reuse, folder scans, collisions and real single/multiple queue output")
    }

    @MainActor private static func checkLazyRemuxCommands(_ model: RemuxModel, window: NSWindow) async throws {
        let host = NSHostingView(rootView: ScrollView { RemuxPreview(model: model, remux: model.remux).padding(16) })
        let preview = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        preview.isReleasedWhenClosed = false; preview.contentView = host
        defer { preview.close(); window.makeKeyAndOrderFront(nil) }
        try await pressControl("Commands", in: preview)
        let title = model.remux.items[0].url.lastPathComponent
        try await waitUntil { controlElement(host, title: "Copy commands for \(title)") != nil }
        let count = model.logs.filter { $0.level == .command && $0.tool == "mkvmerge" }.count
        try expect(count == 1, "Opening commands resolves MKV IDs on demand")
        try await pressControl("Copy commands for \(title)", in: preview)
        let command = NSPasteboard.general.string(forType: .string) ?? ""
        try expect(command.contains("--track-order") && command.contains("--attachments"), "Lazy preview retains track and attachment IDs in copied commands")
        try await pressControl("Commands", in: preview)
        try await pressControl("Commands", in: preview)
        try await waitUntil { controlElement(host, title: title) != nil }
        try expect(model.logs.filter { $0.level == .command && $0.tool == "mkvmerge" }.count == count, "Reopening commands reuses the RAM cache")
        let track = model.remux.items[0].tracks.firstIndex(where: { $0.selected })!
        model.remux.items[0].tracks[track].languageOverride = "invalid"
        try await waitUntil { controlElement(host, title: "Invalid language code: invalid") != nil }
        try expect(controlElement(host, title: title) != nil, "An invalid Commands preview identifies its input above the error")
        model.remux.items[0].tracks[track].languageOverride = ""
        try await waitUntil { controlElement(host, title: "Copy commands for \(title)") != nil }
    }
}
