import SwiftUI

struct AnalysisPlaceholder: View {
    let title: String
    let symbol: String
    var detail: String? = nil
    var busy = false
    var loadingOnly = false
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var actionDisabled = false

    var body: some View {
        DelayedActivity(active: busy) { loading in
            if busy && loadingOnly {
                ZStack {
                    Color.clear
                    if loading { ProgressView().controlSize(.regular).accessibilityLabel(title) }
                }
            } else {
                ViewThatFits(in: .vertical) {
                    ContentUnavailableView {
                        if loading {
                            VStack(spacing: 12) {
                                ProgressView().controlSize(.regular)
                                Text(title)
                            }
                        } else { Label(title, systemImage: symbol) }
                    } description: {
                        if let detail { Text(detail) }
                    } actions: {
                        actionButton
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        if loading { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        else { Image(systemName: symbol).accessibilityHidden(true) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).fontWeight(.semibold)
                            if let detail { Text(detail).font(.caption).lineLimit(1).help(detail) }
                        }.foregroundStyle(.secondary)
                        actionButton.fixedSize()
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var actionButton: some View {
        if !busy, let actionTitle, let action {
            Button(actionTitle, action: action).disabled(actionDisabled)
                .accessibilityIdentifier("analysis-placeholder-action")
        }
    }
}

/// Reserve the same space while idle, so starting work cannot move adjacent controls.
struct ActivityIndicator: View {
    let active: Bool
    var body: some View {
        DelayedActivity(active: active) { visible in
            if visible { ProgressView().controlSize(.small) }
            else { Color.clear }
        }.frame(width: 16, height: 16).accessibilityHidden(!active)
    }
}

/// Cache hits and brief metadata checks should finish before showing a spinner.
struct DelayedActivity<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: (Bool) -> Content
    @State private var visible = false

    var body: some View {
        content(active && visible)
            .task(id: active) {
                visible = false
                guard active else { return }
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                visible = true
            }
    }
}
