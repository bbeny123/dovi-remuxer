import SwiftUI
import DoviRemuxerCore

struct RemuxPreview: View {
    @Bindable var model: RemuxModel
    @Bindable var remux: RemuxWorkspace
    @State private var filesExpanded = false
    @State private var commandsExpanded = false
    @State private var commandResults: [URL: Result<[String], Error>] = [:]
    @State private var activation = 0

    private struct PreviewIdentity: Equatable {
        let input: RemuxPlanningInput?
        let activation: Int
    }

    private struct CommandIdentity: Hashable {
        let requests: [RemuxRequest]
        let tools: [String: URL]?
    }

    var body: some View {
        let planning = remux.currentPlanning
        let previews = remux.presentedPreviews(planning, statuses: remux.outputJobStatuses(planning))
        let canCopyCommands = model.tools != nil && remux.items.contains { $0.selected && (try? previews[$0.url]?.get()) != nil }
        let requests = commandsExpanded && model.tools != nil ? remux.items.filter(\.selected).compactMap { try? previews[$0.url]?.get().request } : []
        VStack(alignment: .leading, spacing: 16) {
            Divider()
            DisclosureSection(localized("Output files"), isExpanded: $filesExpanded) {
                entries(commands: false, previews: previews)
            }
            DisclosureGroup(isExpanded: $commandsExpanded) {
                // Match the native disclosure label's trailing inset.
                if commandsExpanded { entries(commands: true, previews: previews).padding(.trailing, 4) }
            } label: {
                HStack(spacing: 8) {
                    Button(localized("Commands")) { commandsExpanded.toggle() }.buttonStyle(.plain).textHover()
                    InfoTip(text: localized("Plans for selected files, in queue order. Fix RPU first analyses metadata. Commands under ‘Only if RPU is unchanged’ bypass injection; changed RPU requires additional video stages, resolved at runtime. Completed stages are reused when resuming."))
                    Spacer(minLength: 0).contentShape(Rectangle()).onTapGesture { commandsExpanded.toggle() }
                    Button { Task { await copyCommands(previews) } } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).iconHover()
                        .controlSize(.small).disabled(!canCopyCommands)
                        .help(localized("Copy commands for valid selected files."))
                        .accessibilityLabel(localized("Copy all Remux commands"))
                }
            }
        }
        .task(id: CommandIdentity(requests: requests, tools: model.tools?.paths)) {
            commandResults = [:]
            try? await model.readRemuxCommands(requests, tools: model.tools, log: log) { url, result in
                commandResults[url] = result
            }
        }
        .task(id: PreviewIdentity(input: model.preparingSubmission ? nil : remux.planningInput, activation: activation)) {
            // Metadata arrives source by source and text fields change while typing.
            try? await Task.sleep(for: .milliseconds(40))
            guard !model.preparingSubmission else { return }
            await remux.refreshPreviews(configuration: model.configuration)
        }
        .onChange(of: model.tempCleanupGeneration) { remux.planningRevision += 1 }
        .onChange(of: model.configuration.findRPUInOutput) { remux.planningRevision += 1 }
        .onChange(of: model.configuration.findRPUAtSource) { remux.planningRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activation += 1
        }
    }

    private func entries(commands: Bool, previews: [URL: Result<RemuxPlan, Error>]) -> some View {
        // Disclosure content needs a stable height as asynchronous commands replace placeholders.
        return VStack(alignment: .leading, spacing: 20) {
            if let error = remux.settingsError {
                Text(error.localizedDescription).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if commands, model.tools == nil {
                Text(localized("Check the tool paths in Settings.")).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if previews.isEmpty, remux.items.contains(where: { $0.selected && $0.status == .ready }) {
                DelayedActivity(active: true) { visible in
                    if visible { ProgressView(localized("Planning output…")).controlSize(.small) }
                    else { Color.clear.frame(height: 16) }
                }
            } else {
                if !remux.items.contains(where: \.selected) { Text(localized("No files selected.")).font(.caption).foregroundStyle(.secondary) }
                ForEach(remux.items.filter(\.selected)) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        if !commands { Text(item.url.lastPathComponent).font(.caption.bold()) }
                        if let preview = previews[item.url] {
                            switch preview {
                            case .success(let plan):
                                if commands {
                                    switch commandResults[item.url] {
                                    case .success(let values): commandPreview(plan, commands: values, pendingL5: needsL5Detection(plan))
                                    case .failure(let error):
                                        Text(item.url.lastPathComponent).font(.caption.bold())
                                        Text(error.localizedDescription).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                                    case nil:
                                        Text(item.url.lastPathComponent).font(.caption.bold())
                                        DelayedActivity(active: true) { visible in
                                            if visible { ProgressView(localized("Reading command metadata…")).controlSize(.small) }
                                            else { Color.clear.frame(height: 16) }
                                        }
                                    }
                                } else {
                                    Text(plan.output.path).font(.caption.monospaced()).textSelection(.enabled)
                                    if let rpu = plan.rpuOutput { Text(rpu.path).font(.caption.monospaced()).textSelection(.enabled) }
                                    ForEach(plan.subtitles, id: \.destination) { copy in
                                        Text(copy.destination.path).font(.caption.monospaced()).textSelection(.enabled)
                                    }
                                }
                            case .failure(let error):
                                if commands { Text(item.url.lastPathComponent).font(.caption.bold()) }
                                Text(error.localizedDescription).font(.caption)
                                    .foregroundStyle(item.status == .pending || item.status == .reading ? Color.secondary : .red).textSelection(.enabled)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.padding(.top, 8)
    }

    private var log: LogSink {
        { event in Task { @MainActor in model.append(event) } }
    }

    private func copyCommands(_ previews: [URL: Result<RemuxPlan, Error>]) async {
        let plans = remux.items.filter(\.selected).compactMap { item in try? previews[item.url]?.get() }
            .map { (plan: $0, pendingL5: needsL5Detection($0)) }
        let tools = model.tools
        let byURL = Dictionary(uniqueKeysWithValues: plans.map { ($0.plan.request.asset.url, $0) })
        var commands: [String] = []
        do {
            try await model.readRemuxCommands(plans.map { $0.plan.request }, tools: tools, log: log) { url, result in
                guard let entry = byURL[url], let values = try? result.get() else { return }
                let text = commandPreview(entry.plan, commands: values, pendingL5: entry.pendingL5).copyText
                if !text.isEmpty { commands.append("# " + url.lastPathComponent + "\n\n" + text) }
            }
        } catch is CancellationError { return }
        catch { model.error = error.localizedDescription; return }
        guard !commands.isEmpty else { model.error = localized("No valid commands to copy."); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commands.joined(separator: "\n\n"), forType: .string)
    }
    private func needsL5Detection(_ plan: RemuxPlan) -> Bool {
        remux.items.first(where: { $0.url == plan.request.asset.url })?
            .needsL5Detection(rules: remux.rules, count: model.configuration.l5SampleCount) == true
    }
    private func commandPreview(_ plan: RemuxPlan, commands: [String], pendingL5: Bool) -> CommandPreview {
        let options = plan.request.options.appliedRPU
        var steps: [String] = []
        if pendingL5 { steps.append(localized("Detect L5 at Run")) }
        if plan.fixesRPU || pendingL5 {
            steps.append(localized("Read existing RPU or extract it from the selected video"))
            if options.firstCut { steps.append(localized("Set the first scene cut")) }
            if options.edgeCuts {
                steps.append(plan.request.options.sampleSeconds == nil ? localized("Clear consecutive cuts at start/end")
                             : localized("Clear consecutive cuts at start"))
            }
            if options.lastCut { steps.append(localized("Remove last frame scene cut")) }
            if options.fixL6 { steps.append(localized("Set L6 from source HDR metadata")) }
            if options.l5 == .constant {
                steps.append(localized("L5: Top \(options.area.top) · Bottom \(options.area.bottom) · Left \(options.area.left) · Right \(options.area.right)"))
            } else if options.l5 == .file, let file = options.l5File { steps.append(localized("L5 JSON: \(file.lastPathComponent)")) }
            steps.append(localized("Only if RPU changes: extract video, inject RPU, then remux; preserve DV profile, EL and timestamps"))
            if let output = plan.rpuOutput { steps.append(localized("Save RPU: \(output.path)")) }
        }
        if plan.joinsDV7 {
            steps.append(localized("Join BL and EL with dovi_tool and keep BL timestamps in MKV."))
        } else if plan.restoresMKVDV {
            steps.append(localized("Restore the Dolby Vision record during MKV muxing. The log shows the commands."))
        } else if plan.restoresMP4DV {
            steps.append(localized("Restore the Dolby Vision record from a short source sample after muxing."))
        }
        if plan.clipsMKVSubtitles {
            steps.append(localized("Text subtitles are clipped to the sample at Run. Exact mux commands are available in the job log."))
        }
        return CommandPreview(title: plan.request.asset.url.lastPathComponent, commands: commands, steps: steps,
                              condition: !commands.isEmpty && (plan.fixesRPU || pendingL5) ? localized("Only if RPU is unchanged") : nil)
    }
}
