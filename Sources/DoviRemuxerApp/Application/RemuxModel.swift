import AppKit
import Observation
import DoviRemuxerCore

@MainActor @Observable final class RemuxModel {
    let analysis = SourceAnalysis()
    let l5Preview: L5PreviewPreferences
    @ObservationIgnored let rulesColumnSize = SplitPaneSize(400)
    var session = SourceSession()
    let textDisplay: TextDisplayPreferences
    var remux = RemuxWorkspace(configuration: Configuration())
    var configuration = Configuration() {
        didSet {
            if settingsSaveError != nil, oldValue != configuration { settingsSaveError = nil }
            if oldValue.storage != configuration.storage { directories.applySharing(configuration.storage) }
            if oldValue.l5Settings != configuration.l5Settings {
                for i in remux.items.indices { remux.items[i].clearL5Detection() }
            }
            if oldValue.rpuLocation != configuration.rpuLocation
                || oldValue.findRPUInOutput != configuration.findRPUInOutput
                || oldValue.findRPUAtSource != configuration.findRPUAtSource {
                rpuService = nil
                rpuRevision += 1
            }
        }
    }
    private var savedConfiguration: Configuration?
    var hasUnsavedSettings: Bool { configuration != savedConfiguration }
    private var settingsSaveError: String?
    private var settingsReloadError: String?
    private(set) var toolError: String?
    var settingsError: String? { settingsSaveError ?? settingsReloadError ?? toolError }
    private(set) var settingsNotice: String?
    private(set) var checkingTools = false
    /// Includes the moment before the first check, when missing tools are not an error yet.
    var waitingForTools: Bool { tools == nil && (checkingTools || toolError == nil) }
    private(set) var toolDiscoveryRevision = 0
    @ObservationIgnored private var settingsNoticeTimer: Task<Void, Never>?
    var directories = DirectorySession(configuration: Configuration())
    var log = LogTail()
    var logs: [LogEvent] { log.events }
    var busy = false
    var readingMetadata = false
    var preparingSubmission = false
    var statusMessage: String?
    var status: String {
        get { statusMessage ?? (remux.items.isEmpty ? localized("Add a video to prepare a remux") : localized("Sources: \(remux.items.count)")) }
        set { statusMessage = newValue }
    }
    var error: String?
    var tools: Tools?
    @ObservationIgnored var runner: ToolRunner?
    @ObservationIgnored private var inspector: Inspector?
    @ObservationIgnored private var rpuService: RPUService?
    @ObservationIgnored var lightInputs: [UUID: [URL]] = [:]
    var tempCleanupGeneration = 0
    var rpuRevision = 0
    var exportedFELLayersRevision = 0
    var tempCleanupStatus: String?
    @ObservationIgnored private(set) var tempCleanupFailed = false
    var cleaningTemp = false
    var cleaningAppData = false
    var appDataCleanupStatus: String?
    @ObservationIgnored private(set) var appDataCleanupFailed = false
    @ObservationIgnored private var startupDataCleanupStarted = false
    @ObservationIgnored private var storageReady = false
    @ObservationIgnored private var storageSetupError: Error?
    @ObservationIgnored var lightRunners: [UUID: ToolRunner] = [:]
    @ObservationIgnored private(set) var isShuttingDown = false

    init() {
        let loaded: Configuration
        do { loaded = try Configuration.load() }
        catch {
            textDisplay = TextDisplayPreferences()
            l5Preview = L5PreviewPreferences()
            remux = RemuxWorkspace(configuration: configuration, directories: directories.remux)
            remux.session = session
            toolError = error.localizedDescription
            return
        }
        textDisplay = TextDisplayPreferences(configuration: loaded)
        l5Preview = L5PreviewPreferences(initialView: loaded.l5Preview.initialView)
        configuration = loaded
        savedConfiguration = loaded
        directories = DirectorySession(configuration: loaded)
        configureStorage()
        toolError = storageSetupError?.localizedDescription
        session = SourceSession(configuration: loaded)
        remux = RemuxWorkspace(configuration: loaded, directories: directories.remux)
        remux.session = session
    }
    func loadInitialTools() async {
        guard savedConfiguration != nil, tools == nil, !checkingTools, !isShuttingDown else { return }
        await reloadTools()
    }
    private var readyForRemux: Bool {
        !preparingSubmission && (!busy || readingMetadata) && tools != nil && remux.items.contains(where: \.selected)
    }
    var canPrepareRemux: Bool {
        readyForRemux && remux.settingsError == nil && !remux.items.contains { $0.selected && $0.status == .failed }
    }
    var canRun: Bool { canRun(using: remux.displayPlanning) }
    /// With `planningPending`, sources that are still being planned count as runnable. Submission plans them again.
    func canRun(using display: RemuxWorkspace.DisplayPlanning, planningPending: Bool = false) -> Bool {
        guard readyForRemux, display.settingsError == nil else { return false }
        let previews = (display.currentResult ?? (planningPending ? display.result : nil))?.previews ?? [:]
        return remux.items.lazy.filter(\.selected).allSatisfy { item in
            if item.status == .pending || item.status == .reading { return true }
            guard item.asset != nil, item.status == .ready else { return false }
            switch previews[item.url] {
            case .success: return true
            case .failure: return false
            case nil: return planningPending
            }
        }
    }
    func append(_ event: LogEvent) { log.append([event]) }
    func chooseInput() {
        guard !waitingForTools else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = localized("Choose MKV/MP4/M2TS/TS videos or folders")
        if panel.runModal() == .OK { dropInputs(panel.urls) }
    }
    func chooseAuxiliary(for source: URL, hevc: Bool) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = !hevc
        panel.message = hevc ? localized("Choose a raw HEVC file (.hevc)") : localized("Choose additional .srt files")
        if panel.runModal() == .OK {
            let allowed = hevc ? ["hevc"] : ["srt"]
            guard panel.urls.allSatisfy({ allowed.contains($0.pathExtension.lowercased()) }) else {
                error = hevc ? localized("Choose a .hevc file.") : localized("Choose .srt files."); return
            }
            dropInputs(panel.urls, onto: source)
        }
    }
    func chooseDirectory(temp: Bool) {
        let current = temp ? try? remux.directories.workingDirectory : remux.directories.outputDirectory ?? remux.items.first?.url.deletingLastPathComponent()
        if let url = NSOpenPanel.chooseDirectory(from: current) {
            if temp { remux.tempPath = url.path }
            else { remux.outputPath = url.path }
        }
    }
    func cancel() { status = localized("Cancelling reading…"); runner?.cancel() }
    func finish(_ completed: ToolRunner? = nil) {
        guard completed == nil || runner === completed else { return }
        busy = false; readingMetadata = false; runner = nil
    }
    func saveSettings() async {
        guard !checkingTools else { return }
        showSettingsNotice(nil)
        settingsSaveError = nil
        let keptUnreadableFile: Bool
        do { keptUnreadableFile = try persistSettings(configuration) }
        catch { settingsSaveError = error.localizedDescription; return }
        await reloadTools()
        toolDiscoveryRevision += 1
        if toolError == nil {
            showSettingsNotice(keptUnreadableFile ? localized("Settings saved. The unreadable file was kept as config.json.bak.") : localized("Settings saved"))
        }
    }
    func saveWatcherDefaults(_ options: WatcherOptions) throws {
        var saved = try Configuration.load()
        saved.watcher = options
        try persistSettings(saved)
        configuration.watcher = options
    }
    /// Returns whether an existing file that could not be read was kept as a copy.
    @discardableResult private func persistSettings(_ value: Configuration) throws -> Bool {
        let file = Configuration.defaultURL
        let unreadable = (try? Configuration.load()) == nil ? try Data(contentsOf: file) : nil
        try unreadable?.write(to: file.appendingPathExtension("bak"), options: .atomic)
        try value.save()
        savedConfiguration = value
        settingsReloadError = nil
        return unreadable != nil
    }
    /// Uses the first valid settings, also when they are corrected after launch. The directory then stays until relaunch.
    private func configureStorage() {
        guard !storageReady else { return }
        do {
            try AppDataStorage.configure(configuration.storage.appDataDirectories)
            storageReady = true; storageSetupError = nil
        } catch { storageSetupError = error }
    }
    private func reloadTools() async {
        configureStorage()
        if let storageSetupError { toolError = storageSetupError.localizedDescription; return }
        let id = UUID(), runner = ToolRunner(), previous = tools, configuration = configuration
        checkingTools = true
        lightRunners[id] = runner
        defer { checkingTools = false; lightRunners[id] = nil }
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                let resolved = try Tools(configuration: configuration)
                if let previous, previous.hasSameExecutables(as: resolved) { return previous }
                try resolved.validateFFmpegTools(runner: runner)
                return resolved
            }
        }.value
        guard !isShuttingDown else { return }
        switch result {
        case .success(let resolved):
            toolError = nil
            if tools === resolved { return }
            tools = resolved
        case .failure(let failure): toolError = failure.localizedDescription; tools = nil
        }
        inspector = nil; rpuService = nil
        rpuRevision += 1
    }
    func openConfig() {
        do {
            if !FileManager.default.fileExists(atPath: Configuration.defaultURL.path) { try persistSettings(configuration) }
            NSWorkspace.shared.open(Configuration.defaultURL)
        } catch { settingsSaveError = error.localizedDescription }
    }
    func reloadSettings() async {
        guard !checkingTools else { return }
        defer { toolDiscoveryRevision += 1 }
        showSettingsNotice(nil)
        settingsSaveError = nil
        do {
            let saved = try Configuration.load()
            configuration = saved
            savedConfiguration = saved
        } catch {
            savedConfiguration = nil
            settingsReloadError = error.localizedDescription
            return
        }
        settingsReloadError = nil
        let previousTools = tools
        await reloadTools()
        if let previousTools, previousTools === tools { rpuRevision += 1 }
        if toolError == nil { showSettingsNotice(localized("Settings loaded")) }
    }
    private func showSettingsNotice(_ text: String?) {
        settingsNoticeTimer?.cancel()
        settingsNoticeTimer = nil
        settingsNotice = text
        guard text != nil else { return }
        settingsNoticeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.settingsNotice = nil; self?.settingsNoticeTimer = nil }
        }
    }
    func inspectorFor(_ tools: Tools, temp: URL) -> Inspector {
        if let inspector, inspector.tools === tools, inspector.temp.path == temp.path { return inspector }
        let value = Inspector(tools: tools, temp: temp)
        inspector = value
        return value
    }
    func rpuServiceFor(_ tools: Tools, temp: URL) -> RPUService {
        if let rpuService, rpuService.tools === tools, rpuService.temp.path == temp.path { return rpuService }
        let value = RPUService(tools: tools, temp: temp, configuration: configuration) { [weak self] in
            Task { @MainActor in self?.rpuRevision += 1 }
        }
        rpuService = value
        return value
    }
    func matchesRPUSettings(_ service: RPUService) -> Bool {
        service.tools === tools && service.configuration.rpuLocation == configuration.rpuLocation
            && service.configuration.findRPUInOutput == configuration.findRPUInOutput
            && service.configuration.findRPUAtSource == configuration.findRPUAtSource
    }
    private func protectedInputs(_ queue: JobQueue) -> [URL] {
        lightInputs.values.flatMap { $0 }
            + queue.jobs.filter { $0.status.active || $0.status == .waiting }.flatMap { [$0.input] + $0.task.sources }
    }
    func cleanAppData(queue: JobQueue, startup: Bool = false) {
        if startup {
            guard !startupDataCleanupStarted else { return }
            startupDataCleanupStarted = true
            // A config that failed to load may have disabled this cleanup.
            guard savedConfiguration != nil, configuration.storage.cleanAppDataOnStartup else { return }
        }
        guard !cleaningAppData else { return }
        appDataCleanupFailed = true
        if let storageSetupError { appDataCleanupStatus = storageSetupError.localizedDescription; return }
        let protected = protectedInputs(queue)
        let include = configuration.storage.includeRecoveryRecords
        let cutoff = startup ? Date(timeIntervalSinceNow: -7 * 86400) : nil
        cleaningAppData = true; appDataCleanupStatus = nil
        Task {
            let result = await Task.detached { Result { try AppDataStorage.clean(includeRecovery: include, olderThan: cutoff, protecting: protected) } }.value
            cleaningAppData = false
            inspector = nil; rpuService = nil; rpuRevision += 1
            remux.planningRevision += 1
            switch result {
            case .success(let report):
                appDataCleanupFailed = false
                appDataCleanupStatus = localized("Data groups removed: \(report.removed) · In use or retained: \(report.skipped)")
            case .failure(let failure): appDataCleanupStatus = failure.localizedDescription
            }
        }
    }
    func cleanTemp(queue: JobQueue, expectedRoot: URL, workspace: WorkspaceDirectories? = nil) {
        guard !cleaningTemp else { return }
        tempCleanupFailed = true
        let root: URL
        do { root = try workspace?.workingDirectory ?? directories.workingDirectory }
        catch { tempCleanupStatus = error.localizedDescription; return }
        guard root.path == expectedRoot.path else {
            tempCleanupStatus = localized("Working directory changed. Check the active path and try again."); return
        }
        let protected = protectedInputs(queue)
        if busy { tempCleanupStatus = localized("Wait for metadata reading to finish."); return }
        cleaningTemp = true; tempCleanupStatus = nil
        Task {
            let result = await Task.detached { Result { try TemporaryStorage.clean(root, protecting: protected) } }.value
            cleaningTemp = false
            // A failed cleanup may already have removed some source directories.
            inspector = nil; rpuService = nil; session.discardMissingTemporarySources(in: root); tempCleanupGeneration += 1
            switch result {
            case .success(let report):
                tempCleanupFailed = false
                tempCleanupStatus = localized("Source directories removed: \(report.removed) · In use: \(report.skipped)")
            case .failure(let failure): tempCleanupStatus = failure.localizedDescription
            }
            tempCleanupStatus = tempCleanupStatus.map { $0 + "\n" + root.path }
        }
    }
    func beginShutdown() {
        isShuttingDown = true
        cancel()
        cancelLightOperations()
    }
    func cancelLightOperations() {
        analysis.cancel()
        for runner in lightRunners.values { runner.cancel() }
    }
}
