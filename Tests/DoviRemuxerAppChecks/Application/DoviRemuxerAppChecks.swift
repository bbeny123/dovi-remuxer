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
        NSApplication.shared.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); exit(0) }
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
            try await Task.sleep(for: .milliseconds(20))
        }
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
    @MainActor static func run() async throws {
        let focus = AppDelegate()
        focus.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { focus.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.resolvingSymlinksInPath()
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4"), c = root.appendingPathComponent("C.2022.ts")
        let srt = root.appendingPathComponent("Extra.pl.srt"), hevc = root.appendingPathComponent("replacement.HEVC"), hevc2 = root.appendingPathComponent("replacement2.hevc")
        let one = root.appendingPathComponent("one"), nested = root.appendingPathComponent("only-nested"), many = root.appendingPathComponent("many")
        let only = one.appendingPathComponent("Only.2024.mkv")
        let model = await readyModel()
        try expect(model.error == nil, "Config/tools must load")
        if CommandLine.arguments.contains("--subtitle-viewport-only") {
            try await checkSubtitleViewport(root: root)
            return
        }
        if CommandLine.arguments.contains("--shared-analysis-only") {
            try await checkSharedAnalysis(context: model, root: root)
            return
        }
        if CommandLine.arguments.contains("--models-only") {
            try await checkAuditModels(context: model, root: root)
            return
        }
        if CommandLine.arguments.contains("--hybrid-tracks-only") {
            try await checkHybridSubtitles(context: model, root: root)
            try checkHybridValidation(context: model, root: root)
            try await checkHybridReadRecovery(context: model, root: root)
            try checkBlankOutputDirectories(context: model, root: root)
            try await checkHybridAttachmentRefresh(context: model, root: root)
            try await checkHybridChapterSelection(context: model, root: root)
            try await checkDonorShiftActions(context: model, root: root)
            try await checkPreparedFELFiles(context: model, queue: JobQueue(), root: root)
            return
        }
        if CommandLine.arguments.contains("--log-layout-only") {
            try await checkLogLayout()
            return
        }
        if CommandLine.arguments.contains("--log-follow-only") {
            try await checkFollowWhenJobFinishes(root)
            try await checkFollowWhenJobFinishes(root, hidesTail: true)
            try await checkLogFollow()
            return
        }
        if CommandLine.arguments.contains("--hover-help-only") {
            try await checkHoverHelp()
            return
        }
        if CommandLine.arguments.contains("--export-review-only") {
            try await checkExportReview(context: model, root: root, sources: [a, b])
            return
        }
        if CommandLine.arguments.contains("--detection-only") {
            try await checkSourceExpansion(context: model, root: root)
            try await checkSharedAnalysis(context: model, root: root)
            return
        }
        if CommandLine.arguments.contains("--queue-only") {
            try checkArchive(root, input: a, tools: model.tools!)
            try await checkScopedCancellation(context: model, root: root, sources: [a, b, c])
            try await checkExtractionCancellation(context: model, root: root, sources: [a, b, c])
            try await checkCancellationInterface(context: model, root: root, source: a)
            try await checkCancelledRPUProcessing(context: model, root: root, source: a)
            return
        }
        if CommandLine.arguments.contains("--comparison-only") {
            try await checkRPUCompare(context: model, root: root)
            try await checkComparisonCardClicks(context: model, queue: JobQueue(), sources: [a, b, c])
            try await checkComparisonColumn()
            return
        }
        if CommandLine.arguments.contains("--sources-only") {
            try await checkSourceHistory(context: model, sources: [a, b, c], extra: only)
            try await checkFolderDiscovery(context: model, root: root, a: a, interactive: false)
            try await checkInfoFolders(root: root, a: a, b: b)
            try await checkRPUCompare(context: model, root: root)
            return
        }
        if CommandLine.arguments.contains("--settings-only") {
            try await checkDirectorySession(context: model, root: root)
            try await checkSettingsDefaults()
            try await checkSettingsLayout(root: root)
            return
        }
        if CommandLine.arguments.contains("--check-only") {
            try await checkCheckPresentation(context: model, root: root)
            try await checkAutomaticChecks(context: model, root: root, source: a)
            try await checkCheckToolChanges(context: model, root: root)
            try await checkCheckFreshness(context: model, root: root)
            try await checkSubtitleFreshness(context: model, root: root)
            try await checkCancelledCheckScope(context: model, root: root)
            try await checkCheckExtractionScope(context: model, root: root)
            return
        }
        if CommandLine.arguments.contains("--info-placeholder-only") {
            try await checkInfoPlaceholders(context: model, sources: [a, b])
            try await checkInfoAnalysisRetry(context: model, sources: [a, b, c])
            return
        }
        if CommandLine.arguments.contains("--commands-only") {
            try await checkRemuxCommandList(root: root)
            return
        }
        if CommandLine.arguments.contains("--folders-only") || CommandLine.arguments.contains("--folders-model-only") {
            try await checkFolderDiscovery(context: model, root: root, a: a, interactive: !CommandLine.arguments.contains("--folders-model-only"))
            try await checkInfoFolders(root: root, a: a, b: b)
            return
        }
        if CommandLine.arguments.contains("--remux-rpu-only") {
            let movie = try remuxL5Fixture(root: root, tools: model.tools!)
            try await checkRemuxRPU(model, root: root, movie: movie)
            try await checkRemuxRunL5(context: model, root: root, movie: movie)
            return
        }
        if CommandLine.arguments.contains("--hybrid-l5-only") {
            try await checkRemuxL5Controls(context: model, source: root.appendingPathComponent("l5-bars.mkv"))
            try await checkRemuxL5Identity(context: model, root: root)
            try await checkHybridL5(context: model, root: root)
            return
        }
        let remuxOnly = CommandLine.arguments.contains("--remux-only")
        let hybridOnly = CommandLine.arguments.contains("--hybrid-only")
        if CommandLine.arguments.contains("--background-only") {
            try await checkBackgroundOperations(context: model, root: root, movie: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        let subtitlesOnly = CommandLine.arguments.contains("--subtitles-only")
        let l5Only = CommandLine.arguments.contains("--l5-only") || CommandLine.arguments.contains("--l5-model-only")
        if !subtitlesOnly && !l5Only && !remuxOnly && !hybridOnly {
            try await checkHoverHelp()
            try await checkRemuxCommandList(root: root)
            try await checkHybridL5(context: auditContext(model), root: root)
            try await checkRemuxL5Controls(context: model, source: root.appendingPathComponent("l5-bars.mkv"))
            try await checkAuditModels(context: model, root: root)
            try await checkSourceExpansion(context: model, root: root)
            try await checkInfoPlaceholders(context: model, sources: [a, b])
            try await checkInfoAnalysisRetry(context: model, sources: [a, b, c])
            try await checkControlLayout(context: model, root: root, source: a)
            try await checkInlineLayout(context: model, sources: [a, b, c])
        }
        model.remux.outputPath = root.appendingPathComponent("output").path
        model.configuration.logCollapsed = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let navigation = CheckNavigation()
        let queue = JobQueue()
        let info = InfoModel()
        let subtitles = SubtitleModel()
        let export = ExportModel(configuration: model.configuration)
        let hybrid = HybridModel(configuration: model.configuration)
        let watcher = WatcherModel(configuration: model.configuration)
        let view = NSHostingView(rootView: AppView(model: model, queue: queue, section: Binding(
            get: { navigation.section }, set: { navigation.section = $0 }), info: info, subtitles: subtitles, export: export, hybrid: hybrid, watcher: watcher))
        view.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.orderBack(nil)
        if hybridOnly {
            try await checkGenerate(hybrid, context: model, queue: queue, root: root, window: window, navigation: navigation)
            try await checkReplacementCancellation(context: model, root: root, rpu: RPUFixtures.file("profile8.bin"))
            try await checkDonorShiftActions(context: model, root: root)
            window.close(); return
        }
        if l5Only {
            try await checkL5(info, context: model, queue: queue, root: root, window: window, navigation: navigation,
                             interactive: !CommandLine.arguments.contains("--l5-model-only"))
            window.close(); return
        }
        if subtitlesOnly {
            try checkTextSelection()
            try await checkSubtitleGrouping(context: model, root: root)
            try await checkSubtitleImageReference(context: model, root: root)
            try await checkSubtitles(subtitles, context: model, root: root, window: window, navigation: navigation)
            window.close(); return
        }

        try await checkSourceHistory(context: model, sources: [a, b, c], extra: only)
        try await checkUnifiedRemux(model: model, queue: queue, root: root, a: a, b: b, c: c, srt: srt, hevc: hevc, hevc2: hevc2,
                                    one: one, nested: nested, many: many, only: only, window: window, navigation: navigation, interactive: true)
        if remuxOnly { window.close(); return }
        try await checkQueue(model: model, queue: queue, root: root, a: a, window: window) { navigation.section = $0 }
        try await checkInfo(info, context: model, queue: queue, root: root, a: a, b: b, window: window, navigation: navigation)
        try await checkL5(info, context: model, queue: queue, root: root, window: window, navigation: navigation, interactive: true)
        try await checkCheckWorkspace(info, context: model, queue: queue, root: root, a: a, b: b, window: window, navigation: navigation)
        try await checkExport(export, context: model, queue: queue, root: root, a: a, b: b, window: window, navigation: navigation)
        try await checkHybrid(hybrid, context: model, queue: queue, root: root, window: window, navigation: navigation)
        try await checkGenerate(hybrid, context: model, queue: queue, root: root, window: window, navigation: navigation)
        try await checkWatcher(watcher, context: model, root: root, a: a, window: window, navigation: navigation)
        try await checkSubtitles(subtitles, context: model, root: root, window: window, navigation: navigation)
        try checkArchive(root, input: a, tools: model.tools!)
        try await checkTemporaryCleanup(context: model, queue: queue, root: root, window: window, navigation: navigation)
        window.close()
        print("PASS: native navigation and log resizing, preserved forms, smart drops, real remux, sequential queue, snapshots, concurrent inspection, stop/remove/resume, failure continuation and archived logs")
    }
}
