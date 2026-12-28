import SwiftUI
import DoviRemuxerCore

struct InfoView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue
    let openSubtitles: ([URL]) -> Bool
    var body: some View {
        let request = info.tab == .check ? nil : info.rpuAvailabilityRequest(context)
        let availability = info.visibleRPUAvailability(request, queue: queue)
        VStack(spacing: 12) {
            InfoHeader(info: info, context: context, queue: queue, availability: availability)
            if [.information, .plots].contains(info.tab), !info.usesSourceList { topInputs(availability) }
            if [.information, .plots, .cuts].contains(info.tab), info.usesSourceList {
                RememberingHSplitView(size: info.sourceColumnSize, limits: 320...400, otherMinimum: 500) {
                    InfoSourcesView(info: info, context: context, availability: availability, extractAll: { info.extractRPU(info.comparisonSources, context: context, queue: queue) }, extract: { info.extractRPU([$0], context: context, queue: queue) })
                } detail: {
                    content(availability).padding(.leading, 10).frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { content(availability).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { info.inherit(context.session); validateTab() }
        .onChange(of: context.configuration.check.isEnabled) { validateTab() }
        .onChange(of: info.tab) { info.restoreShifts(context.session); info.warnings = [] }
        .task(id: request) { await info.refreshRPUAvailability(request, context: context) }
        .task(id: info.automaticReadTrigger(context)) {
            guard !Task.isCancelled else { return }
            info.refresh(context: context, queue: queue)
        }
        .onChange(of: info.scanning) { if !info.scanning { info.refresh(context: context, queue: queue) } }
        .onChange(of: info.busy) { if !info.busy { info.refresh(context: context, queue: queue) } }
        .dropDestination(for: URL.self) { urls, _ in
            urls.allSatisfy { $0.pathExtension.lowercased() == "srt" } ? openSubtitles(urls) : info.acceptDrop(urls, session: context.session)
        }
    }

    private func validateTab() {
        if info.tab == .check && !context.configuration.check.isEnabled { info.tab = .information }
    }
    private func topInputs(_ availability: [URL: RPUAvailability]) -> some View {
        AnalysisSourcePair(swap: { info.swapInputs(context.session) }, canSwap: info.comparisonSources.count == 2,
                           swapLabel: localized("Swap inputs A and B"),
                           swapHelp: localized("Swap A / B and invert the shift. The left file is the reference.")) {
            sourceField(0, availability: availability)
        } add: {
            SourceAddButton(sources: context.session.availableHistory(excluding: info.comparisonSources, types: InfoModel.types),
                            browse: { info.chooseComparisonInputs(context.session) },
                            choose: { _ = info.acceptDrop([$0], session: context.session) }, plain: true)
                .accessibilityLabel(localized("Add Info sources")).help(localized("Add more sources"))
        } trailing: {
            sourceField(1, availability: availability)
        }
    }
    private func sourceField(_ side: Int, availability: [URL: RPUAvailability]) -> some View {
        let source = info.comparisonSources.indices.contains(side) ? info.comparisonSources[side] : nil
        return AnalysisSourceField(title: side == 0 ? "A" : "B", url: source,
            session: context.session, types: InfoModel.types, choose: { info.choose(side: side, context: context) },
            set: { info.setInput($0, side: side, session: context.session) }, showsRemoveButton: true,
            dropInputs: { info.acceptDrop($0, session: context.session, side: side) }, selected: source != nil && source == info.analysisSelected,
            select: { if let source { info.selectAnalysisSource(source) } },
            donorRole: true, rpuState: source.flatMap { availability[$0] }, sampleSeconds: info.sampleSeconds,
            extractRPU: { if let source { info.extractRPU([source], context: context, queue: queue) } },
            issue: source.flatMap { context.analysis.issue($0) },
            metadataStatus: source.flatMap { context.analysis.reads[$0]?.status },
            retryMetadata: { if let source { context.analysis.retry(source, context: context) } })
    }
    @ViewBuilder private func content(_ availability: [URL: RPUAvailability]) -> some View {
        switch info.tab {
        case .information, .plots, .cuts, .levels: InfoResultsView(info: info, context: context, queue: queue, availability: availability)
        case .check: CheckView(info: info, context: context, queue: queue)
        case .l5: L5AnalysisView(info: info, context: context, queue: queue)
        }
    }
}

private struct InfoHeader: View {
    @Bindable var info: InfoModel
    let context: RemuxModel
    let queue: JobQueue
    let availability: [URL: RPUAvailability]

    var body: some View {
        Picker(localized("Info tab"), selection: $info.tab) {
            ForEach(InfoTab.allCases.filter { $0 != .levels && ($0 != .check || context.configuration.check.isEnabled) }, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.large)
        .font(.system(size: 14, weight: .medium))
        .frame(width: 520)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            HStack(spacing: 8) {
                if [.information, .plots].contains(info.tab), !info.usesSourceList {
                    InfoExtractionControls(info: info, context: context, queue: queue, availability: availability, aboveList: true)
                        .controlSize(.regular).fixedSize()
                    if info.tab == .information, info.showingFrame, info.analysisInputs.count == 2 {
                        Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                        InfoShiftControl(info: info, session: context.session, fieldWidth: 68)
                    }
                }
            }.fixedSize().font(.callout).controlSize(.small)
        }
        .overlay(alignment: .trailing) {
            if info.tab != .l5 && info.tab != .check {
                SampleControl(seconds: $info.sampleSeconds, sampleLength: $info.sampleLength,
                    tip: localized("RPU reports, frames, plots and cuts cover only the sample. MediaInfo reads container metadata."))
                    .fixedSize().font(.callout)
            }
        }
    }
}
