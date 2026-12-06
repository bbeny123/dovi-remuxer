import SwiftUI
import DoviRemuxerCore

struct FileLoadButton: View {
    let title: String
    @Binding var file: URL?
    var required = false
    var error: String? = nil
    var validating = false
    var details: String? = nil
    var removeTitle = localized("Remove file")
    let choose: () -> Void
    var saveExample: (() -> Void)? = nil

    var body: some View {
        Button(action: choose) {
            Image(systemName: "doc.badge.arrow.up").frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(.body).iconHover(color).fastHelp(help)
        .accessibilityLabel(title)
        .contextMenu {
            if let saveExample { Button(localized("Save example…"), action: saveExample) }
            if file != nil { Button(removeTitle) { file = nil } }
        }
    }
    private var color: Color {
        if error != nil { return .red }
        guard file != nil else { return required ? .orange : .secondary }
        return validating ? .secondary : .green
    }
    private var help: String {
        let status: String
        if let error { status = error }
        else if file == nil { status = required ? localized("Choose a file.") : localized("No file selected.") }
        else { status = validating ? localized("Validating file…") : localized("Loaded file") }
        let actions = file != nil || saveExample != nil
            ? localized("Click to choose a file. Right-click for options.") : localized("Click to choose a file.")
        return status + (file.map { "\n\n" + $0.path } ?? "") + (details.map { "\n\n" + $0 } ?? "") + "\n\n" + actions
    }
}
