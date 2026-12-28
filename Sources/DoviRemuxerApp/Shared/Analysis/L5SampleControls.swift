import SwiftUI
import DoviRemuxerCore

struct L5SampleActions {
    let result: L5Detection?
    let selectedIndex: Int?
    let frame: CapturedFrame?
    let frameNumber: Int
    let area: ActiveArea
    let sourceIsCurrent: Bool

    private var selected: L5Sample? {
        guard let selectedIndex, let result, result.samples.indices.contains(selectedIndex) else { return nil }
        return result.samples[selectedIndex]
    }
    var removesSample: Bool {
        guard let selected, let result else { return false }
        let seconds = selected.frame?.seconds ?? selected.requestedSeconds
        let sameFrame = frame.map { selected.matchesFrame($0) } ?? (selected.frame == nil)
        return sameFrame && frameNumber == Int((seconds * result.video.fps).rounded()) && area == (selected.area ?? ActiveArea())
    }
    private var previewIssue: String? {
        guard sourceIsCurrent else { return localized("Source changed — preview again") }
        guard let frame, frame.isCurrent, frameNumber == Int((frame.seconds * frame.video.fps).rounded()) else { return localized("Preview the selected frame first") }
        do { try area.validate(width: frame.video.width, height: frame.video.height, includeL5Prefix: false); return nil }
        catch { return error.localizedDescription }
    }
    var addIssue: String? {
        if let previewIssue { return previewIssue }
        if result?.hasSampleCapacity == false { return localized("Maximum 12 samples") }
        if let frame, result?.samples.contains(where: { $0.matchesFrame(frame) }) == true {
            return localized("This frame is already a sample")
        }
        return nil
    }
    var changeIssue: String? {
        guard selected != nil else { return localized("Select a sample first") }
        guard sourceIsCurrent else { return localized("Source changed — preview again") }
        if removesSample { return nil }
        if let previewIssue { return previewIssue }
        if let frame, result?.samples.enumerated().contains(where: { $0.offset != selectedIndex && $0.element.matchesFrame(frame) }) == true {
            return localized("Another sample already uses this frame")
        }
        return nil
    }
    var changeTitle: String { removesSample ? localized("Remove sample") : localized("Replace sample") }
}

struct L5SampleControls: View {
    static let spacing: CGFloat = 8
    static let buttonWidth: CGFloat = 32
    static let width = buttonWidth * 2 + spacing

    let actions: L5SampleActions
    let unavailable: String?
    var loading = false
    let preview: () -> Void
    let add: () -> Void
    let change: () -> Void

    var body: some View {
        let needsPreview = actions.frame == nil && !loading
        HStack(spacing: Self.spacing) {
            Button(action: needsPreview ? preview : add) {
                Image(systemName: needsPreview ? "eye" : "plus").frame(maxWidth: .infinity).frame(height: 16)
            }
            .frame(width: Self.buttonWidth)
            .disabled(unavailable != nil || !needsPreview && actions.addIssue != nil)
            .help(unavailable ?? (needsPreview ? localized("Preview selected frame") : actions.addIssue ?? localized("Add sample")))
            .accessibilityLabel(needsPreview ? localized("Preview") : localized("Add sample"))

            Button(action: change) {
                Image(systemName: actions.removesSample ? "minus" : "arrow.left.arrow.right").frame(maxWidth: .infinity).frame(height: 16)
            }
            .frame(width: Self.buttonWidth)
            .disabled(unavailable != nil || actions.changeIssue != nil)
            .help(unavailable ?? actions.changeIssue ?? actions.changeTitle)
            .accessibilityLabel(actions.changeTitle)
        }.fixedSize(horizontal: true, vertical: false)
    }
}
