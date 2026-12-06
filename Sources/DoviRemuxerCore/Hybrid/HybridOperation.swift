import Foundation

public enum HybridChapterSource: String, CaseIterable, Sendable {
    case none, base, donor
    public var title: String { switch self { case .none: localized("None"); case .base: localized("Base"); case .donor: localized("Donor") } }
}

public enum SourceRPUState: Sendable { case unknown, present, absent }

public enum HybridRPUSource: String, CaseIterable, Sendable {
    case base, donor, generate
    public var title: String { switch self { case .base: localized("Base"); case .donor: localized("Donor"); case .generate: localized("Generate") } }
}
public enum HybridMethod: String, CaseIterable, Sendable {
    case transfer, replace
    public var title: String { self == .transfer ? localized("Transfer levels") : localized("Replace RPU") }
}
public enum HybridLevelPreset: String, CaseIterable, Sendable {
    case cm40, generated, custom
    public var title: String { switch self { case .cm40: localized("CM v4.0"); case .generated: localized("Generated RPU"); case .custom: localized("Custom") } }
    public var levels: [Int]? { switch self { case .cm40: HybridOptions.standardLevels; case .generated: HybridOptions.generatedLevels; case .custom: nil } }
}

public enum HybridOperation: String, CaseIterable, Codable, Sendable {
    case base = "Base RPU", transfer = "Transfer levels", donor = "Full donor RPU", generateTransfer = "Generate + transfer", generateInject = "Generate + full inject"
    public var source: HybridRPUSource { switch self { case .base: .base; case .transfer, .donor: .donor; case .generateTransfer, .generateInject: .generate } }
    public var method: HybridMethod { self == .transfer || self == .generateTransfer ? .transfer : .replace }
    public var generates: Bool { self == .generateTransfer || self == .generateInject }
    public var title: String {
        switch self {
        case .base: localized("Base RPU")
        case .transfer: localized("Transfer levels")
        case .donor: localized("Full donor RPU")
        case .generateTransfer: localized("Generate + transfer")
        case .generateInject: localized("Generate + full inject")
        }
    }
    public func available(base: SourceRPUState, donor: SourceRPUState, hasDonor: Bool) -> Bool {
        switch self {
        case .base: base != .absent
        case .transfer: base == .present && hasDonor && donor == .present
        case .donor: hasDonor && donor == .present
        case .generateTransfer: base == .present
        case .generateInject: true
        }
    }
}
