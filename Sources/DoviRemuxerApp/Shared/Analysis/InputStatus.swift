import DoviRemuxerCore

enum InputStatus {
    case pending, reading, ready, failed

    var title: String {
        switch self {
        case .pending: localized("Queued")
        case .reading: localized("Analyzing…")
        case .ready: localized("Ready")
        case .failed: localized("Error")
        }
    }
}
