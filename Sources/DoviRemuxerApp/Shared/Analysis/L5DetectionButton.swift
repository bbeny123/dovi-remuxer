import SwiftUI
import DoviRemuxerCore

struct L5DetectionButton: View {
    private static let width: CGFloat = 136
    private static let statusWidth: CGFloat = 22
    let result: L5Detection?
    let automatic: L5Detection?
    var disabled = false
    let detect: (_ addingSamples: Bool) -> Void

    private var canAddAutomaticSamples: Bool {
        guard let result, result.hasSampleCapacity else { return false }
        guard let automatic else { return true }
        return result.addingSamples(from: automatic).samples.count > result.samples.count
    }

    var body: some View {
        HStack(spacing: 6) {
            if let result, !result.samples.isEmpty {
                if result.matchesAutomatic(automatic) {
                    let retry = result.samples.contains { $0.frame == nil }
                    Button { detect(false) } label: {
                        Text(retry ? localized("Retry detection") : localized("Detected"))
                            .fixedSize().frame(maxWidth: .infinity).frame(height: 16)
                    }
                        .disabled(disabled || !retry)
                        .frame(width: Self.width - Self.statusWidth)
                } else {
                    Menu {
                        Button(localized("Add automatic samples")) { detect(true) }.disabled(!canAddAutomaticSamples)
                        Button(localized("Replace all with automatic samples")) { detect(false) }
                    } label: { Text(localized("Auto detect")).fixedSize().frame(maxWidth: .infinity).frame(height: 16) }
                        .menuStyle(.button).disabled(disabled).accessibilityLabel(localized("Auto detect"))
                        .frame(width: Self.width - Self.statusWidth)
                }
                Image(systemName: result.sampleStatus.symbol)
                    .foregroundStyle(result.sampleStatus.color)
                    .frame(width: 16, height: 16)
                    .accessibilityLabel(result.detectionHelp)
                    .fastHelp(result.detectionHelp, width: nil)
            } else {
                Button { detect(false) } label: { Text(localized("Auto detect")).fixedSize().frame(maxWidth: .infinity).frame(height: 16) }
                    .disabled(disabled).accessibilityLabel(localized("Auto detect"))
                    .frame(width: Self.width)
            }
        }.frame(width: Self.width)
    }
}

extension L5Detection {
    func matchesAutomatic(_ automatic: L5Detection?) -> Bool {
        guard let automatic, !samples.isEmpty, samples.count == automatic.samples.count else { return false }
        let current = samples.sorted { $0.requestedSeconds < $1.requestedSeconds }
        let original = automatic.samples.sorted { $0.requestedSeconds < $1.requestedSeconds }
        return zip(current, original).allSatisfy {
            $0.requestedSeconds == $1.requestedSeconds && $0.frame?.seconds == $1.frame?.seconds
                && $0.area == $1.area && $0.issue == $1.issue
        }
    }
    static let sampleLimit = L5DetectionSettings.sampleCountRange.upperBound
    var hasSampleCapacity: Bool { samples.count < Self.sampleLimit }
    private var singleSample: Bool { samples.count == 1 && validCount == 1 }
    var sampleStatus: (symbol: String, color: Color) {
        if singleSample { return ("checkmark", .secondary) }
        if status == .consistent { return ("checkmark.circle.fill", .green) }
        return ("exclamationmark.triangle.fill", validCount == 0 ? .red : .orange)
    }
    var sampleStatusText: String { singleSample ? localized("1 sample") : statusText }

    func addingSamples(from automatic: L5Detection) -> L5Detection {
        var added: [L5Sample] = []
        for sample in automatic.samples {
            guard samples.count + added.count < Self.sampleLimit else { break }
            let duplicate = (samples + added).contains { existing in
                if let frame = sample.frame, existing.frame != nil { return existing.matchesFrame(frame) }
                return abs(existing.requestedSeconds - sample.requestedSeconds) < 0.001
            }
            if !duplicate { added.append(sample) }
        }
        return L5Detection(video: video, samples: added + samples)
    }

    func sampleColor(at index: Int) -> Color {
        guard samples[index].area != nil else { return .red }
        guard issue(at: index) == nil else { return .orange }
        return samples[index].area == majorityArea ? .green : .orange
    }

    var detectionHelp: String {
        var lines = [localized("Sample results")]
        if singleSample { return (lines + [localized("One sample — add more to compare")]).joined(separator: "\n") }
        if let majorityArea {
            let matching = samples.indices.filter { issue(at: $0) == nil && samples[$0].area == majorityArea }.count
            lines.append(localized("Matching: \(matching)/\(samples.count)"))
            let different = validCount - matching
            if different > 0 { lines.append(localized("Different: \(different)/\(samples.count)")) }
        } else { lines += [localized("No majority"), localized("Analysed: \(validCount)/\(samples.count)")] }
        let unresolved = samples.count - validCount
        if unresolved > 0 { lines.append(localized("Unresolved: \(unresolved)/\(samples.count)")) }
        return lines.joined(separator: "\n")
    }
}
