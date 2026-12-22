import AppKit
import SwiftUI
import DoviRemuxerCore

enum LogFollowMode { case following, pausedByScroll, off }

struct SharedLogPanel: View {
    @Bindable var model: RemuxModel
    @Bindable var queue: JobQueue
    @Binding var selection: LogSelection
    @Binding var collapsed: Bool
    @Binding var followMode: LogFollowMode
    @State private var scrollPosition = ScrollPosition(idType: UUID.self)
    @State private var visibleEntries = VisibleEntries()
    @State private var archivedKey: String?
    @State private var archived: [LogEvent] = []
    @State private var readError: String?

    private struct LogStart: Equatable {
        let firstEntry: UUID?
        let archivedJobID: UUID?
    }

    private final class VisibleEntries {
        private struct Snapshot {
            let firstEntry: UUID?
            let ids: Set<UUID>
        }

        private var current: Snapshot?
        private var previous: Snapshot?
        private var live: (jobID: UUID, ids: Set<UUID>)?

        func update(_ ids: [UUID], firstEntry: UUID?, activeJobID: UUID?) {
            // Visibility can update before the view handles a change to the first entry.
            if current?.firstEntry != firstEntry { previous = current }
            let snapshot = Snapshot(firstEntry: firstEntry, ids: Set(ids))
            current = snapshot
            // The queue can show its shorter tail while the archive is being read.
            if let activeJobID, !ids.isEmpty { live = (activeJobID, snapshot.ids) }
        }

        func ids(startingAt firstEntry: UUID) -> Set<UUID> {
            if current?.firstEntry == firstEntry { return current?.ids ?? [] }
            if previous?.firstEntry == firstEntry { return previous?.ids ?? [] }
            return []
        }

        func takeLiveIDs(for jobID: UUID) -> Set<UUID>? {
            guard let live, live.jobID == jobID else { return nil }
            self.live = nil
            return live.ids
        }

        func selectJob(_ jobID: UUID?) {
            if live?.jobID != jobID { live = nil }
        }
    }

    private var job: QueuedJob? {
        switch selection {
        case .inspection: return nil
        case .job(let id): return queue.jobs.first { $0.id == id }
        case .current:
            if let active = queue.active { return active }
            guard !model.busy, let latest = queue.jobs.last else { return nil }
            return (model.logs.last?.time ?? .distantPast) > (latest.events.last?.time ?? latest.added) ? nil : latest
        }
    }
    private var archiveKey: String {
        guard let job else { return "inspection" }
        // A fast attempt can begin and finish within a single view update.
        let last = job.status.active ? nil : job.events.last?.id
        return "\(model.configuration.ffmpegLogOutput.rawValue)/\(job.id)/\(job.status.rawValue)/\(job.logURL.path)/\(last?.uuidString ?? "")"
    }
    var body: some View {
        let job = job
        let mode = model.configuration.ffmpegLogOutput
        let key = archiveKey
        let archivedJobID = archivedKey == key ? job?.id : nil
        let activeJobID = job.flatMap { $0.status.active ? $0.id : nil }
        let logs = archivedJobID == nil ? (job?.events(for: mode) ?? model.logs.filter(mode.includes)) : archived
        let firstEntry = logs.first?.id, lastEntry = logs.last?.id
        let start = LogStart(firstEntry: firstEntry, archivedJobID: archivedJobID)
        ZStack(alignment: .top) {
            if !collapsed {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if let readError { Text(readError).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                            ForEach(LogLayout.rows(logs)) { row in
                                logRow(row, first: row.id == firstEntry).id(row.id)
                            }
                        }
                            .scrollTargetLayout()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.bottom, 8)
                            .background(LogScrollObserver(didScroll: updateFollowAfterScroll))
                    }
                    .contentMargins(.top, 34, for: .scrollContent)
                    .scrollPosition($scrollPosition, anchor: .top)
                    .onChange(of: lastEntry, initial: true) { _, id in
                        if followMode == .following, id != nil { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onChange(of: followMode) { _, mode in
                        if mode == .following { scrollPosition.scrollTo(edge: .bottom) }
                        else if mode == .off { scrollPosition.isPositionedByUser = true }
                    }
                    .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.01) { ids in
                        visibleEntries.update(ids, firstEntry: firstEntry, activeJobID: activeJobID)
                    }
                    .onChange(of: start) { old, new in
                        let beforeArchive = old.archivedJobID != new.archivedJobID
                            ? new.archivedJobID.flatMap { visibleEntries.takeLiveIDs(for: $0) } : nil
                        guard followMode != .following, old.firstEntry != new.firstEntry else { return }
                        let visible = beforeArchive ?? old.firstEntry.map { visibleEntries.ids(startingAt: $0) } ?? []
                        let currentID = visible.isEmpty ? scrollPosition.viewID(type: UUID.self) : nil
                        if let anchor = logs.first(where: { visible.contains($0.id) || $0.id == currentID }) {
                            reader.scrollTo(anchor.id, anchor: .top)
                        }
                    }
                }
            }
            // Only the controls cover scrolling text; the rest of the header stays transparent.
            HStack(spacing: 0) {
                Button { collapsed.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        if collapsed { Text(localized("Log")) }
                    }.font(.subheadline.bold()).frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .iconHover()
                .accessibilityLabel(collapsed ? localized("Expand log") : localized("Collapse log"))
                .help(collapsed ? localized("Expand log") : localized("Collapse log"))
                .padding(.horizontal, 3).background(logBackground, in: RoundedRectangle(cornerRadius: 4))
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(LogLayout.text(logs), forType: .string)
                    } label: { Image(systemName: "doc.on.doc").frame(width: 24, height: 24).contentShape(Rectangle()) }
                        .iconHover().disabled(logs.isEmpty).accessibilityLabel(localized("Copy log"))
                        .help(localized("Copy visible log (up to \(RemuxModel.logLimit.formatted()) entries)"))
                    Button { followMode = followMode == .following ? .off : .following } label: {
                        Image(systemName: "arrow.down.to.line").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .iconHover(followMode == .following ? .accentColor : .secondary)
                    .accessibilityLabel(localized("Follow log"))
                    .accessibilityValue(followMode == .following ? localized("On") : localized("Off"))
                    .help(localized("Scroll to new entries. Disable to read older logs."))
                    Menu {
                        Picker(localized("Log source"), selection: $selection) {
                            Text(localized("Current job")).tag(LogSelection.current)
                            Text(localized("Metadata and analysis")).tag(LogSelection.inspection)
                            ForEach(queue.jobs) { job in
                                Text("\(job.input.lastPathComponent) · \(job.added.formatted(date: .omitted, time: .standard))").tag(LogSelection.job(job.id))
                            }
                        }.pickerStyle(.inline)
                        if let job, job.hasLogHistory, job.status != .waiting {
                            Divider()
                            Button(localized("Show full log archive in the temp directory"), systemImage: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([job.logURL])
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(sourceTitle).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.down").font(.caption2)
                        }.frame(width: 230, height: 24)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(localized("Log source")).help(sourceTitle)
                }.font(.callout).padding(.horizontal, 6)
                    .background(logBackground, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain).padding(.leading, 10)
            // Reserve the scroller's width even when macOS hides its overlay indicator.
            .padding(.trailing, 10 + NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(logBackground)
        .overlay(alignment: .top) { logBackground.frame(height: 4).allowsHitTesting(false) }
        .onChange(of: job?.id) { _, jobID in visibleEntries.selectJob(jobID) }
        .task(id: key) {
            archivedKey = nil; archived = []; readError = nil
            guard let job, job.hasLogHistory, !job.status.active, job.status != .waiting else { return }
            let url = job.logURL
            let read = Task.detached { Result { try JobLogArchive.tail(url, mode: mode) } }
            let result = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let events): archived = events; archivedKey = key
            case .failure(let error): readError = localized("Cannot read log archive: \(error.localizedDescription)")
            }
        }
    }
    private func updateFollowAfterScroll(atBottom: Bool) {
        if followMode == .following, model.configuration.pauseLogFollowOnScroll, !atBottom {
            scrollPosition.isPositionedByUser = true
            followMode = .pausedByScroll
        } else if followMode == .pausedByScroll, model.configuration.resumeLogFollowAtBottom, atBottom {
            followMode = .following
        }
    }

    private var logBackground: Color { Color(nsColor: .textBackgroundColor) }
    private var sourceTitle: String {
        switch selection {
        case .current: localized("Current job")
        case .inspection: localized("Metadata and analysis")
        case .job: job?.input.lastPathComponent ?? localized("Current job")
        }
    }
    private func logRow(_ row: LogLayout.Row, first: Bool) -> some View {
        let event = row.event
        return VStack(alignment: .leading, spacing: 4) {
            if row.startsStage {
                HStack(spacing: 8) {
                    Circle().fill(.purple).frame(width: 5, height: 5)
                    Text(event.stage).font(.callout.weight(.semibold))
                }.padding(.top, first ? 0 : 12)
            }
            if row.startsSource {
                HStack {
                    Text(event.job).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(1).help(event.source?.path ?? event.job)
                    Spacer(minLength: 0)
                    Text(event.time, style: .time).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.leading, 14).padding(.top, row.startsStage ? 0 : 8)
            }
            HStack(alignment: .top, spacing: 5) {
                if let icon = logIcon(event.level) {
                    Image(systemName: icon).foregroundStyle(logColor(event.level)).frame(width: 12)
                }
                Text(event.displayMessage)
                    .font(.system(size: 11, weight: event.level == .stage ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(event.level == .reused ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.leading, 14).padding(.top, event.level == .command && !row.startsSource ? 5 : 0)
        }
    }
    private func logIcon(_ level: LogLevel) -> String? {
        switch level {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.circle.fill"
        case .reused: "arrow.clockwise"
        default: nil
        }
    }
    private func logColor(_ level: LogLevel) -> Color {
        switch level { case .error: .red; case .warning: .orange; case .success: .green; default: .secondary }
    }
}

private struct LogScrollObserver: NSViewRepresentable {
    let didScroll: (Bool) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.didScroll = didScroll }

    final class Observer: NSView {
        var didScroll: (Bool) -> Void = { _ in }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            let name = NSScrollView.didLiveScrollNotification
            notifications.removeObserver(self, name: name, object: nil)
            // AppKit sends live-scroll notifications for user input, independently of layout changes.
            if window != nil, let scroll = enclosingScrollView {
                notifications.addObserver(self, selector: #selector(didLiveScroll(_:)), name: name, object: scroll)
            }
        }

        @objc private func didLiveScroll(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView, let document = scroll.documentView else { return }
            didScroll(scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1)
        }
    }
}
