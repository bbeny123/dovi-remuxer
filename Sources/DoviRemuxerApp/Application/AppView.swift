import SwiftUI
import DoviRemuxerCore

enum AppSection: String, CaseIterable {
    case remux = "Remux", hybrid = "Hybrid", export = "Export", info = "Info", comparison = "RPU Compare", subtitles = "Subtitles", watcher = "Watcher", queue = "Queue", settings = "Settings"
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

    mutating func toggle(_ destination: AppSection, from current: AppSection) -> AppSection {
        if current != .queue && current != .settings { returnSection = current }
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
    @State private var logHeight = SplitPaneSize(250)
    @State private var logFollowMode = LogFollowMode.following
    @State private var hoveredSection: AppSection?
    @State private var auxiliaryNavigation = AuxiliaryNavigation()
    @State private var info: InfoModel
    @State private var comparison: InfoModel
    @State private var subtitles: SubtitleModel
    @State private var export: ExportModel
    @State private var hybrid: HybridModel
    @State private var watcher: WatcherModel

    init(model: RemuxModel, queue: JobQueue, section: Binding<AppSection>, info: InfoModel? = nil, comparison: InfoModel? = nil, subtitles: SubtitleModel? = nil, export: ExportModel? = nil, hybrid: HybridModel? = nil, watcher: WatcherModel? = nil) {
        self.model = model; self.queue = queue; _section = section
        export?.directories = model.directories.export; hybrid?.directories = model.directories.hybrid
        _info = State(initialValue: info ?? InfoModel(configuration: model.configuration))
        _comparison = State(initialValue: comparison ?? InfoModel(configuration: model.configuration, comparison: true))
        _subtitles = State(initialValue: subtitles ?? SubtitleModel(configuration: model.configuration))
        _logCollapsed = State(initialValue: model.configuration.logCollapsed)
        _export = State(initialValue: export ?? ExportModel(configuration: model.configuration, directories: model.directories.export))
        _hybrid = State(initialValue: hybrid ?? HybridModel(configuration: model.configuration, directories: model.directories.hybrid))
        _watcher = State(initialValue: watcher ?? WatcherModel(configuration: model.configuration))
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            if section == .settings {
                SettingsView(model: model, cleanTemp: { model.cleanTemp(queue: queue, expectedRoot: $0) }, cleanAppData: { model.cleanAppData(queue: queue) })
                Divider()
                footer
            } else {
                VStack(spacing: 0) {
                    VSplitView {
                        // Keep the native split pane in place while switching workspaces.
                        VStack(spacing: 0) { content }
                            .frame(minHeight: section == .info || section == .subtitles ? 220 : 160).layoutPriority(1)
                        SharedLogPanel(model: model, queue: queue, selection: $logSelection, collapsed: $logCollapsed, followMode: $logFollowMode)
                            .background(RememberSplitPaneSize(size: logHeight, isVertical: false, trailing: true, minimum: 72))
                            .frame(minHeight: logCollapsed ? 34 : 72, idealHeight: logCollapsed ? 34 : 250, maxHeight: logCollapsed ? 34 : nil)
                    }
                    Divider()
                    footer
                }
                .contentShape(Rectangle())
                .dropDestination(for: URL.self) { urls, _ in section == .remux && model.dropInputs(urls) }
            }
        }
    }
    private var configuredWorkspace: some View {
        workspace
        .background(.background)
        .buttonStyle(.hoverBordered)
        .onAppear { export.queue = queue; model.remux.queue = queue; synchronizeSharedSources(); queue.session = model.session; (NSApp.delegate as? AppDelegate)?.watcher = watcher }
        .onDisappear { watcher.stop() }
        .task { model.cleanAppData(queue: queue, startup: true) }
        .onChange(of: [hybrid.outputPath, hybrid.tempPath]) { hybrid.invalidate() }
        .onChange(of: hybrid.createSubfolder) { hybrid.invalidate() }
        .onChange(of: model.configuration.searchSubfoldersIfEmpty) { _, value in model.session.searchSubfoldersIfEmpty = value }
        .onChange(of: model.configuration.folderSearchLevels) { _, value in model.session.folderSearchLevels = value }
    }
    // Keep cache-only checks current even when the Check view is absent.
    private var workspaceWithChecks: some View {
        configuredWorkspace
        .onChange(of: model.configuration.check) { refreshChecks() }
        .onChange(of: model.rpuRevision) { refreshChecks() }
        .onChange(of: model.analysis.busy) { if !model.analysis.busy { refreshChecks() } }
        .onChange(of: info.check.requestRevision) { refreshChecks() }
        .onChange(of: info.check.busy) { if !info.check.busy { refreshChecks() } }
        .onChange(of: model.directories.info.outputPath) { refreshChecks() }
        .onChange(of: model.directories.info.workingPath) { refreshChecks() }
    }
    var body: some View {
        workspaceWithChecks
        .background(WindowTitlebar(leading: AnyView(mainNavigation), trailing: AnyView(titlebarActions)))
        // A remove and re-add can leave the same list between view updates.
        .onChange(of: model.session.sourcesRevision) { synchronizeSharedSources() }
        .onChange(of: info.reimportRevision) { synchronizeAnalysis() }
        .onChange(of: reportPreferences) { synchronizeAnalysis() }
        .onChange(of: section) { synchronizeAnalysis() }
        .onChange(of: info.tab) { synchronizeAnalysis() }
        .onChange(of: info.showingFrame) { if section == .info { synchronizeAnalysis() } }
        .onChange(of: model.tools.map { ObjectIdentifier($0) }) { synchronizeSharedSources() }
        .onChange(of: model.analysis.revision) {
            model.inheritRemuxInputs()
            export.inherit(model)
            hybrid.inherit(model)
        }
        .onChange(of: hybrid.busy) { if !hybrid.busy { synchronizeHybridSources() } }
        .onChange(of: model.configuration.copyExternalSRT) { _, copy in
            model.remux.copyExternalSRT = copy
            hybrid.options.remux.copyExternalSRT = copy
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
        navigationGroup([.remux, .export, .hybrid, .info])
            .padding(.leading, 10).fixedSize()
    }

    private var titlebarActions: some View {
        HStack(spacing: 6) {
            navigationGroup([.comparison, .subtitles, .watcher])
            navigationSeparator.padding(.horizontal, 3)
            SubfoldersButton(recursive: Binding(get: { model.session.recursive }, set: { setFolderSearch($0) }))
            settingsButton
        }.padding(.trailing, 10).fixedSize()
    }

    private func setFolderSearch(_ recursive: Bool) {
        model.session.recursive = recursive
        switch section {
        case .remux where !model.remux.roots.isEmpty:
            model.dropInputs(model.remux.roots, searchSubfoldersIfEmpty: false)
        case .export where !export.roots.isEmpty:
            export.add(export.roots, context: model, searchSubfoldersIfEmpty: false)
        default: break
        }
    }

    private func navigationGroup(_ items: [AppSection]) -> some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                if item != items.first {
                    navigationSeparator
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
    private var navigationSeparator: some View {
        Rectangle().fill(.secondary.opacity(0.22)).frame(width: 1, height: 16)
            .accessibilityHidden(true)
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
    private var footer: some View {
        let actions = cancellationActions
        let currentFeedback = feedback
        return HStack(spacing: 12) {
            CancellationControls(actions: actions)
            VStack(alignment: .leading, spacing: 4) {
                if let job = queue.active {
                    HStack(spacing: 6) {
                        ActivityIndicator(active: true)
                        Text("\(job.input.lastPathComponent) · \(job.status == .stopping ? job.status.title : job.stage)")
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let error = currentFeedback.error {
                    HStack(spacing: 6) {
                        ErrorMessage(message: error)
                        if currentFeedback.error != validationError, section != .info, section != .comparison {
                            Button(action: dismissError) { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).iconHover(.secondary).help(localized("Dismiss message"))
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        if (section == .info || section == .comparison), !activeInfo.visibleWarnings.isEmpty {
                            Label(activeInfo.visibleWarnings.map(\.withoutFinalPeriod).joined(separator: " · "), systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange).help(activeInfo.visibleWarnings.joined(separator: "\n"))
                        } else { Text(currentFeedback.status.withoutFinalPeriod) }
                    }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !actions.isEmpty, queue.active == nil { ActivityIndicator(active: true) }
            footerControls
            queueButton.fixedSize()
        }.frame(height: 40).padding(.horizontal, 16).padding(.vertical, 10)
    }
    private var activeInfo: InfoModel { section == .comparison ? comparison : info }
    private var queueButton: some View {
        Button { section = auxiliaryNavigation.toggle(.queue, from: section) } label: {
            Image(systemName: AppSection.queue.symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 36)
                .overlay(alignment: .topTrailing) {
                    if !queue.jobs.isEmpty {
                        Text("\(queue.completedCount)/\(queue.jobs.count)")
                            .font(.system(size: 9, weight: .semibold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover(section == .queue ? .accentColor : .secondary)
        .help(localized("Queue · Completed: \(queue.completedCount)/\(queue.jobs.count) · Active: \(queue.active == nil ? 0 : 1) · Waiting: \(queue.waitingCount)"))
        .accessibilityLabel(localized("Queue"))
        .accessibilityValue(localized("Completed: \(queue.completedCount) of \(queue.jobs.count), active: \(queue.active == nil ? 0 : 1), waiting: \(queue.waitingCount)"))
        .accessibilityAddTraits(section == .queue ? .isSelected : [])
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
    private var showsCheckFeedback: Bool { info.tab == .check && !info.scanning }
    private var feedback: (status: String, error: String?) {
        if model.waitingForTools || section == .settings && model.checkingTools {
            return (localized("Checking tools…"), nil)
        }
        let current: (status: String, error: String?) = switch section {
        case .remux: (model.status, model.error)
        case .info: showsCheckFeedback ? (info.check.status, info.check.error) : (info.status, info.error)
        case .comparison: (comparison.status, comparison.error)
        case .subtitles:
            (subtitles.isGrouping && !subtitles.busy && !subtitles.scanning && !subtitles.anyLoading
                ? localized("Grouping subtitles…") : subtitles.status, subtitles.error)
        case .export: (export.noOutputs(planning: export.currentPlanning) ? localized("No outputs to export.") : export.status, export.error)
        case .hybrid: (hybrid.base != nil && hybrid.rpuSource == nil ? localized("Choose an RPU source") : hybrid.status, hybrid.error)
        case .watcher: (watcher.status, watcher.error)
        case .settings: (model.settingsNotice ?? queueStatus, nil)
        case .queue: (queueStatus, nil)
        }
        let shared = [.remux, .export, .hybrid, .info].contains(section) && model.analysis.busy
        return (shared ? model.analysis.status : current.status, current.error ?? validationError)
    }
    private var queueStatus: String { localized("Jobs: \(queue.jobs.count) · Waiting: \(queue.waitingCount)") }
    private var validationError: String? {
        let toolError = model.tools == nil ? localized("Check the tool paths in Settings.") : nil
        return switch section {
        case .remux: model.remux.settingsError?.localizedDescription ?? toolError
        case .export: export.currentPlanning?.settingsError?.localizedDescription ?? toolError
        case .hybrid:
            hybrid.dualTrackIssue ?? (hybrid.rpuSource == nil ? nil : hybrid.validationError) ?? toolError
        default: nil
        }
    }
    private func dismissError() {
        switch section {
        case .remux: model.error = nil
        case .subtitles: subtitles.error = nil
        case .export: export.error = nil
        case .hybrid: hybrid.error = nil
        case .watcher: watcher.error = nil
        case .info, .comparison, .queue, .settings: break
        }
    }
    @ViewBuilder private var footerControls: some View {
        switch section {
        case .remux:
            submissionButton(enabled: model.canRun, allocations: model.remux.diskAllocations, action: submit)
        case .export:
            let planning = export.currentPlanning
            submissionButton(enabled: export.canRun(tools: model.tools, planning: planning), allocations: planning?.allocations ?? []) {
                export.submit(context: model, queue: queue)
            }
        case .hybrid:
            submissionButton(enabled: hybrid.canRun(context: model), allocations: hybrid.diskAllocations, warning: hybrid.workingWarning) { hybrid.submit(context: model, queue: queue) }
        case .info, .comparison, .subtitles, .watcher, .queue, .settings: EmptyView()
        }
    }
    private var cancellationActions: [CancellationAction] {
        var actions = queue.operations.map { operation in
            CancellationAction(id: operation.id.uuidString, title: operation.title,
                detail: operation.jobs.first?.input.lastPathComponent ?? "",
                enabled: operation.jobs.contains { $0.status != .stopping }, cancel: { queue.stopOperation(operation.id) })
        }
        if model.analysis.busy {
            actions.append(CancellationAction(id: "metadata", title: localized("Cancel metadata reading"),
                detail: model.analysis.status, cancel: model.analysis.cancel))
        }
        if model.busy, !model.readingMetadata {
            actions.append(CancellationAction(id: "remux", title: localized("Cancel reading"), detail: AppSection.remux.title, cancel: model.cancel))
        }
        if info.scanning || info.busy {
            actions.append(CancellationAction(id: "info", title: info.scanning ? localized("Cancel reading") : localized("Cancel analysis"),
                detail: AppSection.info.title, cancel: { info.cancel() }))
        }
        if info.check.busy {
            actions.append(CancellationAction(id: "check", title: localized("Cancel check"), detail: localized("Check"), cancel: { info.check.cancel() }))
        }
        if comparison.scanning || comparison.busy {
            actions.append(CancellationAction(id: "comparison", title: localized("Cancel analysis"), detail: AppSection.comparison.title,
                cancel: { comparison.cancel() }))
        }
        if subtitles.busy || subtitles.scanning || subtitles.anyLoading || subtitles.isGrouping {
            actions.append(CancellationAction(id: "subtitles", title: localized("Cancel subtitle work"), detail: AppSection.subtitles.title, cancel: subtitles.cancel))
        }
        if export.busy, !export.readingMetadata {
            actions.append(CancellationAction(id: "export", title: localized("Cancel reading"), detail: AppSection.export.title, cancel: export.cancel))
        }

        if hybrid.scanningSources || hybrid.analyzing || (hybrid.busy && !model.analysis.busy) {
            actions.append(CancellationAction(id: "hybrid", title: localized("Cancel reading"), detail: AppSection.hybrid.title, cancel: { hybrid.cancel(context: model) }))
        }
        if watcher.running {
            actions.append(CancellationAction(id: "watcher", title: localized("Stop watcher"), detail: AppSection.watcher.title, cancel: { watcher.stop() }))
        }
        return actions
    }
    private func submissionButton(enabled: Bool, allocations: [DiskAllocation], warning: String? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            DiskSpaceIndicator(allocations: allocations)
            if let warning {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 14)).foregroundStyle(.orange).fastHelp(warning)
            }
            Button(queue.hasWork ? localized("Add to queue") : localized("Run / resume"), systemImage: queue.hasWork ? "plus" : "play.fill", action: action)
                .buttonStyle(.hoverProminent).disabled(!enabled).keyboardShortcut(.return, modifiers: .command)
        }
    }
    private func submit() {
        Task {
            do {
                try await model.enqueueRemux(queue: queue)
            } catch is CancellationError { model.error = nil; model.status = localized("Input reading cancelled") }
            catch { model.error = error.localizedDescription }
        }
    }
}
