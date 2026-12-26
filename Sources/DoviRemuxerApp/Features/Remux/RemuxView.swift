import SwiftUI
import DoviRemuxerCore

struct RemuxView: View {
    @Bindable var model: RemuxModel
    var body: some View {
        let display = model.remux.displayPlanning
        VStack(spacing: 0) {
            RememberingHSplitView(size: model.rulesColumnSize, limits: 340...480, otherMinimum: 610, trailingPane: true) {
                ScrollView {
                    RemuxSourcesView(model: model, remux: model.remux, display: display).padding(16)
                        .containerRelativeFrame(model.remux.items.isEmpty ? .vertical : [])
                }.frame(minWidth: 610, idealWidth: 740)
                .steadyDisabled(model.preparingSubmission || model.busy && !model.readingMetadata && model.remux.detectingL5 == nil)
            } detail: {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        RemuxRulesView(remux: model.remux, chooseDirectory: model.chooseDirectory, detectL5: { model.detectRemuxL5() }, busy: model.busy, cleanupGeneration: model.tempCleanupGeneration, tools: model.tools, display: display)
                        RemuxPreview(model: model, remux: model.remux, display: display)
                    }.padding(16)
                }.frame(minWidth: 340, idealWidth: model.rulesColumnSize.value, maxWidth: 480)
                .steadyDisabled(model.preparingSubmission || model.busy && !model.readingMetadata)
            }
        }
        .background(.background)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in model.dropInputs(urls) }
        .onAppear { model.inheritRemuxInputs(expandSingle: true) }
        .onChange(of: model.session.inputs) { model.inheritRemuxInputs(expandSingle: true) }
        .onChange(of: model.busy) { if !model.busy { model.inheritRemuxInputs(deferredOnly: true, expandSingle: true) } }
    }
}

struct RemuxSourcesView: View {
    @Bindable var model: RemuxModel
    @Bindable var remux: RemuxWorkspace
    let display: RemuxWorkspace.DisplayPlanning
    @State private var reviewSource: URL?
    var body: some View {
        // SwiftUI compares what actions capture. Capturing self would compare every plan for every card.
        let model = model, remux = remux
        let rules = display.rules, busy = model.busy
        VStack(alignment: .leading, spacing: 12) {
            SourceListHeader(selected: remux.items.count(where: \.selected), count: remux.items.count, selectAll: { value in
                for i in remux.items.indices { remux.items[i].selected = value }
            }, clearDisabled: remux.items.isEmpty,
                history: model.session.availableHistory(excluding: remux.items.map(\.url), types: Batch.inputExtensions),
                clear: {
                    remux.clear()
                    if !model.busy { model.statusMessage = nil }
                }, add: model.chooseInput,
                useHistory: { model.dropInputs([$0]) })
            .steadyDisabled(remux.detectingL5 != nil)
            if remux.items.isEmpty {
                AnalysisPlaceholder(title: model.busy ? localized("Reading sources…") : localized("Add videos or folders"), symbol: "folder.badge.plus",
                                    detail: localized("Drop files here or choose Add. Expand a source to edit its tracks and output settings."),
                                    busy: model.busy, actionTitle: localized("Add…"), action: model.chooseInput)
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(remux.items.enumerated()), id: \.element.id) { index, source in
                        let draft = display.draft(for: source, at: index), detectingL5 = remux.detectingL5
                        let preview = display.previews[source.url], jobStatus = display.statuses[source.url]
                        RemuxSourceItem(remux: remux, source: source, rules: rules, draft: draft, detectingL5: detectingL5, busy: busy, preview: preview, jobStatus: jobStatus) {
                            RemuxSourceCard(source: binding(source, index: index), rules: rules, draft: draft,
                                            detectingL5: detectingL5, busy: busy, preview: preview, jobStatus: jobStatus,
                                            add: { model.chooseAuxiliary(for: source.url, hevc: $0) },
                                            drop: { model.dropInputs($0, onto: source.url) },
                                            remove: {
                                                remux.remove(source.url)
                                                if !model.busy { model.statusMessage = nil }
                                            },
                                            detectMetadata: { model.detectRemuxSource(source.url) },
                                            detectL5: { model.detectRemuxL5(source: source.url) }, chooseL5: { model.chooseRemuxL5(source.url) }, saveL5Example: model.saveRemuxL5Example,
                                            inspectL5: {
                                                do { _ = try remux.directories.workingDirectory; reviewSource = source.url }
                                                catch { model.error = error.localizedDescription }
                                            },
                                            auxiliaryHistory: { hevc in
                                                model.session.availableHistory(excluding: source.tracks.map(\.source), types: hevc ? ["hevc"] : ["srt"])
                                            })
                        }.equatable()
                            .steadyDisabled(remux.detectingL5 == source.url)
                    }
                }
            }
        }
        .disabled(model.waitingForTools)
        .sheet(isPresented: Binding(get: { reviewSource != nil }, set: { if !$0 { reviewSource = nil } })) {
            if let source = remux.items.first(where: { $0.url == reviewSource }),
               let video = source.tracks.first(where: { $0.kind == .video && $0.selected }),
               let working = try? remux.directories.workingDirectory {
                L5InspectionView(inspection: L5Inspection(video: video.source, temp: working,
                    result: source.l5Detection, detectionStamp: source.l5DetectionStamp), context: model) { area in
                    if let i = remux.items.firstIndex(where: { $0.id == source.id }),
                       remux.items[i].tracks.first(where: { $0.kind == .video && $0.selected })?.source == video.source {
                        remux.items[i].useConstantL5(area)
                    }
                    reviewSource = nil
                }
            }
        }
    }
    private func binding(_ source: RemuxSource, index: Int) -> Binding<RemuxSource> {
        let remux = remux
        func position() -> Int? {
            if remux.items.indices.contains(index), remux.items[index].inclusion === source.inclusion { return index }
            return remux.items.firstIndex { $0.inclusion === source.inclusion }
        }
        return Binding(get: { remux.unobservedItem(source, at: index) ?? source }, set: { updated in
            if let i = position() { remux.items[i] = updated }
        })
    }
}

/// Updates a card only when its own values change. Every read or edit replaces the list that holds all sources.
private struct RemuxSourceItem: View, Equatable {
    let remux: RemuxWorkspace
    let source: RemuxSource
    let rules: BatchRules
    let draft: RemuxPlanningInput.Source.Draft?
    let detectingL5: URL?
    let busy: Bool
    let preview: Result<RemuxPlan, Error>?
    let jobStatus: JobStatus?
    let card: () -> RemuxSourceCard

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.remux === b.remux && a.source == b.source && a.rules == b.rules && a.draft == b.draft && a.detectingL5 == b.detectingL5
            && a.busy == b.busy && a.jobStatus == b.jobStatus && samePreview(a.preview, b.preview)
    }
    nonisolated private static func samePreview(_ a: Result<RemuxPlan, Error>?, _ b: Result<RemuxPlan, Error>?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case (.success(let a), .success(let b)): a == b
        case (.failure(let a), .failure(let b)): a is RemuxConflict == b is RemuxConflict && a.localizedDescription == b.localizedDescription
        default: false
        }
    }
    var body: some View { card() }
}

struct InfoTip: View {
    let text: String
    /// Takes the place of the information icon and leads its text.
    var warning: String? = nil
    @State private var presented = false
    var body: some View {
        let help = [warning, text].compactMap { $0 }.joined(separator: "\n\n")
        Button { presented.toggle() } label: { Image(systemName: warning == nil ? "info.circle" : "exclamationmark.triangle.fill") }
            .buttonStyle(.plain).iconHover(warning == nil ? .secondary : .orange)
            .accessibilityLabel(warning ?? localized("Information")).accessibilityHint(text)
            .fastHelp(help, presented: $presented, triggerTogglesHelp: true)
    }
}

struct ErrorMessage: View {
    let message: String
    @State private var presented = false
    var body: some View {
        Button { presented.toggle() } label: {
            Label(message.withoutFinalPeriod, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).lineLimit(1).foregroundStyle(.red)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).buttonHover().accessibilityHint(localized("Show full error message"))
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            Text(message).font(.callout).textSelection(.enabled).padding(16).frame(width: 440, alignment: .leading)
        }
    }
}
