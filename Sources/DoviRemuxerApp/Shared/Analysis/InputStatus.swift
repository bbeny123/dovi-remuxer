import DoviRemuxerCore

enum InputStatus: String {
    case pending = "Queued", reading = "Analyzing…", ready = "Ready"
    case failed = "Error"

    var title: String {
        switch self {
        case .pending: localized("Queued")
        case .reading: localized("Analyzing…")
        case .ready: localized("Ready")
        case .failed: localized("Error")
        }
    }
}
