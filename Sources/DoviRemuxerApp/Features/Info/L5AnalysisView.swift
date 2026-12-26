import SwiftUI
import DoviRemuxerCore

struct L5AnalysisView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue

    private var canAutoDetect: Bool { info.captureSource.map { $0.pathExtension.lowercased() != "hevc" } ?? false }
    var body: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                content.frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
        .onAppear { info.prepareL5Preview(context: context) }
        .onDisappear { info.rememberL5Preview(context: context) }
        .onChange(of: info.captureSource) { info.prepareL5Preview(context: context) }
        .onChange(of: context.analysis.revision) { info.updateL5Video(context: context) }
        .onChange(of: context.configuration.l5Settings) { info.prepareL5Preview(context: context) }
        .onChange(of: info.captured?.image) { info.rememberL5Preview(context: context) }
    }
    private var content: some View {
        VStack(spacing: 10) {
            AnalysisSourceField(title: localized("Source"), url: info.captureSource, session: context.session,
                types: InfoModel.videoTypes, choose: { info.chooseCapture(context.session) },
                set: { info.setCaptureInput($0, session: context.session) }, compact: true, showsTitle: false,
                dropInputs: { info.acceptDrop($0, session: context.session) },
                automatic: info.captureChoice.isAutomatic, useAutomatic: { info.useAutomaticCapture(context.session) })
            if let result = info.l5Detection { samples(result) }
            HStack(spacing: 8) {
                Text(localized("Frame ≈")).foregroundStyle(.secondary)
                AnalysisTextField("1000", value: $info.captureIndex) { info.perform(.capture, context: context, queue: queue) }.frame(width: 85).steadyDisabled(info.busy).accessibilityLabel(localized("L5 frame number"))
                Slider(value: Binding(get: { max(0, min(Double(info.captureIndex), info.captureSliderMaximum)) }, set: { info.captureIndex = Int($0) }),
                       in: 0...info.captureSliderMaximum, onEditingChanged: { editing in
                    if !editing { info.perform(.capture, context: context, queue: queue) }
                }).steadyDisabled(info.busy).disabled(info.captureDuration == nil || !canAutoDetect).accessibilityLabel(localized("L5 sample position"))
                L5SampleControls(actions: info.l5SampleActions,
                    unavailable: info.busy ? localized("Loading frame…") : info.captureSource == nil ? localized("Add source…")
                        : context.tools == nil ? localized("Tools unavailable") : nil, loading: info.busy,
                    preview: { info.perform(.capture, context: context, queue: queue) },
                    add: { info.addL5Sample(context: context) }, change: { info.changeL5Sample(context: context) })
                Text("·").foregroundStyle(.tertiary)
                L5DetectionButton(result: info.l5Detection, automatic: info.automaticL5Detection,
                    disabled: info.busy || !canAutoDetect || context.tools == nil,
                    detect: { info.perform(.detectL5, context: context, queue: queue, addingL5Samples: $0) })
            }.frame(minHeight: 28)
            if info.needsFPSOverride { HStack { Spacer(); InfoFPSControl(info: info) } }
            if let frame = info.captured, let source = info.captureSource {
                L5PreviewView(frame: frame, area: $info.area, source: source, preferences: context.l5Preview,
                    defaults: context.configuration.l5Preview, detected: info.captureDetected, issue: info.l5PreviewIssue)
                    .steadyDisabled(info.busy)
                    .frame(minHeight: 240)
            } else if info.busy {
                L5LoadingPreview()
            } else {
                AnalysisPlaceholder(title: info.l5PreviewIssue == nil ? localized("Choose a bright scene to check L5") : localized("Preview unavailable"),
                    symbol: "viewfinder", detail: info.captureError ?? info.l5PreviewIssue,
                    busy: info.busy, actionTitle: info.captureSource == nil ? localized("Add source…") : localized("Preview"), action: {
                        if info.captureSource == nil { info.chooseCapture(context.session) }
                        else { info.perform(.capture, context: context, queue: queue) }
                    }, actionDisabled: info.busy || context.tools == nil)
            }
        }
    }
    private func samples(_ result: L5Detection) -> some View {
        L5SamplesLayout {
            ForEach(result.samples.indices, id: \.self) { index in
                let sample = result.samples[index], issue = result.issue(at: index)
                Button { info.selectL5Sample(index) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Image(systemName: issue == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(result.sampleColor(at: index))
                            Text("\(index + 1) · \((try? MediaTime.timestamp(sample.frame?.seconds ?? sample.requestedSeconds))?.dropLast(4) ?? "—")")
                                .fontWeight(.medium)
                        }
                        ZStack(alignment: .leading) {
                            Text("T 888 · B 888 · L 0 · R 0").hidden().accessibilityHidden(true)
                            if let area = sample.area {
                                Text("T \(area.top) · B \(area.bottom) · L \(area.left) · R \(area.right)")
                            } else { Text(localized("Inconclusive")).foregroundStyle(.orange) }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    .font(.callout).fixedSize().padding(10)
                    .background(info.selectedL5Sample == index ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).buttonHover().steadyDisabled(info.busy)
                    .accessibilityLabel(localized("L5 sample \(index + 1)"))
                    .accessibilityValue(issue ?? sample.area?.text ?? localized("Inconclusive"))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct L5SamplesLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let frames = frames(width: width, subviews: subviews), contentWidth = frames.map(\.maxX).max() ?? 0
        return CGSize(width: width.isFinite ? max(width, contentWidth) : contentWidth, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x = frame.maxX + spacing; rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}
