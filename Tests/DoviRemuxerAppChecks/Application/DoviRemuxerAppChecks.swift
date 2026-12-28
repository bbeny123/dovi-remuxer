import AppKit
import SwiftUI
import Observation
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor @Observable final class CheckNavigation {
    var section = AppSection.remux
}

@main struct DoviRemuxerAppChecks {
    @MainActor static func main() {
        let suite = CommandLine.arguments[2]
        // SwiftUI exposes controls to accessibility only in an app that started as a regular one.
        NSApplication.shared.setActivationPolicy(.regular)
        SimulatedFocus.install()
        Task { @MainActor in
            // Leave the Dock at once.
            NSApplication.shared.setActivationPolicy(.accessory)
            do { try await run(suite: suite); exit(0) }
            catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }
        }
        NSApplication.shared.run()
    }
    @MainActor static func expect(_ value: Bool, _ message: String) throws {
        guard value else { throw DoviRemuxerError(message) }
    }
    @MainActor static func waitUntil(file: StaticString = #fileID, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            guard Date() < deadline else { throw DoviRemuxerError("Timed out waiting for GUI state at \(file):\(line)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    /// Runs scenarios that share no state together. Most of their time goes to waiting for tools.
    /// A held tool blocks one of the few threads Swift has for tasks, so only some scenarios run at once.
    @MainActor static func concurrently<T: Sendable>(_ scenarios: [T], _ check: @escaping @MainActor (T) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, scenario) in scenarios.enumerated() {
                if index >= 4 { try await group.next() }
                group.addTask { try await check(scenario) }
            }
            try await group.waitForAll()
        }
    }
    /// Points the app at another settings file until the returned closure runs.
    @MainActor static func useConfiguration(_ file: URL) -> () -> Void {
        let previous = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
        setenv("DOVI_REMUXER_CONFIG", file.path, 1)
        return { if let previous { setenv("DOVI_REMUXER_CONFIG", previous, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
    }
    @MainActor static func drop(_ model: RemuxModel, _ urls: [URL], onto source: URL? = nil, success: Bool = true) async throws {
        try expect(model.dropInputs(urls, onto: source), "Drop must be accepted")
        try await waitUntil { !model.busy }
        try expect((model.error == nil) == success, "Unexpected drop result: \(model.error ?? model.status)")
    }
    @MainActor static func readyModel() async -> RemuxModel {
        let model = RemuxModel()
        await model.loadInitialTools()
        return model
    }
    /// The movie passed with `gui.py --sample`, required by checks of real Dolby Vision media.
    static var sample: URL? { CommandLine.arguments.dropFirst(3).first.map { URL(fileURLWithPath: $0) } }

    /// Runs one suite in its own process: `DoviRemuxerAppChecks <fixtures> <suite> [sample]`.
    @MainActor static func run(suite: String) async throws {
        let focus = AppDelegate()
        focus.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { focus.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.resolvingSymlinksInPath()
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4"), c = root.appendingPathComponent("C.2022.ts")
        let model = await readyModel()
        try expect(model.settingsError == nil, "Config/tools must load")
        switch suite {
        case "remux":
            try await checkControlLayout(context: model, root: root, source: a)
            try await checkInlineLayout(context: model, sources: [a, b, c])
            let app = AppJourney(model: model, root: root)
            try await checkSourceHistory(context: model, sources: [a, b, c], extra: root.appendingPathComponent("one/Only.2024.mkv"))
            try await checkUnifiedRemux(model: model, queue: app.queue, root: root, a: a, b: b, c: c,
                                        srt: root.appendingPathComponent("Extra.pl.srt"), hevc: root.appendingPathComponent("replacement.HEVC"),
                                        hevc2: root.appendingPathComponent("replacement2.hevc"), one: root.appendingPathComponent("one"),
                                        many: root.appendingPathComponent("many"),
                                        only: root.appendingPathComponent("one/Only.2024.mkv"), window: app.window, navigation: app.navigation)
            try await checkRemuxCommandList(root: root)
        case "remux-rpu":
            let movie = try remuxL5Fixture(root: root, tools: model.tools!)
            try await checkRemuxCardUpdates(context: model, root: root, movie: movie)
            try await checkSteadyState(context: model, root: root, movie: movie)
            try await checkRemuxRPU(model, root: root, movie: movie)
            try await checkRemuxRunL5(context: model, root: root, movie: movie)
        case "info":
            let app = AppJourney(model: model, root: root)
            try await checkInfo(app.info, context: model, queue: app.queue, root: root, a: a, b: b, window: app.window, navigation: app.navigation)
        case "info-layout":
            try await checkInfoPlaceholders(context: model, sources: [a, b])
            try await checkInfoAnalysisRetry(context: model, sources: [a, b, c])
            try await checkRPUCompare(context: model, root: root)
            try await checkComparisonCardClicks(context: model, queue: JobQueue(), sources: [a, b, c])
            try await checkComparisonColumn()
        case "l5":
            let app = AppJourney(model: model, root: root)
            try await checkL5(app.info, context: model, queue: app.queue, root: root, window: app.window, navigation: app.navigation)
        case "check":
            let app = AppJourney(model: model, root: root)
            try await checkCheckWorkspace(app.info, context: model, queue: app.queue, root: root, a: a, b: b, window: app.window, navigation: app.navigation)
            app.window.close()
            try await checkCheckPresentation(context: model, root: root)
            try await checkAutomaticChecks(context: model, root: root, source: a)
            try await checkCheckToolChanges(context: model, root: root)
            try await checkCheckFreshness(context: model, root: root)
            try await checkSubtitleFreshness(context: model, root: root)
            try await checkCheckExtractionScope(context: model, root: root)
        case "export":
            let app = AppJourney(model: model, root: root)
            try await checkExport(app.export, context: model, queue: app.queue, root: root, a: a, b: b, window: app.window, navigation: app.navigation)
            app.window.close()
            try await checkExportReview(context: modelCopy(model), root: root, sources: [a, b])
        case "hybrid":
            let app = AppJourney(model: model, root: root)
            try await checkHybrid(app.hybrid, context: model, queue: app.queue, root: root, window: app.window, navigation: app.navigation)
            try await checkGenerate(app.hybrid, context: model, queue: app.queue, root: root, window: app.window, navigation: app.navigation)
        case "hybrid-tracks":
            try await checkHybridSubtitles(context: model, root: root)
            try checkHybridValidation(context: model, root: root)
            try checkHybridDiskDraft(configuration: model.configuration, root: root)
            try await checkHybridReadRecovery(context: model, root: root)
            try await checkHDR10Replacement(context: model, root: root)
            try await checkSharedShifts(context: modelCopy(model), root: root, rpu: RPUFixtures.file("profile8.bin"))
            try await checkHybridChangedTracks(context: model, root: root)
            try checkBlankOutputDirectories(context: model, root: root)
            try await checkHybridAttachmentRefresh(context: model, root: root)
            try await checkHybridChapterSelection(context: model, root: root)
            try await checkDonorShiftActions(context: model, root: root)
            try await checkPreparedFELFiles(context: model, queue: JobQueue(), root: root)
            try await checkReplacementCancellation(context: model, root: root, rpu: RPUFixtures.file("profile8.bin"))
        case "hybrid-l5":
            try await checkRemuxL5Controls(context: model, source: root.appendingPathComponent("l5-bars.mkv"))
            try await checkRemuxL5Identity(context: model, root: root)
            try await checkHybridL5(context: model, root: root)
        case "subtitles":
            try checkTextSelection()
            try await checkSubtitleGrouping(context: model, root: root)
            try await checkSubtitleImageReference(context: model, root: root)
            let app = AppJourney(model: model, root: root)
            try await checkSubtitles(app.subtitles, context: model, root: root, window: app.window, navigation: app.navigation)
        case "watcher":
            let app = AppJourney(model: model, root: root)
            try await checkWatcher(app.watcher, context: model, root: root, a: a, window: app.window, navigation: app.navigation)
            app.window.close()
            try await checkWatcherStopAndRestart(context: model, root: root)
            try await checkWatcherLimitAndGrowth(context: model, root: root)
            try await checkWatcherRefresh(context: model, root: root)
        case "settings":
            let app = AppJourney(model: model, root: root)
            try await checkTemporaryCleanup(context: model, queue: app.queue, root: root, window: app.window, navigation: app.navigation)
            app.window.close()
            try await checkDirectorySession(context: model, root: root)
            try await checkCleanupMenu(context: model, root: root)
            try await checkSettingsDefaults()
            try await checkSettingsLayout(root: root)
        case "queue":
            try checkArchive(root, input: a, tools: model.tools!)
            try await checkScopedCancellation(context: model, root: root, sources: [a, b, c])
            try await checkExtractionCancellation(context: model, root: root, sources: [a, b, c])
            try await checkQueueLifecycle(context: model, root: root, source: a)
            try await checkCancellationInterface(context: model, root: root, source: a)
            try await checkCancelledRPUProcessing(context: model, root: root, source: a)
        case "sources":
            try await checkSourceExpansion(context: model, root: root)
            try await checkSharedAnalysis(context: model, root: root)
            try await checkFolderDiscovery(context: model, root: root, a: a)
            try await checkInfoFolders(root: root, a: a, b: b)
        case "models":
            try await checkModels(context: model, root: root)
        case "model-sources":
            try await checkModelSources(context: model, root: root)
        case "model-sessions":
            try await checkModelSessions(context: model, root: root)
        case "background":
            if let sample { try await checkBackgroundOperations(context: model, root: root, movie: sample) }
            else { print("SKIP: background operations require --sample") }
        case "log":
            try await checkLogLayout()
            try await checkFollowWhenJobFinishes(root)
            try await checkFollowWhenJobFinishes(root, hidesTail: true)
            try await checkLogFollow()
        case "hover-help":
            try await checkHoverHelp()
        default:
            throw DoviRemuxerError("Unknown suite: " + suite)
        }
    }
}

/// The complete app in one window, for checks that move between its workspaces.
@MainActor final class AppJourney {
    let navigation = CheckNavigation(), queue = JobQueue(), info = InfoModel(), subtitles = SubtitleModel()
    let export: ExportModel, hybrid: HybridModel, watcher: WatcherModel
    let window = DoviRemuxerAppChecks.testWindow(1200, 900, styleMask: [.titled, .resizable])

    init(model: RemuxModel, root: URL) {
        model.remux.outputPath = root.appendingPathComponent("output").path
        model.configuration.logCollapsed = false
        export = ExportModel(configuration: model.configuration)
        hybrid = HybridModel(configuration: model.configuration)
        watcher = WatcherModel(configuration: model.configuration)
        let navigation = navigation
        let view = NSHostingView(rootView: AppView(model: model, queue: queue, section: Binding(
            get: { navigation.section }, set: { navigation.section = $0 }), info: info, subtitles: subtitles, export: export, hybrid: hybrid, watcher: watcher))
        view.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.orderBack(nil)
    }
}
