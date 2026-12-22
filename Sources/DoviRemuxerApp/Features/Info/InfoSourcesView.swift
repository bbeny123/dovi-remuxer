import DoviRemuxerCore
import SwiftUI

struct InfoSourcesView: View {
    @Bindable var info: InfoModel
    let context: RemuxModel
    let availability: [URL: RPUAvailability]
    let extractAll: () -> Void
    let extract: (URL) -> Void

    private var session: SourceSession { context.session }
    private var usesShift: Bool { info.tab != .information || info.showingFrame }
    var body: some View {
        let missing = availability.values.filter { $0 == .missing }.count
        VStack(spacing: 10) {
            AnalysisSourcesHeader(count: info.comparisonSources.count) {
                SourceClearButton(disabled: info.comparisonSources.isEmpty) { info.clearSources(session) }
                SourceAddButton(sources: session.availableHistory(excluding: info.comparisonSources, types: InfoModel.types),
                                browse: { info.chooseComparisonInputs(session) },
                                choose: { _ = info.acceptDrop([$0], session: session) })
                    .disabled(info.scanning)
                RPUExtractionButton(count: missing, action: extractAll)
                    .help(localized("Extract missing RPU for all listed sources, using the selected sample range."))
            }
            if info.comparisonSources.isEmpty {
                AnalysisPlaceholder(title: info.scanning ? localized("Reading sources…") : localized("Add files or folders"), symbol: "folder.badge.plus",
                    detail: localized("Drop videos, HEVC or RPU."), busy: info.scanning,
                    actionTitle: localized("Add…"), action: { info.chooseComparisonInputs(session) })
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(info.comparisonSources, id: \.self) { source in card(source) }
                    }
                }
            }
        }.padding(.trailing, 10)
            .frame(minWidth: 320, idealWidth: 350, maxWidth: 400)
    }
    private func card(_ source: URL) -> some View {
        let reference = source == info.analysisReference
        let selected = source == info.analysisSelected
        let select = { info.selectAnalysisSource(source) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { info.setAnalysisReference(source, session: session) } label: {
                    Image(systemName: reference ? "largecircle.fill.circle" : "circle")
                        .frame(width: 16, height: 16)
                }.buttonStyle(.plain).foregroundStyle(reference ? Color.accentColor : .secondary).help(localized("Comparison reference and sync base"))
                    .accessibilityLabel(localized("Reference \(source.lastPathComponent)"))
                    .accessibilityValue(reference ? localized("Selected") : localized("Not selected"))
                SourceSelectionButton(selected: selected, select: select) {
                    Text(source.lastPathComponent).font(.callout.weight(.semibold))
                        .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                if context.analysis.reads[source]?.status == .reading { ActivityIndicator(active: true) }
                HybridDonorBadge(source: source, session: session)
                RPUAvailabilityBadge(state: availability[source], sampleSeconds: info.sampleSeconds, extract: { extract(source) })
                Button { info.removeComparisonInput(source, session: session) } label: {
                    // Center the visible X with the adjacent badge.
                    Image(systemName: "xmark").offset(y: -1).frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).iconHover(.secondary).help(localized("Remove source"))
                .accessibilityLabel(localized("Remove \(source.lastPathComponent)"))
            }
            if let issue = context.analysis.issue(source) {
                HStack(spacing: 8) {
                    Text(issue).inlineFont(.caption1).foregroundStyle(.red).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).help(issue)
                    SourceAnalysisBadge(source: source, action: { context.analysis.retry(source, context: context) })
                }
            }
            if usesShift && !reference {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text(localized("Shift")).foregroundStyle(.secondary)
                        AnalysisTextField(info.analysisShiftPlaceholder(source), text: Binding(get: { info.analysisShift(source) }, set: { info.setAnalysisShift($0, source: source, session: session) }))
                            .frame(width: 85).accessibilityLabel(localized("Shift \(source.lastPathComponent)"))
                            .help(localized("Leave blank for Auto. 0 means no shift. +24 means reference frame 1000 matches source frame 1024."))
                        let error = info.analysisShiftError(source)
                        if let issue = error ?? info.analysisShiftWarning(source) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(error == nil ? Color.orange : .red)
                                .fastHelp(issue).accessibilityLabel(issue)
                        }
                    }.font(.caption).contentShape(Rectangle()).onTapGesture { }
                    Spacer(minLength: 0)
                }.frame(minHeight: 24)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading).help(source.path)
        .background(selected ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle()).onTapGesture(perform: select)
    }
}
