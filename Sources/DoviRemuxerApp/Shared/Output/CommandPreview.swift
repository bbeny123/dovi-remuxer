import SwiftUI
import DoviRemuxerCore

struct CommandPreview: View {
    let title: String
    let commands: [String]
    var steps: [String] = []
    var condition: String?
    var copyText: String {
        (steps.map { "# " + $0 } + (condition.map { ["# " + $0] } ?? []) + commands).joined(separator: "\n\n")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.caption.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                copyButton(copyText, label: localized("Copy commands for \(title)"))
            }
            ForEach(steps, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let condition { Label(condition, systemImage: "arrow.triangle.branch").font(.caption.weight(.medium)).foregroundStyle(.orange) }
            ForEach(Array(commands.enumerated()), id: \.offset) { index, command in
                HStack(alignment: .top, spacing: 8) {
                    Text(command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    copyButton(command, label: localized("Copy command \(index + 1) for \(title)"))
                }
            }
        }
    }
    private func copyButton(_ text: String, label: String) -> some View {
        Button {
            NSPasteboard.copy(text)
        } label: { Image(systemName: "doc.on.doc") }
            .buttonStyle(.plain).iconHover().controlSize(.small).disabled(text.isEmpty)
            .help(label).accessibilityLabel(label)
    }
}

extension NSPasteboard {
    static func copy(_ text: String) {
        general.clearContents()
        general.setString(text, forType: .string)
    }
}
