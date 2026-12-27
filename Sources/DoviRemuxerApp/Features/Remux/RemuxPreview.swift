import SwiftUI
import DoviRemuxerCore

struct RemuxPreview: View {
    @Bindable var model: RemuxModel
    @Bindable var remux: RemuxWorkspace
    var display: RemuxWorkspace.DisplayPlanning?
    @State private var filesExpanded = false
    @State private var commandsExpanded = false
    @State private var commandResults: [URL: (plan: RemuxPlan, result: Result<[String], Error>)] = [:]
    @State private var commandTools: [String: URL]?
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
        let snapshot = display ?? remux.displayPlanning
        let current = snapshot.commandsReady
        let previews = snapshot.previews
        let canCopyCommands = model.tools != nil && remux.items.contains { $0.selected && (try? previews[$0.url]?.get()) != nil }
        let requests = current && commandsExpanded && model.tools != nil ? remux.items.filter(\.selected).compactMap { try? previews[$0.url]?.get().request } : []
        VStack(alignment: .leading, spacing: 16) {
            Divider()
            DisclosureSection(localized("Output files"), isExpanded: $filesExpanded) {
                entries(commands: false, snapshot: snapshot)
            }
            DisclosureGroup(isExpanded: $commandsExpanded) {
                // Match the native disclosure label's trailing inset.
                if commandsExpanded { entries(commands: true, snapshot: snapshot).padding(.trailing, 4) }
            } label: {
                HStack(spacing: 8) {
                    Button(localized("Commands")) { commandsExpanded.toggle() }.buttonStyle(.plain).textHover()
                    InfoTip(text: localized("Plans for selected files, in queue order. Fix RPU first analyses metadata. Commands under ‘Only if RPU is unchanged’ bypass injection; changed RPU requires additional video stages, resolved at runtime. Completed stages are reused when resuming."))
                    Spacer(minLength: 0).contentShape(Rectangle()).onTapGesture { commandsExpanded.toggle() }
                    Button { Task { await copyCommands() } } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).iconHover()
                        .controlSize(.small).steadyDisabled(!canCopyCommands)
                        .help(localized("Copy commands for valid selected files."))
                        .accessibilityLabel(localized("Copy all Remux commands"))
                }
            }
        }
        .task(id: CommandIdentity(requests: requests, tools: model.tools?.paths)) {
            guard !Task.isCancelled else { return }
            if commandTools != model.tools?.paths || !commandsExpanded {
                commandResults = [:]
                commandTools = model.tools?.paths
            }
            guard current else { return }
            let selected = Set(requests.map { $0.asset.url })
            commandResults = commandResults.filter { selected.contains($0.key) }
            let changed = requests.filter { request in
                guard let cached = commandResults[request.asset.url], case .success = cached.result else { return true }
                return cached.plan.request != request
            }
            guard !changed.isEmpty else { return }
            try? await model.readRemuxCommands(changed, tools: model.tools, log: log) { url, result in
                guard case .success(let plan) = previews[url] else { return }
                commandResults[url] = (plan, result)
            }
        }
        .task(id: PreviewIdentity(input: model.preparingSubmission ? nil : snapshot.input, activation: activation)) {
            // Metadata arrives source by source and text fields change while typing.
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !model.preparingSubmission else { return }
            await remux.refreshPreviews()
        }
        .onChange(of: model.tempCleanupGeneration) { remux.planningRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activation += 1
        }
    }

    private func entries(commands: Bool, snapshot: RemuxWorkspace.DisplayPlanning) -> some View {
        let previews = snapshot.previews
        // Disclosure content needs a stable height as asynchronous commands replace placeholders.
        return VStack(alignment: .leading, spacing: 20) {
            if let error = snapshot.settingsError {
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
                                    case .some((let previous, .success(let values))):
                                        commandPreview(previous, commands: values, pendingL5: needsL5Detection(previous, rules: snapshot.rules))
                                            .steadyDisabled(!snapshot.canCopy(item.url) || previous.request != plan.request || commandTools != model.tools?.paths)
                                    case .some((_, .failure(let error))):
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

    private func copyCommands() async {
        // An edit can still wait for its plan.
        if !remux.displayPlanning.commandsReady { await remux.refreshPreviews() }
        let display = remux.displayPlanning
        guard display.commandsReady else { return }
        let previews = display.previews
        let rules = remux.rules
        let plans = remux.items.filter(\.selected).compactMap { item in try? previews[item.url]?.get() }
            .map { (plan: $0, pendingL5: needsL5Detection($0, rules: rules)) }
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
        NSPasteboard.copy(commands.joined(separator: "\n\n"))
    }
    private func needsL5Detection(_ plan: RemuxPlan, rules: BatchRules) -> Bool {
        remux.items.first(where: { $0.url == plan.request.asset.url })?
            .needsL5Detection(rules: rules, count: model.configuration.l5SampleCount) == true
    }
    private func commandPreview(_ plan: RemuxPlan, commands: [String], pendingL5: Bool) -> CommandPreview {
        let options = plan.request.options.appliedRPU
        var steps: [String] = []
        if pendingL5 { steps.append(localized("Detect L5 at Run")) }
        if plan.fixesRPU || pendingL5 {
            steps.append(localized("Read existing RPU or extract it from the selected video"))
            if options.offset != nil { steps.append(options.offsetDescription) }
            if options.firstCut || options.offset != nil { steps.append(localized("Set the first scene cut")) }
            if options.edgeCuts {
                steps.append(plan.request.options.sampleSeconds == nil ? localized("Clear consecutive cuts at start/end")
                             : localized("Clear consecutive cuts at start"))
            }
            if options.lastCut { steps.append(localized("Remove last frame scene cut")) }
            if options.fixL6 { steps.append(localized("Set L6 from source HDR metadata")) }
            if options.l5 == .constant {
                steps.append(localized("L5: Top \(options.area.top) · Bottom \(options.area.bottom) · Left \(options.area.left) · Right \(options.area.right)"))
            } else if options.l5 == .file, let file = options.l5File { steps.append(localized("L5 JSON: \(file.lastPathComponent)")) }
            if plan.convertsP7 {
                steps.append(localized("Convert P7 to P8.1: extract BL without EL, inject RPU, then remux; preserve timestamps"))
            } else {
                steps.append(localized("Only if RPU changes: extract video, inject RPU, then remux; preserve DV profile, EL and timestamps"))
            }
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
        // Conversion always prepares new video, so the direct mux never runs.
        let commands = plan.convertsP7 ? [] : commands
        return CommandPreview(title: plan.request.asset.url.lastPathComponent, commands: commands, steps: steps,
                              condition: !commands.isEmpty && (plan.fixesRPU || pendingL5) ? localized("Only if RPU is unchanged") : nil)
    }
}
