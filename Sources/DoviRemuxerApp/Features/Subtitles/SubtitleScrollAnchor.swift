import SwiftUI

// Lazy stacks can estimate different heights for the same offscreen cues after remounting.
@MainActor final class SubtitleScrollAnchor<ID: Hashable & Sendable> {
    var id: ID?

    var position: ScrollPosition {
        if let id { return ScrollPosition(id: id, anchor: .top) }
        return ScrollPosition(idType: ID.self)
    }
}
