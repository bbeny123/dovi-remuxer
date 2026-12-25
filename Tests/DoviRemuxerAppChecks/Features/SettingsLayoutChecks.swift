import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSettingsLayout(root: URL) async throws {
        let tenths = SettingsNumberFormat(range: 0...9, step: 0.1)
        for text in ["3.64", "3,64", " 3.64 "] {
            try expect(abs((tenths.parse(text) ?? -1) - 3.6) < 0.000001, "Both decimal separators round to the setting's step")
        }
        try expect(abs((tenths.parse("3.65") ?? -1) - 3.7) < 0.000001,
                   "Halfway decimals round consistently without binary floating-point drift")
        try expect(tenths.parse("-1") == 0 && tenths.parse("99") == 9, "Numeric edits respect both range limits")
        for text in ["", "NaN", "inf", "1,2.3", "abc"] {
            try expect(tenths.parse(text) == nil, "Malformed or nonfinite numeric edits are rejected")
        }
        try expect(SettingsNumberFormat(range: 0...100, step: 1).parse("3.64") == 4,
                   "Integer settings round to a whole-number step")
        try expect(SettingsNumberFormat(range: 0.001...1440, step: nil).parse("0,001") == 0.001,
                   "Unstepped Watcher settings retain their supported precision")
        let oldData = AppDataStorage.root
        defer { _ = try? AppDataStorage.configure([oldData.path]) }
        let file = root.appendingPathComponent("layout-settings.json")
        let previous = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
        var defaults = Configuration(); defaults.tempDirectories = [root.appendingPathComponent("settings-temp").path]
        defaults.storage.appDataDirectories = [root.appendingPathComponent("app-data").path]
        try defaults.save(to: file)
        setenv("DOVI_REMUXER_CONFIG", file.path, 1)
        defer { if let previous { setenv("DOVI_REMUXER_CONFIG", previous, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
        let model = RemuxModel()
        let host = NSHostingView(rootView: AppView(model: model, queue: JobQueue(), section: .constant(.settings)))
        host.appearance = NSAppearance(named: .darkAqua)
        let minimum = NSSize(width: 1050, height: 800), wide = NSSize(width: 1500, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: minimum), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.center()
        defer { window.close() }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        func element(_ title: String) throws -> NSObject {
            guard let found = controlElement(host, title: title) else { throw DoviRemuxerError("Missing settings control: " + title) }
            return found
        }
        func press(_ title: String) async throws {
            // New SwiftUI accessibility nodes can precede their AppKit layout by one display pass.
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            let control = try element(title)
            let frame = controlFrame(control)
            let content = window.convertToScreen(NSRect(origin: .zero, size: host.bounds.size))
            try expect(content.contains(frame), "Settings control stays inside window: " + title)
            let checkbox = controlAttribute(control, "accessibilityRole") as? String == NSAccessibility.Role.checkBox.rawValue
            let x = checkbox ? frame.minX + min(frame.width, frame.height) / 2 : frame.midX
            click(window, at: window.convertPoint(fromScreen: NSPoint(x: x, y: frame.midY)))
        }
        func saveEnabled() -> Bool? {
            controlElement(host, title: "Save settings", role: .button).flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool }
        }
        try await waitUntil { saveEnabled() == false }
        try await waitUntil { window.isKeyWindow }
        try await press("Remux")
        try await waitUntil { controlElement(host, title: "Audio languages") != nil }
        host.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func popups(_ view: NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(popups)
        }
        func textField(_ title: String) throws -> NSTextField {
            host.layoutSubtreeIfNeeded()
            guard let control = controlElement(host, title: title, role: .textField) else { throw DoviRemuxerError("Missing settings field: " + title) }
            let frame = controlFrame(control)
            guard let field = fields(host).first(where: { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && window.convertToScreen($0.convert($0.bounds, to: nil)).intersects(frame) }) else {
                throw DoviRemuxerError("Missing native settings field: " + title)
            }
            return field
        }
        guard window.makeFirstResponder(try textField("Audio languages")), let editor = window.firstResponder as? NSTextView else {
            throw DoviRemuxerError("Settings language field must accept native editing")
        }
        editor.selectAll(nil); editor.insertText("pl", replacementRange: editor.selectedRange())
        editor.insertText(",", replacementRange: editor.selectedRange())
        try await waitUntil { model.configuration.remux.audioLanguages == ["pl"] }
        try expect(editor.string == "pl,", "A comma remains editable before the next language")
        for size in [wide, minimum] {
            window.setContentSize(size); host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            try expect(window.firstResponder === editor && editor.string == "pl,",
                       "Changing card columns preserves keyboard focus and the pending language edit")
        }
        editor.insertText(" eng", replacementRange: editor.selectedRange())
        try await waitUntil { model.configuration.remux.audioLanguages == ["pl", "eng"] }
        try await press("Export")
        try await waitUntil { controlElement(host, title: "MP3 languages") != nil }
        guard window.makeFirstResponder(try textField("MP3 languages")), let exportEditor = window.firstResponder as? NSTextView else {
            throw DoviRemuxerError("Export language defaults must accept native editing")
        }
        exportEditor.selectAll(nil); exportEditor.insertText("ja, de", replacementRange: exportEditor.selectedRange())
        try await waitUntil { model.configuration.export.audioLanguages == ["ja", "de"] }
        try await pressControl("All MP3 languages", in: window)
        try await waitUntil { model.configuration.export.audioAllLanguages }
        try expect(model.configuration.export.audioLanguages == ["ja", "de"] && model.configuration.remux.audioLanguages == ["pl", "eng"],
                   "All preserves the Export list without changing Remux language defaults")
        try await press("Text and diffs")
        try await waitUntil { controlElement(host, title: "Italic") != nil }
        try await press("Italic")
        try await waitUntil { model.configuration.diff.italic }
        try await press("Info / Compare")
        try await waitUntil { controlElement(host, title: "HDR black threshold", role: .textField) != nil }
        guard window.makeFirstResponder(try textField("HDR black threshold")), let numberEditor = window.firstResponder as? NSTextView else {
            throw DoviRemuxerError("Numeric settings must accept native editing")
        }
        numberEditor.selectAll(nil); numberEditor.insertText("4,26", replacementRange: numberEditor.selectedRange())
        window.makeFirstResponder(nil)
        try await waitUntil { abs(model.configuration.l5HDRThreshold - 4.3) < 0.000001 }
        let hdrField = try textField("HDR black threshold")
        try expect(Double(hdrField.stringValue.replacingOccurrences(of: ",", with: ".")) == 4.3,
                   "Leaving a numeric field displays its rounded value")
        guard window.makeFirstResponder(hdrField), let pendingEditor = window.firstResponder as? NSTextView else {
            throw DoviRemuxerError("Numeric settings remain editable after normalization")
        }
        pendingEditor.selectAll(nil); pendingEditor.insertText("3.64", replacementRange: pendingEditor.selectedRange())
        let saveFrame = controlFrame(try element("Save settings"))
        try await press("Save settings")
        try await waitUntil { saveEnabled() == false && controlElement(host, title: "Settings saved") != nil }
        try expect(abs((try Configuration.load(from: file)).l5HDRThreshold - 3.6) < 0.000001,
                   "Save commits a pending numeric edit before persisting settings")
        try expect(abs(controlFrame(try element("Save settings")).midY - saveFrame.midY) < 1
                   && controlFrame(try element("Settings saved")).maxY < saveFrame.minY,
                   "Settings confirmation uses the window footer without resizing the settings actions")
        guard window.makeFirstResponder(try textField("HDR black threshold")), let cleanEditor = window.firstResponder as? NSTextView else {
            throw DoviRemuxerError("Missing numeric editor after saving settings")
        }
        cleanEditor.selectAll(nil); cleanEditor.insertText("4.2", replacementRange: cleanEditor.selectedRange())
        try await waitUntil { saveEnabled() == true }
        try expect(model.configuration.l5HDRThreshold == 3.6, "A pending numeric edit enables Save before focus commits it")
        try await press("Save settings")
        try await waitUntil { saveEnabled() == false && (try? Configuration.load(from: file))?.l5HDRThreshold == 4.2 }
        try await waitUntil { controlElement(host, title: "Settings saved") == nil }
        for size in [minimum, wide] {
            window.setContentSize(size); host.layoutSubtreeIfNeeded()
            for section in ["General", "Working files", "Text and diffs", "Tools", "Remux", "Export", "Hybrid", "Info / Compare", "Check", "Subtitles", "Watcher"] {
                try await press(section)
                try await Task.sleep(for: .milliseconds(50))
                try expect(controlFrame(try element("Save settings")).maxY < controlFrame(element(section)).minY,
                           "Save remains in the fixed footer while navigating sections")
                if section == "General", size.width == 1500 {
                    let upperCards = try ["External subtitles", "Commentary", "Source folders", "Output"].map { controlFrame(try element($0)) }
                    let log = controlFrame(try element("Job log"))
                    let aboveLog = upperCards.first { abs(log.minX - $0.minX) < 1 }
                    try expect(aboveLog != nil, "Job log aligns with a settings column")
                    try expect(aboveLog.map { log.maxY < $0.minY } == true,
                               "Settings cards remain vertically separated after filling column gaps")
                }
                if section == "Tools" {
                    for (name, filename, executable) in [("ffmpeg", "ffmpeg", true), ("vspipe", "vspipe", true),
                                                         ("ffms2", "libffms2.dylib", false), ("felbaker", "libfelbaker.dylib", false)] {
                        let input = try textField("Path to " + name)
                        let path = GenerateDependencies.dependency(name, filename: filename, executable: executable, configuration: Configuration())
                        let missing = executable ? "Auto: Not found" : "Auto: \(filename) not found"
                        try await waitUntil { input.placeholderString == (path?.path ?? missing) }
                        try expect(input.stringValue.isEmpty, "Automatic detection leaves the configured path blank for " + name)
                    }
                }
                if section == "Hybrid" {
                    try expect(model.configuration.hybrid.quickShiftSeconds == 180, "Quick shift uses a three-minute default")
                    let menus = popups(host)
                    guard let l6Menu = menus.first(where: { $0.accessibilityLabel() == "L6 source" }),
                          let l5Menu = menus.first(where: { $0.accessibilityLabel() == "Output L5" }) else {
                        throw DoviRemuxerError("Missing Hybrid L5 or L6 menu")
                    }
                    let cuts = controlFrame(try element("First frame scene cut")), analysisL5 = controlFrame(try element("Detect separate analysis L5"))
                    let l6 = window.convertToScreen(l6Menu.convert(l6Menu.bounds, to: nil))
                    let l5 = window.convertToScreen(l5Menu.convert(l5Menu.bounds, to: nil))
                    try expect(l6.midY > l5.midY && l5.midY > analysisL5.midY && analysisL5.midY > cuts.midY,
                               "Hybrid settings show L6 and both L5 controls before scene cuts")
                }
                if section == "Check" {
                    try expect(controlElement(host, title: "Required subtitle languages", role: .textField) != nil,
                               "The required-language field remains named when populated")
                }
                if section == "Subtitles" {
                    try await waitUntil {
                        host.layoutSubtreeIfNeeded()
                        let labels = Set(popups(host).compactMap { $0.accessibilityLabel() })
                        return labels.contains("Input FPS") && labels.contains("Target FPS")
                    }
                }
                try await snapshot(window, name: "settings-" + section.lowercased().replacingOccurrences(of: " / ", with: "-").replacingOccurrences(of: " ", with: "-") + (size.width == 1050 ? "-small" : "-wide"))
            }
        }
        try await press("Export")
        try await waitUntil { controlElement(host, title: "MP3") != nil }
        try await press("MP3")
        try await waitUntil { model.configuration.export.kinds.contains(.mp3) }
        try await press("Remux")
        try await waitUntil { controlElement(host, title: "Nearby SRT") != nil }
        try await press("Nearby SRT")
        try await waitUntil { !model.configuration.remux.autoSubtitles }
        try expect(model.remux.autoSubtitles, "Editing a saved rule does not change the current Remux session")
        try await press("Save settings")
        try await waitUntil { (try? Configuration.load(from: file))?.remux.autoSubtitles == false }
        let loaded = try Configuration.load(from: file)
        try expect(loaded.remux.audioLanguages == ["pl", "eng"] && loaded.export.audioLanguages == ["ja", "de"] && loaded.export.audioAllLanguages
                   && loaded.diff.italic && !loaded.remux.autoSubtitles && loaded.export.kinds.contains(.mp3),
                   "Language edits survive section changes and save with live diff settings")
        var changed = loaded; changed.diff.italic = false
        try changed.save(to: file)
        try await press("Reload settings")
        try await waitUntil { !model.configuration.diff.italic && saveEnabled() == false && controlElement(host, title: "Settings loaded") != nil }
        let clean = model.configuration
        model.configuration.comparisonInjectPreset = .custom
        model.configuration.comparisonCustomInjectLevels = "999"
        try await press("Save settings")
        try await waitUntil {
            model.settingsError.flatMap { controlElement(host, title: $0) } != nil
        }
        try expect(try Configuration.load(from: file) == clean, "A rejected save leaves the file intact")
        model.configuration = clean
        try await waitUntil { model.settingsError == nil && saveEnabled() == false }

        try "{invalid".write(to: file, atomically: true, encoding: .utf8)
        try await press("Reload settings")
        try await waitUntil { model.settingsError != nil && saveEnabled() == true }
        try expect(model.configuration == clean && model.tools != nil, "A failed reload retains the valid in-memory settings and tools")
        try await press("Save settings")
        try await waitUntil { (try? Configuration.load(from: file)) == clean && model.settingsError == nil && saveEnabled() == false }
        try expect(try String(contentsOf: file.appendingPathExtension("bak"), encoding: .utf8) == "{invalid",
                   "Saving over an unreadable settings file keeps a copy of it")

        try await press("Working files")
        try await Task.sleep(for: .milliseconds(80))
        try await snapshot(window, name: "settings-storage-wide")
        let workspaces = ["Remux", "Export", "Hybrid", "Info / Compare"]
        try expect(workspaces.allSatisfy { workspace in
            ["Shared Output", "Shared Working"].allSatisfy { controlElement(host, title: "\(workspace), \($0)") != nil }
        }, "Directory sharing controls are named for their workspace")
        try await press("Remux, Shared Output")
        try await press("Export, Shared Working")
        try await waitUntil {
            !model.configuration.storage.remux.output && !model.configuration.storage.export.working
                && controlElement(host, title: "Remux, default output directory", role: .textField) != nil
                && controlElement(host, title: "Export, default working directory", role: .textField) != nil
        }
        print("PASS: native settings sections resize, preserve pending language edits, keep actions visible and save/reload JSON")
    }

}
