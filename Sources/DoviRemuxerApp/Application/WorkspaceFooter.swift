import SwiftUI
import DoviRemuxerCore

/// Reads the models itself, so progress, messages and planning do not update the whole window.
struct WorkspaceFooter: View {
    @Bindable var model: RemuxModel
    @Bindable var queue: JobQueue
    @Binding var section: AppSection
    @Binding var auxiliaryNavigation: AuxiliaryNavigation
    let models: WorkspaceModels
    let cleanupStatus: String?
    @State private var heldError = HeldValue<String>()
    @State private var dismissals = 0
    @State private var settled = SettledStatus()
    private var info: InfoModel { models.info }
    private var comparison: InfoModel { models.comparison }
    private var subtitles: SubtitleModel { models.subtitles }
    private var export: ExportModel { models.export }
    private var hybrid: HybridModel { models.hybrid }
    private var watcher: WatcherModel { models.watcher }

    var body: some View {
        let display = section == .remux ? model.remux.displayPlanning : nil
        let actions = cancellationActions
        let planning = section == .hybrid ? hybrid.displayPlanning : nil
        let validationError = validationError(display, hybrid: planning)
        var currentFeedback = feedback(validationError)
        // A repeated preview clears its error and often reports it again.
        currentFeedback.error = heldError(currentFeedback.error, for: "\(section) \(activeInfo.tab) \(dismissals)")
        let busy = !actions.isEmpty || section == .settings && model.checkingTools
        return HStack(spacing: 12) {
            DelayedActivity(active: busy) { visible in
                let status = settled(currentFeedback.status, for: "\(section) \(activeInfo.tab)", busy: busy && !visible && queue.operations.isEmpty)
                HStack(spacing: 12) {
                    // Jobs can be stopped from the start. Short reads would only move the text.
                    if visible || !queue.operations.isEmpty { CancellationControls(actions: actions) }
                    VStack(alignment: .leading, spacing: 4) {
                        if let job = queue.active {
                            ActiveJobProgress(job: job)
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
                                } else if !status.isEmpty { Text(status.withoutFinalPeriod) }
                                if section == .hybrid, hybrid.previewCancelled, !hybrid.canResume {
                                    Button(localized("Retry")) { Task { await hybrid.retryPreview(context: model) } }.controlSize(.small)
                                }
                            }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !actions.isEmpty, queue.active == nil { ActivityIndicator(active: true) }
            footerControls(display, hybrid: planning)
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
                        Text(verbatim: "\(queue.completedCount)/\(queue.jobs.count)")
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
    private var showsCheckFeedback: Bool { info.tab == .check && !info.scanning }
    private func feedback(_ validationError: String?) -> (status: String, error: String?) {
        if model.waitingForTools || section == .settings && model.checkingTools {
            return (localized("Checking tools…"), nil)
        }
        let current: (status: String, error: String?) = switch section {
        case .remux: (model.status, model.error)
        case .info: showsCheckFeedback ? (info.check.status, info.check.error) : (info.status, info.visibleError)
        case .comparison: (comparison.status, comparison.error)
        case .subtitles:
            (subtitles.isGrouping && !subtitles.busy && !subtitles.scanning && !subtitles.anyLoading
                ? localized("Grouping subtitles…") : subtitles.status, subtitles.error)
        case .export: (export.noOutputs(planning: export.displayPlanning) ? localized("No outputs to export.") : export.status, export.error)
        case .hybrid:
            if hybrid.base != nil && hybrid.rpuSource == nil { (localized("Choose an RPU source"), hybrid.error) }
            else if hybrid.canResume && queue.active == nil { (localized("Ready to resume from a working file"), hybrid.error) }
            else { (hybrid.previewCancelled ? localized("Analysis cancelled") : hybrid.status, hybrid.error) }
        case .watcher: (watcher.status, watcher.error)
        case .settings: (model.settingsNotice ?? queueStatus, nil)
        case .queue: (queueStatus, nil)
        }
        let shared = [.remux, .export, .hybrid, .info].contains(section) && model.analysis.busy
        let status = current.status.isEmpty ? queue.submissionMessage(in: section) ?? "" : current.status
        return (cleanupStatus ?? (shared ? model.analysis.status : status), current.error ?? validationError)
    }
    private var queueStatus: String { localized("Jobs: \(queue.jobs.count) · Waiting: \(queue.waitingCount)") }
    private func validationError(_ display: RemuxWorkspace.DisplayPlanning?, hybrid planning: HybridModel.DisplayPlanning?) -> String? {
        let toolError = model.tools == nil ? model.toolError : nil
        return switch section {
        case .remux: display?.settingsError?.localizedDescription ?? toolError
        case .export: export.displayPlanning?.settingsError?.localizedDescription ?? toolError
        case .hybrid:
            hybrid.dualTrackIssue ?? (hybrid.rpuSource == nil || hybrid.waitsForMetadata ? nil : planning?.validationError) ?? toolError
        default: nil
        }
    }
    private func dismissError() {
        dismissals += 1
        switch section {
        case .remux: model.error = nil
        case .subtitles: subtitles.error = nil
        case .export: export.error = nil
        case .hybrid: hybrid.error = nil
        case .watcher: watcher.error = nil
        case .info, .comparison, .queue, .settings: break
        }
    }
    @ViewBuilder private func footerControls(_ display: RemuxWorkspace.DisplayPlanning?, hybrid planning: HybridModel.DisplayPlanning?) -> some View {
        switch section {
        case .remux:
            if let display {
                submissionButton(enabled: model.canRun(using: display, planningPending: !display.commandsReady), submitting: model.preparingSubmission,
                                 allocations: display.result?.allocations ?? [], action: submit)
            }
        case .export:
            let planning = export.displayPlanning
            submissionButton(enabled: export.canRun(tools: model.tools, planning: planning), submitting: export.submitting, allocations: planning?.allocations ?? []) {
                export.submit(context: model, queue: queue)
            }
        case .hybrid:
            if let planning {
                submissionButton(enabled: hybrid.canRun(context: model, planning: planning), submitting: hybrid.submitting, allocations: planning.allocations, warning: hybrid.workingWarning) {
                    Task { await hybrid.submitWhenReady(context: model, queue: queue) }
                }
            }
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
    private func submissionButton(enabled: Bool, submitting: Bool, allocations: [DiskAllocation], warning: String? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            DiskSpaceIndicator(allocations: allocations)
            if let warning {
                WarningIcon(text: warning).font(.system(size: 14))
            }
            Button(queue.hasWork ? localized("Add to queue") : localized("Run / resume"), systemImage: queue.hasWork ? "plus" : "play.fill") {
                // The keyboard shortcut leaves the edited field active. Save its value before reading the settings.
                guard NSApp.keyWindow?.makeFirstResponder(nil) != false else { return }
                Task { action() }
            }
                // A click shows at once. A plan that is only being updated does not.
                .buttonStyle(.hoverProminent).disabled(submitting).steadyDisabled(!enabled, blocksClicks: false).keyboardShortcut(.return, modifiers: .command)
        }
    }
    private func submit() {
        guard model.canPrepareRemux else { return }
        Task {
            do {
                try await model.enqueueRemux(queue: queue)
            } catch is CancellationError { model.error = nil; model.status = localized("Input reading cancelled") }
            catch { model.error = error.localizedDescription }
        }
    }
}

/// Short work keeps the previous status instead of flashing its own.
@MainActor private final class SettledStatus {
    private var last: (key: String, status: String)?
    func callAsFunction(_ status: String, for key: String, busy: Bool) -> String {
        if busy, let last, last.key == key { return last.status }
        last = (key, status); return status
    }
}

private struct ActiveJobProgress: View {
    let job: QueuedJob

    var body: some View {
        HStack(spacing: 6) {
            ActivityIndicator(active: true)
            Text(job.input.lastPathComponent).truncationMode(.middle)
            HStack(spacing: 5) {
                Text(job.status == .stopping ? job.status.title : job.stage)
                if let progress = job.progress, progress.stage == job.stage, job.status == .running {
                    if let phase = progress.phase { Text("(\(phase))") }
                    if let percent = progress.percent { Text("\(percent)%") }
                    if progress.remaining != nil {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let remaining = progress.remainingSeconds(at: ProcessInfo.processInfo.systemUptime) ?? 0
                            Text("~" + Duration.seconds(remaining).formatted(.time(pattern: remaining >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                        }
                    }
                }
            }.monospacedDigit().layoutPriority(1)
        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }
}
