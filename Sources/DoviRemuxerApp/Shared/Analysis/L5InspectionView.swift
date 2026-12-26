import AppKit
import SwiftUI
import DoviRemuxerCore

struct L5InspectionView: View {
    @State var inspection: L5Inspection
    let context: RemuxModel
    let apply: (ActiveArea) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 12, height: 16) }
                    .tint(.red.opacity(0.65))
                    .help(localized("Close")).accessibilityLabel(localized("Close"))
                    .keyboardShortcut("w")
                Text(localized("Inspect L5")).font(.headline)
                if let result = inspection.result {
                    ForEach(result.samples.indices, id: \.self) { sample in
                        Button { inspection.selectSample(sample, context: context) } label: { Text("\(sample + 1)").frame(height: 16) }
                            .tint(result.sampleColor(at: sample)).steadyDisabled(inspection.busy)
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(Color.accentColor.opacity(sample == inspection.selectedSample ? 0.9 : 0), lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                            .accessibilityAddTraits(sample == inspection.selectedSample ? .isSelected : [])
                    }
                }
                Spacer().overlay(alignment: .trailing) { ActivityIndicator(active: inspection.busy) }
                L5DetectionButton(result: inspection.result, automatic: inspection.automaticResult,
                    disabled: inspection.busy || context.tools == nil || inspection.video.pathExtension.lowercased() == "hevc",
                    detect: { inspection.detect(context: context, addingSamples: $0) })
                Button {
                    do { apply(try inspection.validatedArea()) }
                    catch { inspection.captureError = error.localizedDescription }
                } label: { Text(localized("Use L5")).frame(maxWidth: .infinity).frame(height: 16) }
                    .frame(width: L5SampleControls.width)
                    .disabled(inspection.busy || !inspection.canUse)

            }
            HStack(spacing: 8) {
                Text(localized("Frame ≈")).foregroundStyle(.secondary)
                AnalysisTextField("0", value: $inspection.frameNumber) { inspection.capture(context: context) }
                    .frame(width: 85).accessibilityLabel(localized("L5 frame number"))
                let captureDuration = inspection.duration ?? 0
                Slider(value: Binding(get: { Double(inspection.frameNumber) }, set: { inspection.frameNumber = Int($0) }),
                           in: 0...max(1, min(Double(Int.max / 2), captureDuration * inspection.fps - 1)), onEditingChanged: { editing in if !editing { inspection.capture(context: context) } })
                    .disabled(captureDuration <= 0 || inspection.video.pathExtension.lowercased() == "hevc")
                    .accessibilityLabel(localized("L5 sample position"))
                L5SampleControls(actions: inspection.sampleActions, unavailable: inspection.busy ? localized("Loading frame…") : context.tools == nil ? localized("Tools unavailable") : nil, loading: inspection.busy,
                    preview: { inspection.capture(context: context) }, add: { inspection.addSample(context: context) },
                    change: { inspection.changeSample(context: context) })
            }.steadyDisabled(inspection.busy).frame(minHeight: 28)
            if let frame = inspection.frame {
                L5PreviewView(frame: frame, area: $inspection.area,
                    source: inspection.video, preferences: context.l5Preview, defaults: context.configuration.l5Preview,
                    detected: inspection.selectedSample == nil ? inspection.manualArea != nil : inspection.selectedSample.flatMap { inspection.result?.samples[$0].area } != nil, issue: inspection.issue).steadyDisabled(inspection.busy)
            } else if !inspection.started || inspection.busy {
                L5LoadingPreview()
            } else {
                AnalysisPlaceholder(title: localized("Choose a bright scene to check L5"), symbol: "viewfinder", detail: inspection.issue,
                    busy: inspection.busy, actionTitle: localized("Preview"), action: { inspection.capture(context: context) },
                    actionDisabled: inspection.busy || context.tools == nil)
            }
        }.padding(16).frame(width: 960, height: 720)
            .sheetDismissal { dismiss() }
            .onAppear { inspection.start(context: context) }
            .onDisappear { inspection.remember(context: context); inspection.cancel() }
    }
}

struct L5LoadingPreview: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular).accessibilityLabel(localized("Loading frame…"))
            Text(localized("Loading frame…"))
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
