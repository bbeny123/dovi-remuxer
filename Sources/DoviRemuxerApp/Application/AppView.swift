import SwiftUI
import DoviRemuxerCore

enum AppSection: CaseIterable {
    case remux, hybrid, export, info, comparison, subtitles, watcher, queue, settings
    var symbol: String {
        switch self {
        case .remux: "film.stack"
        case .hybrid: "square.3.layers.3d"
        case .export: "square.and.arrow.up"
        case .info: "doc.text.magnifyingglass"
        case .comparison: "equal.square"
        case .subtitles: "captions.bubble"
        case .watcher: "eye"
        case .queue: "list.bullet.rectangle"
        case .settings: "gearshape"
        }
    }

    var title: String {
        switch self {
        case .remux: localized("Remux")
        case .hybrid: localized("Hybrid")
        case .export: localized("Export")
        case .info: localized("Info")
        case .comparison: localized("RPU Compare")
        case .subtitles: localized("Subtitles")
        case .watcher: localized("Watcher")
        case .queue: localized("Queue")
        case .settings: localized("Settings")
        }
    }
}
struct AuxiliaryNavigation {
    private(set) var returnSection = AppSection.remux

    mutating func leave(_ section: AppSection) {
        if section != .queue && section != .settings { returnSection = section }
    }
    mutating func toggle(_ destination: AppSection, from current: AppSection) -> AppSection {
        leave(current)
        return current == destination ? returnSection : destination
    }
}
enum LogSelection: Hashable { case current, inspection, job(UUID) }

struct AppView: View {
    @Bindable var model: RemuxModel
    @Bindable var queue: JobQueue
    @Binding var section: AppSection
    @State private var logSelection = LogSelection.current
    @State private var logCollapsed: Bool
    @State private var logHeight: SplitPaneSize
    @State private var logFollowMode = LogFollowMode.following
    @State private var auxiliaryNavigation = AuxiliaryNavigation()
    @State private var models: WorkspaceModels
    @State private var tabs = KeptTabViews<AppSection>()
    @State private var screens = KeptTabViews<Bool>()
    private var info: InfoModel { models.info }
    private var comparison: InfoModel { models.comparison }
    private var subtitles: SubtitleModel { models.subtitles }
    private var export: ExportModel { models.export }
    private var hybrid: HybridModel { models.hybrid }
    private var watcher: WatcherModel { models.watcher }
    @State private var cleanupNotice: String?
    @State private var cleanupStatus: String?
    @State private var pendingCleanup: CleanupAction?
    @State private var cleanupRoot: URL?
    @State private var cleanupWorkspace: WorkspaceDirectories?
    @State private var runningCleanup: CleanupAction?

    init(model: RemuxModel, queue: JobQueue, section: Binding<AppSection>, info: InfoModel? = nil, comparison: InfoModel? = nil, subtitles: SubtitleModel? = nil, export: ExportModel? = nil, hybrid: HybridModel? = nil, watcher: WatcherModel? = nil) {
        self.model = model; self.queue = queue; _section = section
        _logCollapsed = State(initialValue: model.configuration.logCollapsed)
        _logHeight = State(initialValue: SplitPaneSize(model.configuration.logHeight))
        _models = State(initialValue: WorkspaceModels(model: model, info: info, comparison: comparison,
                                                      subtitles: subtitles, export: export, hybrid: hybrid, watcher: watcher))
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            // Settings replaces the log too. Keep both screens so that neither is created again.
            KeptTabs(views: screens, selection: section == .settings) {
                if section == .settings {
                    SettingsView(model: model, cleanTemp: { requestCleanup(.working) }, cleanAppData: { requestCleanup(.data) })
                } else {
                    VSplitView {
                        // Keep the native split pane in place while switching workspaces.
                        KeptTabs(views: tabs, selection: section) { content }
                            .frame(minHeight: section == .info || section == .subtitles ? 220 : 160).layoutPriority(1)
                        SharedLogPanel(model: model, queue: queue, selection: $logSelection, collapsed: $logCollapsed, followMode: $logFollowMode)
                            .background(RememberSplitPaneSize(size: logHeight, isVertical: false, trailing: true, minimum: 72, collapsed: logCollapsed))
                            .frame(minHeight: logCollapsed ? 34 : 72, idealHeight: logCollapsed ? 34 : logHeight.value, maxHeight: logCollapsed ? 34 : nil)
                    }
                }
            }
            Divider()
            footer
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in section == .remux && model.dropInputs(urls) }
    }
    private var configuredWorkspace: some View {
        workspace
        .background(.background)
        .buttonStyle(.hoverBordered)
        .onAppear { export.queue = queue; model.remux.queue = queue; synchronizeSharedSources(); queue.session = model.session; connectDelegate() }
        .onDisappear { watcher.stop() }
        .task { model.cleanAppData(queue: queue, startup: true) }
        .onChange(of: [hybrid.outputPath, hybrid.tempPath]) { hybrid.invalidate() }
        .onChange(of: hybrid.createSubfolder) { hybrid.invalidate() }
        .onChange(of: model.configuration.searchSubfoldersIfEmpty) { _, value in model.session.searchSubfoldersIfEmpty = value }
        .onChange(of: model.configuration.keepYear) { _, value in export.options.keepYear = value }
        .onChange(of: model.configuration.folderSearchLevels) { _, value in model.session.folderSearchLevels = value }
    }
    // Keep cache-only checks current even when the Check view is absent.
    private var workspaceWithChecks: some View {
        configuredWorkspace
        .onChange(of: model.configuration.checkOptions) { refreshChecks() }
        .onChange(of: model.rpuRevision) { refreshChecks() }
        .onChange(of: model.analysis.busy) { if !model.analysis.busy { refreshChecks() } }
        .onChange(of: info.check.requestRevision) { refreshChecks() }
        .onChange(of: info.check.busy) { if !info.check.busy { refreshChecks() } }
        .onChange(of: model.directories.info.outputPath) { refreshChecks() }
        .onChange(of: model.directories.info.workingPath) { refreshChecks() }
    }
    private var workspaceWithCleanup: some View {
        workspaceWithChecks
        .alert(pendingCleanup?.title ?? "", isPresented: Binding(get: { pendingCleanup != nil }, set: { if !$0 { pendingCleanup = nil } }), presenting: pendingCleanup) { action in
            Button(action.title, role: .destructive) { performCleanup(action) }
            Button(localized("Cancel"), role: .cancel) {}
        } message: { action in
            Text(cleanupDescription(action))
        }
        .onChange(of: model.cleaningTemp) { finishCleanup() }
        .onChange(of: model.cleaningAppData) { finishCleanup() }
        .alert(localized("Cleanup"), isPresented: Binding(get: { cleanupNotice != nil }, set: { if !$0 { cleanupNotice = nil } })) {
            Button(localized("OK")) { cleanupNotice = nil }
        } message: { Text(cleanupNotice ?? "") }
        .task(id: cleanupStatus) {
            guard cleanupStatus != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { cleanupStatus = nil }
        }
    }
    var body: some View {
        workspaceWithCleanup
        .background(WindowTitlebar(leading: AnyView(mainNavigation), trailing: AnyView(titlebarActions)))
        // A remove and re-add can leave the same list between view updates.
        .onChange(of: model.session.sourcesRevision) { synchronizeSharedSources() }
        .onChange(of: info.reimportRevision) { synchronizeAnalysis() }
        .onChange(of: reportPreferences) { synchronizeAnalysis() }
        .onChange(of: section) { previous, _ in auxiliaryNavigation.leave(previous); synchronizeAnalysis() }
        .onChange(of: info.tab) { synchronizeAnalysis() }
        .onChange(of: info.showingFrame) { if section == .info { synchronizeAnalysis() } }
        .onChange(of: model.tools.map { ObjectIdentifier($0) }) { synchronizeSharedSources() }
        .onChange(of: model.analysis.revision) {
            model.inheritRemuxInputs(analysisIsCurrent: true)
            export.inherit(model, analysisIsCurrent: true)
            hybrid.inherit(model)
        }
        .onChange(of: hybrid.busy) { if !hybrid.busy { synchronizeHybridSources() } }
        .onChange(of: model.configuration.copyExternalSRT) { _, copy in
            model.remux.copyExternalSRT = copy
            hybrid.options.remux.copyExternalSRT = copy
        }
        .onChange(of: model.configuration.skipCommentary) { _, rules in
            model.remux.skipCommentary = rules
            export.options.skipCommentary = rules
        }
        .onChange(of: model.configuration.l5Settings) { _, settings in
            hybrid.applyL5DetectionSettings(settings)
        }
        .onChange(of: model.tempCleanupGeneration) { _, _ in
            comparison.invalidateTemporaryResults(); info.invalidateTemporaryResults(); hybrid.invalidate()
            refreshChecks()
        }
        .onChange(of: queue.jobs.map(\.id)) { _, ids in
            if case .job(let id) = logSelection, !ids.contains(id) { logSelection = .current }
        }
    }

    private var mainNavigation: some View {
        NavigationGroup(items: [.remux, .export, .hybrid, .info], section: $section)
            .padding(.leading, 10).fixedSize()
    }

    private var titlebarActions: some View {
        HStack(spacing: 6) {
            NavigationGroup(items: [.comparison, .subtitles, .watcher], section: $section)
            NavigationSeparator().padding(.horizontal, 3)
            cleanupMenu
            SubfoldersButton(recursive: Binding(get: { model.session.recursive }, set: { model.session.recursive = $0 }))
            settingsButton
        }.padding(.trailing, 10).fixedSize()
    }

    private enum CleanupAction {
        case inputs, reset, working, data, both, all
        var title: String {
            switch self {
            case .inputs: localized("Clear All Inputs")
            case .reset: localized("Reset Session")
            case .working: localized("Clean Working Files")
            case .data: localized("Clean App Data")
            case .both: localized("Clean Working Files & App Data")
            case .all: localized("Reset & Clean All")
            }
        }
        var clearsInputs: Bool { self == .inputs || self == .reset || self == .all }
        var workingFiles: Bool { self == .working || self == .both || self == .all }
        var appData: Bool { self == .data || self == .both || self == .all }
    }

    private var canReset: Bool {
        !model.busy && !model.preparingSubmission && !export.busy && !hybrid.busy
            && !info.busy && !comparison.busy && !info.scanning && !comparison.scanning && !subtitles.scanning
    }

    private var cleanupMenu: some View {
        Menu {
            ForEach([CleanupAction.inputs, .reset], id: \.self) { action in
                Button(action.title) { requestCleanup(action) }.disabled(!canReset)
            }
            Divider()
            ForEach([CleanupAction.working, .data, .both, .all], id: \.self) { action in
                Button(model.configuration.confirmCleanup ? action.title + "…" : action.title) {
                    requestCleanup(action)
                }.disabled(action.clearsInputs ? !canReset : action.workingFiles && model.busy)
            }
        } label: {
            Image(systemName: "eraser")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 26, height: 29).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .iconHover(.secondary).fixedSize()
        .disabled(model.cleaningTemp || model.cleaningAppData)
        .help(localized("Cleanup")).accessibilityLabel(localized("Cleanup"))
    }

    private func requestCleanup(_ action: CleanupAction) {
        do {
            cleanupWorkspace = switch section {
            case .remux: model.directories.remux
            case .export: model.directories.export
            case .hybrid: model.directories.hybrid
            case .info, .comparison: model.directories.info
            default: nil
            }
            cleanupRoot = action.workingFiles ? try cleanupWorkspace?.workingDirectory ?? model.directories.workingDirectory : nil
            if model.configuration.confirmCleanup { pendingCleanup = action } else { performCleanup(action) }
        } catch { cleanupNotice = error.localizedDescription }
    }

    private func cleanupDescription(_ action: CleanupAction) -> String {
        switch action {
        case .inputs: return localized("Clear inputs and unsaved edits in all tabs and stop Watcher? Session settings and queue jobs will be kept.")
        case .reset: return resetDescription
        default:
            var lines = [localized("Active and queued jobs are protected.")]
            if action.clearsInputs { lines.insert(resetDescription, at: 0) }
            if action.workingFiles, let cleanupRoot { lines.append(cleanupRoot.path) }
            if action.appData {
                lines.append(AppDataStorage.root.path)
                if model.configuration.storage.includeRecoveryRecords {
                    lines.append(localized("Recovery records will also be removed. You may lose the ability to resume jobs."))
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    private var resetDescription: String {
        localized("Clear inputs and unsaved edits, stop Watcher and restore session defaults? Queue jobs and saved settings will be kept.")
    }

    private func performCleanup(_ action: CleanupAction) {
        guard !action.clearsInputs || canReset else { return }
        cleanupStatus = nil
        // Start cleaning first: a reset may change the active working directory.
        if action.workingFiles || action.appData { runningCleanup = action }
        if action.workingFiles, let cleanupRoot {
            model.cleanTemp(queue: queue, expectedRoot: cleanupRoot, workspace: cleanupWorkspace)
        }
        if action.appData { model.cleanAppData(queue: queue) }
        if action.clearsInputs {
            models.clear(model: model, queue: queue, reset: action != .inputs)
            tabs.removeAll()
            connectDelegate()
            synchronizeSharedSources()
        }
        finishCleanup()
    }

    private func connectDelegate() {
        let delegate = NSApp.delegate as? AppDelegate
        delegate?.watcher = watcher
        delegate?.subtitles = subtitles
    }

    private func finishCleanup() {
        guard let action = runningCleanup, !model.cleaningTemp, !model.cleaningAppData else { return }
        runningCleanup = nil
        let results = [action.workingFiles ? model.tempCleanupStatus : nil, action.appData ? model.appDataCleanupStatus : nil].compactMap { $0 }
        let failed = action.workingFiles && model.tempCleanupFailed || action.appData && model.appDataCleanupFailed
        if model.configuration.confirmCleanup || failed { cleanupNotice = results.joined(separator: "\n") }
        else { cleanupStatus = results.joined(separator: " · ").replacingOccurrences(of: "\n", with: " · ") }
    }

    private var footer: some View {
        WorkspaceFooter(model: model, queue: queue, section: $section, auxiliaryNavigation: $auxiliaryNavigation, models: models, cleanupStatus: cleanupStatus)
    }
    @ViewBuilder private var content: some View {
        switch section {
        case .remux: RemuxView(model: model)
        case .hybrid: HybridView(hybrid: hybrid, context: model, queue: queue)
        case .export: ExportView(export: export, context: model)
        case .watcher: WatcherView(watcher: watcher, context: model)
        case .info: InfoView(info: info, context: model, queue: queue, openSubtitles: { urls in
            guard subtitles.acceptDrop(urls, session: model.session) else { return false }
            section = .subtitles; return true
        })
        case .comparison: RPUComparisonView(info: comparison, context: model, queue: queue)
        case .subtitles: SubtitleView(model: subtitles, context: model)
        case .queue: QueueView(queue: queue, selection: $logSelection)
        case .settings: EmptyView()
        }
    }
    private var settingsButton: some View {
        Button { section = auxiliaryNavigation.toggle(.settings, from: section) } label: {
            Image(systemName: AppSection.settings.symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 26, height: 29).contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover(section == .settings ? .accentColor : .secondary)
        .accessibilityLabel(localized("Settings"))
        .help(localized("Settings"))
        .accessibilityAddTraits(section == .settings ? .isSelected : [])
    }
    private func synchronizeSharedSources() {
        model.synchronizeRemuxInputs(expandSingle: section == .remux)
        export.synchronizeSources(model, expandSingle: section == .export)
        synchronizeHybridSources()
        info.inherit(model.session)
        synchronizeAnalysis()
    }
    private var reportPreferences: [URL] {
        let local = section == .hybrid ? [hybrid.base, hybrid.donor] : section == .info && info.tab == .l5 ? [info.captureSource] : []
        var seen = Set<URL>()
        return (info.analysisInputs + local.compactMap { $0 }).filter { seen.insert($0).inserted }
    }
    private func synchronizeAnalysis() {
        model.analysis.synchronize(model, preferred: reportPreferences,
                                   loadAllReports: section == .info && info.tab == .information && !info.showingFrame)
        refreshChecks()
    }
    private func refreshChecks() {
        info.check.refresh(info.comparisonSources, context: model)
    }
    private func synchronizeHybridSources() {
        if section == .hybrid { hybrid.inherit(model, deferredOnly: true) }
        else { hybrid.synchronizeSources(model) }
    }
}

private struct NavigationGroup: View {
    let items: [AppSection]
    @Binding var section: AppSection
    @State private var hoveredSection: AppSection?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                if item != items.first {
                    NavigationSeparator()
                }
                Button { section = item } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol).font(.system(size: 16, weight: .medium)).frame(width: 18)
                        Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: 92)
                    .frame(height: 29)
                    .contentShape(Rectangle())
                    .foregroundStyle(section == item || hoveredSection == item ? Color.primary : Color.secondary)
                    .background(section == item ? Color.accentColor.opacity(0.2) : hoveredSection == item ? Color.primary.opacity(0.06) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))

                }
                .buttonStyle(.plain).accessibilityLabel(item.title)
                .help(item.title)
                .accessibilityAddTraits(section == item ? .isSelected : [])
                .onHover { hovering in
                    if hovering { hoveredSection = item }
                    else if hoveredSection == item { hoveredSection = nil }
                }
            }
        }
    }
}

private struct NavigationSeparator: View {
    var body: some View {
        Rectangle().fill(.secondary.opacity(0.22)).frame(width: 1, height: 16)
            .accessibilityHidden(true)
    }
}
