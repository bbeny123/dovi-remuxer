import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor private final class WatcherQuitRecorder: NSObject, NSApplicationDelegate {
    let window: NSWindow
    private(set) var quitRequestedAfterDismissal = false

    init(window: NSWindow) { self.window = window }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitRequestedAfterDismissal = window.attachedSheet == nil
        return .terminateCancel
    }
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkWatcherFolderScope(context: RemuxModel, root: URL, source: URL) async throws {
        let folder = root.appendingPathComponent("watcher-scope")
        let direct = folder.appendingPathComponent("Direct.mkv")
        let nested = folder.appendingPathComponent("child/Nested.mkv")
        let deeper = folder.appendingPathComponent("child/deeper/Deeper.mkv")
        try FileManager.default.createDirectory(at: deeper.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [direct, nested, deeper] { try FileManager.default.copyItem(at: source, to: file) }
        let session = context.session
        let previous = (session.recursive, session.folderSearchLevels)
        session.recursive = false; session.folderSearchLevels = 2
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = folder.path; watcher.options.interval = 0.05
        defer { watcher.stop(); (session.recursive, session.folderSearchLevels) = previous }
        func seen(_ expected: [URL]) -> Bool { Set(watcher.files.map { $0.url.path }) == Set(expected.map(\.path)) }
        watcher.start(context)
        try await waitUntil { seen([direct, nested]) && watcher.files.allSatisfy(\.hasOutcome) }
        try expect(!session.recursive && watcher.running, "Watcher override uses the depth limit and leaves the global toggle off")
        watcher.stop()

        watcher.options.alwaysIncludeSubfolders = false
        watcher.start(context)
        try await waitUntil { seen([direct]) && watcher.files.allSatisfy(\.hasOutcome) }
        session.recursive = true
        try await waitUntil { seen([direct, nested]) && watcher.files.allSatisfy(\.hasOutcome) }
        session.folderSearchLevels = 3
        try await waitUntil { seen([direct, nested, deeper]) && watcher.files.allSatisfy(\.hasOutcome) }
        watcher.hide(nested.path)
        session.recursive = false
        try await waitUntil { seen([direct]) && watcher.files.allSatisfy(\.hasOutcome) }
        try expect(watcher.running && !session.recursive, "The same Watcher run follows changes to global Subfolders and the depth limit")
        session.recursive = true
        try await waitUntil { seen([direct, nested, deeper]) && watcher.files.allSatisfy(\.hasOutcome) }
        try expect(watcher.visibleFiles.map(\.url.path) == [direct.path, deeper.path] && watcher.hasHiddenFiles,
                   "Reinstating Subfolders preserves the hidden result")
        watcher.restoreLast()
        try expect(watcher.visibleFiles.count == 3 && watcher.visibleFiles.allSatisfy(\.isReady),
                   "Restore last immediately shows the cached nested result")
        watcher.stop()
        try await waitUntil { context.lightRunners.isEmpty }
    }

    @MainActor static func checkWatcher(_ watcher: WatcherModel, context: RemuxModel, root: URL, a: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        let folder = root.appendingPathComponent("watch-folder"), nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: a, to: folder.appendingPathComponent("A.mkv"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("alias.mkv"), withDestinationURL: folder.appendingPathComponent("A.mkv"))
        try Data("incomplete".utf8).write(to: nested.appendingPathComponent("bad.mkv"))
        watcher.folderPath = folder.path; watcher.options.interval = 0.05
        try await select(.watcher, window: window, navigation: navigation)
        watcher.start(context)
        try await select(.info, window: window, navigation: navigation)
        try await waitUntil { watcher.files.count == 2 && watcher.files.allSatisfy(\.hasOutcome) }
        try expect(watcher.running, "Watcher survives navigation and scans children")
        watcher.stop()
        try await waitUntil { context.lightRunners.isEmpty }
        try expect(watcher.files.contains { $0.result?.complete == true } && watcher.files.contains { $0.error != nil }, "Bad input does not block the valid file")
        try expect(!watcher.files.contains { $0.needsProbe }, "Unchanged failures and completed samples do not repeatedly probe")
        try await select(.watcher, window: window, navigation: navigation)
        try await checkWatcherReportQuit(window: window)
        watcher.refresh()
        try expect(watcher.files.allSatisfy(\.needsProbe), "Manual refresh permits retry even without a file change")
        try await snapshot(window, name: "watcher")
        try await checkWatcherHiddenResults(context: context, root: root, source: a)
    }

    @MainActor private static func checkWatcherReportQuit(window: NSWindow) async throws {
        try await pressControl("Show sample report", in: window)
        try await waitUntil { window.attachedSheet?.isKeyWindow == true }
        let quit = WatcherQuitRecorder(window: window), originalDelegate = NSApp.delegate
        NSApp.delegate = quit
        defer { NSApp.delegate = originalDelegate }
        guard let sheet = window.attachedSheet,
              let commandQ = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                                              context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12) else {
            throw DoviRemuxerError("Missing Watcher report shortcut")
        }
        NSApp.sendEvent(commandQ)
        try await waitUntil { quit.quitRequestedAfterDismissal }
        print("PASS: Command-Q dismisses the Watcher report and reaches application shutdown")
    }

    @MainActor static func checkWatcherHiddenResults(context: RemuxModel, root: URL, source: URL) async throws {
        let folder = root.appendingPathComponent("watcher-hidden-results")
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = ["A.mkv", "B.mkv", "C.mkv", "Broken.mkv"]
        for name in names.dropLast() { try manager.copyItem(at: source, to: folder.appendingPathComponent(name)) }
        try Data("incomplete".utf8).write(to: folder.appendingPathComponent(names[3]))
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = folder.path
        watcher.options.interval = 0.05
        watcher.start(context)
        defer { watcher.stop() }
        try await waitUntil { watcher.files.count == names.count && watcher.files.allSatisfy(\.hasOutcome) }
        let retries = watcher.files.filter(\.canRetry)
        try expect(retries.map { $0.url.lastPathComponent } == ["Broken.mkv"], "Only a failed result offers a retry")
        let failedID = retries[0].id
        watcher.refresh(failedID)
        try expect(watcher.files.filter { $0.id != failedID }.allSatisfy(\.isReady)
                   && watcher.files.first(where: { $0.id == failedID })?.needsProbe == true,
                   "Refresh sample invalidates only the chosen failed result")
        try await waitUntil { watcher.files.first(where: { $0.id == failedID })?.error != nil }
        watcher.hideReady()
        try expect(watcher.visibleFiles.map { $0.url.lastPathComponent } == ["Broken.mkv"],
                   "Hide ready preserves failures")
        watcher.refresh()
        try expect(watcher.files.filter { !$0.isVisible }.allSatisfy(\.isReady)
                   && watcher.visibleFiles.first?.needsProbe == true,
                   "Refresh invalidates the visible attempts and preserves hidden results")
        watcher.hideAll()
        try expect(watcher.visibleFiles.count == 1, "Hide all preserves waiting work")
        try await waitUntil { watcher.visibleFiles.first?.error != nil }
        watcher.hideAll()
        try expect(watcher.visibleFiles.isEmpty && watcher.hasHiddenFiles, "Hide all can hide failed results")

        watcher.stop()
        try manager.removeItem(at: folder.appendingPathComponent("Broken.mkv"))
        watcher.restoreLast()
        try expect(watcher.visibleFiles.map { $0.url.lastPathComponent } == ["C.mkv"]
                   && watcher.visibleFiles.first?.isReady == true,
                   "Restore last skips a deleted file and reuses the next most recent result")
        watcher.restoreLast()
        try expect(watcher.visibleFiles.map { $0.url.lastPathComponent } == ["B.mkv", "C.mkv"],
                   "Repeated Restore last reveals one file at a time")
        watcher.restoreAll()
        try expect(watcher.visibleFiles.count == 3 && !watcher.hasHiddenFiles, "Restore all reveals the remaining results")
        watcher.refresh(watcher.visibleFiles[1].id)
        try expect(watcher.visibleFiles.allSatisfy(\.isReady), "Refresh sample preserves ready results")
        watcher.hide(watcher.visibleFiles[2].id)
        try expect(watcher.visibleFiles.map { $0.url.lastPathComponent } == ["A.mkv", "B.mkv"],
                   "Hide result changes only the chosen file")

        let replacement = folder.appendingPathComponent("replacement.tmp")
        try manager.copyItem(at: source, to: replacement)
        let replaced = folder.appendingPathComponent("C.mkv")
        try manager.removeItem(at: replaced)
        try manager.moveItem(at: replacement, to: replaced)
        watcher.start(context)
        try await waitUntil { watcher.visibleFiles.count == 3 && watcher.visibleFiles.allSatisfy(\.isReady) }
        try expect(!watcher.hasHiddenFiles, "A new file at a hidden path is discovered normally")

        watcher.stop()
        watcher.refresh()
        let waitingID = watcher.visibleFiles[1].id
        watcher.hide(waitingID)
        try expect(!watcher.visibleFiles.contains { $0.id == waitingID }, "An individual waiting file can be hidden")
        watcher.start(context)
        try await waitUntil { watcher.visibleFiles.count == 2 && watcher.visibleFiles.allSatisfy(\.isReady) }
        try expect(watcher.files.first { $0.id == waitingID }?.attempted == nil,
                   "The scanner skips a hidden waiting file")
        watcher.restoreLast()
        try await waitUntil { watcher.visibleFiles.count == 3 && watcher.visibleFiles.allSatisfy(\.isReady) }
    }

    @MainActor static func checkWatcherStopAndRestart(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("watcher-stop")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let source = directory.appendingPathComponent("Movie.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = directory.path
        defer { watcher.stop() }
        watcher.start(context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        try expect(watcher.files.first?.active == true, "Watcher is probing the real source before cancellation")
        watcher.stop()
        try await waitUntil { context.lightRunners.isEmpty }
        try expect(watcher.files.first?.needsProbe == true && watcher.files.first?.active == false,
                   "Stopping Watcher leaves the interrupted source eligible for retry")
        gate.release()
        watcher.start(context)
        try await waitUntil { watcher.files.first?.result != nil }
        try expect(watcher.files.first?.error == nil && watcher.files.first?.needsProbe == false,
                   "Restarting Watcher retries and completes the unchanged source")
    }

    @MainActor static func checkWatcherLimitAndGrowth(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("watcher-limit"), fixture = root.appendingPathComponent("A.2024.mkv")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let source = directory.appendingPathComponent("Movie.mkv")
        try FileManager.default.copyItem(at: fixture, to: source)
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = directory.path; watcher.options.interval = 0.05; watcher.options.timeout = 30; watcher.options.minutes = 0.02
        defer { watcher.stop() }
        watcher.start(context)
        try await waitUntil { !watcher.running && context.lightRunners.isEmpty }
        try expect(FileManager.default.fileExists(atPath: gate.entered.path) && watcher.status.contains("limit")
                   && watcher.files.first?.needsProbe == true && watcher.files.first?.error == nil,
                   "A probe cut short by the Watcher limit is not reported as a file error: \(watcher.files.first?.error ?? watcher.status)")
        gate.release(); watcher.options.minutes = 1
        watcher.start(context)
        try await waitUntil { watcher.files.first?.isReady == true }

        let complete = try Data(contentsOf: fixture), growing = directory.appendingPathComponent("Growing.mkv")
        try complete.prefix(200).write(to: growing)
        try await waitUntil { watcher.files.contains { $0.url.lastPathComponent == "Growing.mkv" && $0.error != nil } }
        let writer = try FileHandle(forWritingTo: growing)
        try writer.seekToEnd(); try writer.write(contentsOf: complete.dropFirst(200)); try writer.close()
        try await waitUntil { watcher.files.contains { $0.url.lastPathComponent == "Growing.mkv" && $0.isReady && $0.error == nil } }

        // An external drive can disappear and come back while it is being watched.
        let away = root.appendingPathComponent("watcher-limit-away")
        try FileManager.default.moveItem(at: directory, to: away)
        try await waitUntil { watcher.error != nil }
        try expect(watcher.running && watcher.files.count == 2 && watcher.files.allSatisfy(\.isReady),
                   "Watcher reports a missing folder, keeps its results and waits for it")
        // As if the folder had disappeared during this read.
        watcher.files[0].result = nil; watcher.files[0].error = "Interrupted"
        try await waitUntil { watcher.files[0].needsProbe }
        try FileManager.default.moveItem(at: away, to: directory)
        try await waitUntil { watcher.error == nil && watcher.files.count == 2 && watcher.files.allSatisfy(\.isReady) }
    }

    @MainActor static func checkWatcherRefresh(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("watcher-refresh")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        // Watcher keeps nothing, so it needs no working directory.
        context.configuration.tempDirectories = []
        context.directories = DirectorySession(configuration: context.configuration)
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: directory.appendingPathComponent("Movie.mkv"))
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = directory.path; watcher.options.interval = 0.05; watcher.options.timeout = 30
        defer { watcher.stop() }
        watcher.start(context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        watcher.refresh(); gate.release()
        try await waitUntil {
            watcher.files.first?.result != nil && context.logs.filter { $0.level == .command && $0.stage == "Watcher metadata" }.count >= 2
        }
        try expect(watcher.files.first?.error == nil && watcher.files.first?.needsProbe == false,
                   "Refresh during a real probe discards the old publication and retries the unchanged source")
    }
}
