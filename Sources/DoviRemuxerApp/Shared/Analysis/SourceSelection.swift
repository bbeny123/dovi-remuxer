import Foundation

/// A manual choice survives reordering, but not removal from the shared list.
struct SourceSelection {
    private(set) var manual: URL?
    var isAutomatic: Bool { manual == nil }

    mutating func select(_ url: URL?) { manual = url?.resolvingSymlinksInPath() }

    mutating func resolve(in inputs: [URL], types: Set<String>) -> URL? {
        if let manual, !inputs.contains(manual) || !types.contains(manual.pathExtension.lowercased()) { self.manual = nil }
        return manual ?? inputs.first { types.contains($0.pathExtension.lowercased()) }
    }
}
