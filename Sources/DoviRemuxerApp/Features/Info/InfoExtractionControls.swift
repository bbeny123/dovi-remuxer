import SwiftUI
import DoviRemuxerCore

struct InfoExtractionControls: View {
    @Bindable var info: InfoModel
    let context: RemuxModel
    let queue: JobQueue
    let availability: [URL: RPUAvailability]
    var aboveList = false

    var body: some View {
        let sources = aboveList ? info.comparisonSources : info.extractionSources
        let missing = sources.filter { availability[$0] == .missing }.count
        let duplicatesList = (info.isComparison || info.usesSourceList) && Set(sources) == Set(info.comparisonSources)
        if aboveList || (missing > 0 && !duplicatesList) {
            RPUExtractionButton(count: missing) { info.extractRPU(aboveList ? sources : nil, context: context, queue: queue) }
                .disabled(context.tools == nil)
                .help(aboveList
                      ? localized("Extract missing RPU for all listed sources, using the selected sample range.")
                      : localized("Extract missing RPU for the current preview, using the selected sample range."))
        }
    }
}

struct RPUExtractionButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                // Neighboring buttons stay in place while the count changes.
                RPUActionLabel(title: localized("RPUs (\(99))")).hidden()
                RPUActionLabel(title: count == 1 ? localized("RPU (\(count))") : localized("RPUs (\(count))"))
            }
        }.disabled(count == 0).fixedSize()
    }
}

struct InfoFPSControl: View {
    @Bindable var info: InfoModel
    var body: some View {
        if info.needsFPSOverride {
            HStack(spacing: 6) {
                Text(localized("FPS")).foregroundStyle(.secondary)
                AnalysisTextField(localized("Auto"), text: $info.fps).frame(width: 75)
                    .accessibilityLabel(localized("FPS Info"))
            }
            .help(localized("Leave blank to detect the frame rate, falling back to 23.976 (24000/1001). Standalone RPU always uses 23.976. A manual value applies to raw HEVC only; container frame rates are unchanged."))
        }
    }
}
