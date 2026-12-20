import SwiftUI

// Lazy stacks can estimate different heights for the same offscreen cues after remounting.
@MainActor final class SubtitleScrollAnchor<ID: Hashable & Sendable> {
    var id: ID?
    var isAtBottom = false
    private var navigationTop: ID?

    var position: ScrollPosition {
        if let id { return ScrollPosition(id: id, anchor: .top) }
        return ScrollPosition(idType: ID.self)
    }

    func beginNavigation(to destination: ID, visible: Set<ID>) {
        // Jumping to the current top or a visible cue at the bottom may leave the viewport unchanged.
        navigationTop = id == destination || (isAtBottom && visible.contains(destination)) ? id : nil
    }

    func updateVisible(_ visible: Set<ID>, first: ID?, requested: ID?) -> Bool {
        guard let first else { return false }
        id = first
        guard let requested else { navigationTop = nil; return false }
        if first == requested {
            navigationTop = first
            return false
        }
        if let navigationTop, first != navigationTop {
            self.navigationTop = nil
            return true
        }
        // SwiftUI can show the destination below the top, especially near the end.
        if visible.contains(requested) { navigationTop = first }
        return false
    }
}
