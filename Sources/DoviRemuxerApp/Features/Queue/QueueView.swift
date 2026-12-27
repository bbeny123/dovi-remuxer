import SwiftUI
import DoviRemuxerCore

struct QueueView: View {
    @Bindable var queue: JobQueue
    @Binding var selection: LogSelection
    @State private var expanded = Set<UUID>()
    @State private var hoveredJob: UUID?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(localized("Queue and session history"), systemImage: "list.bullet.rectangle").font(.headline)
                Spacer()
                Button(localized("Clear completed")) { queue.removeCompleted() }.disabled(queue.completedCount == 0)
                Button(localized("Remove waiting jobs")) { queue.removeWaiting() }.disabled(queue.waitingCount == 0)
                Button(localized("Stop all"), role: .destructive) { queue.stopAll() }.disabled(!queue.hasWork)
            }
            if let error {
                HStack {
                    ErrorMessage(message: error)
                    Button { self.error = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).iconHover()
                        .help(localized("Dismiss message")).accessibilityLabel(localized("Dismiss message"))
                }
            }
            if queue.jobs.isEmpty {
                ContentUnavailableView(localized("Queue is empty"), systemImage: "list.bullet.rectangle",
                                       description: Text(localized("Start a job in Remux, Export or Hybrid. You can add more jobs while it runs.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    let jobs = queue.jobs
                    let waiting = jobs.filter { $0.status == .waiting }.map(\.id)
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                            if job.batchID != nil, index == 0 || jobs[index - 1].batchID != job.batchID {
                                Text(localized("Batch · \(job.added.formatted(date: .omitted, time: .shortened))"))
                                    .font(.subheadline.bold()).foregroundStyle(.secondary).padding(.top, index == 0 ? 0 : 8)
                            }
                            row(job, waiting: waiting)
                        }
                    }
                }
            }
        }.padding(20)
    }
    private func row(_ job: QueuedJob, waiting: [UUID]) -> some View {
        let isExpanded = expanded.contains(job.id)
        let expansion = isExpanded ? localized("Expanded") : localized("Collapsed")
        let status = job.status.active ? "\(job.status.title) · \(job.stage)" : job.status.title
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button { toggle(job) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .frame(width: 14).foregroundStyle(hoveredJob == job.id ? .primary : .secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(job.task.kind) · \(job.input.lastPathComponent)").font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(Color.primary.opacity(hoveredJob == job.id ? 1 : 0.85))
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(job.status.active ? job.stage : job.added.formatted(date: .omitted, time: .standard))
                                    .foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                                if let error = job.error {
                                    Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                                    Text(error).foregroundStyle(.red)
                                        .lineLimit(isExpanded ? nil : 1).textSelection(.enabled)
                                }
                            }.font(.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Text(job.status.title).font(.caption.weight(.medium)).foregroundStyle(color(job.status))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(job.error ?? localized("Job details and log"))
                    .accessibilityLabel("\(job.task.kind) · \(job.input.lastPathComponent)")
                    .accessibilityValue("\(status) · \(expansion)")
                if waiting.count > 1, job.status == .waiting {
                    moveButtons(job, first: job.id == waiting.first, last: job.id == waiting.last)
                }
                if job.status == .done { finderButton(job) } else { jobAction(job) }
                Button { queue.remove(job) } label: {
                    Label(localized("Remove from queue / history"), systemImage: "trash").labelStyle(.iconOnly).frame(width: 14, height: 17)
                }
                .disabled(job.status.active)
                .help(localized("Remove from queue / history"))
            }
            if isExpanded { QueueJobDetails(job: job) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 9)
                .fill(selection == .job(job.id) ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
                .contentShape(Rectangle()).onTapGesture { toggle(job) }
                .accessibilityHidden(true)
        }
        .onHover { hoveredJob = $0 ? job.id : nil }
    }
    /// One button-sized control: the left half moves the job up, the right half down.
    private func moveButtons(_ job: QueuedJob, first: Bool, last: Bool) -> some View {
        HStack(spacing: 0) {
            moveButton(job, by: -1).disabled(first)
            Divider().frame(height: 13)
            moveButton(job, by: 1).disabled(last)
        }
        .frame(width: 38, height: 25)
        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }
    private func moveButton(_ job: QueuedJob, by offset: Int) -> some View {
        let title = offset < 0 ? localized("Move up") : localized("Move down")
        return Button { queue.move(job, by: offset) } label: {
            Label(title, systemImage: offset < 0 ? "chevron.up" : "chevron.down").labelStyle(.iconOnly).font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).buttonHover().help(title)
    }
    private func finderButton(_ job: QueuedJob) -> some View {
        Button {
            let files = job.results.filter { FileManager.default.fileExists(atPath: $0.path) }
            error = files.isEmpty ? localized("Output files were moved or deleted.") : nil
            if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
        } label: {
            Label(localized("Show in Finder"), systemImage: "folder").labelStyle(.iconOnly).frame(width: 14, height: 17)
        }
        .disabled(job.results.isEmpty)
        .help(localized("Show in Finder"))
    }
    private func jobAction(_ job: QueuedJob) -> some View {
        let resumes = job.status == .stopping || job.status == .stopped || job.status == .failed
        let enabled = !resumes || job.status != .stopping && job.task.error == nil
        let title = resumes ? localized("Resume") : localized("Stop")
        return Button(role: resumes ? nil : .destructive) {
            if resumes {
                do { try queue.resume(job); error = nil } catch { self.error = error.localizedDescription }
            } else {
                queue.stop(job)
            }
        } label: {
            Label(title, systemImage: resumes ? "play.fill" : "nosign").labelStyle(.iconOnly).frame(width: 14, height: 17)
        }
        .disabled(!enabled)
        .help(title)
    }
    private func toggle(_ job: QueuedJob) {
        if !expanded.insert(job.id).inserted { expanded.remove(job.id) }
        selection = .job(job.id)
    }
    private func color(_ status: JobStatus) -> Color {
        switch status { case .done: .green; case .failed: .red; case .running: .primary; case .stopping, .stopped: .orange; case .waiting: .secondary }
    }
}

private struct QueueJobDetails: View {
    let job: QueuedJob
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if job.status == .failed, job.task.error != nil {
                Text(localized("Fix the input or settings and add the job again.")).font(.caption).foregroundStyle(.secondary)
            }
            Text(localized("Input")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(job.input.path).font(.caption.monospaced()).textSelection(.enabled)
            if let plan = job.value {
                Text(localized("Output · \(plan.format.rawValue.uppercased()) · audio: \(plan.request.chosen.filter { $0.kind == .audio }.count) · subtitles: \(plan.request.chosen.filter { $0.kind == .subtitles }.count)")).font(.caption).foregroundStyle(.secondary)
                Text(plan.output.path).font(.caption.monospaced()).textSelection(.enabled)
                ForEach(plan.subtitles, id: \.destination) { Text($0.destination.path).font(.caption.monospaced()).textSelection(.enabled) }
            }
            if job.value == nil {
                ForEach(job.task.outputs, id: \.self) { Text($0.path).font(.caption.monospaced()).textSelection(.enabled) }
            }
            if !job.task.commands.isEmpty {
                Text(localized("Commands")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(job.task.commands.joined(separator: "\n\n")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            }
        }.padding(.leading, 24)
    }
}
