import SwiftUI
import DoviRemuxerCore

struct CheckAssessment {
    static let issueStatuses: [CheckStatus] = [.error, .warning, .review]
    let counts: [CheckStatus: Int]
    let rpuUnchecked: Bool

    init(_ findings: [CheckFinding], rpuUnchecked: Bool = false) {
        counts = findings.reduce(into: [:]) { $0[$1.status, default: 0] += 1 }
        self.rpuUnchecked = rpuUnchecked
    }
    var status: CheckStatus? {
        if let issue = Self.issueStatuses.first(where: { count($0) > 0 }) { return issue }
        guard !rpuUnchecked else { return nil }
        return count(.ok) > 0 ? .ok : .skipped
    }
    var hasIssues: Bool { Self.issueStatuses.contains { count($0) > 0 } }
    func count(_ status: CheckStatus) -> Int { counts[status, default: 0] }
}

extension CheckReport {
    var assessment: CheckAssessment { CheckAssessment(findings, rpuUnchecked: rpuUnchecked) }
    var displaySize: String {
        if stamp.size < 1_000_000 { return "1 MB" }
        if stamp.size < 100_000_000 {
            return (Double(stamp.size) / 1_000_000).formatted(.number.precision(.fractionLength(0))) + " MB"
        }
        let decimals = stamp.size >= 100_000_000_000 ? 0 : 1
        return (Double(stamp.size) / 1_000_000_000).formatted(.number.precision(.fractionLength(decimals))) + " GB"
    }
}

struct CheckStatusLabel: View {
    let status: CheckStatus
    var count: Int? = nil

    var body: some View {
        Text(count.map { status.title + ": " + $0.formatted() } ?? status.title)
            .foregroundStyle(count == 0 ? Color.secondary : status.color).fixedSize()
    }
}

struct CheckStatusBadge: View {
    let status: CheckStatus
    var retry = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: retry ? "arrow.clockwise" : status.symbol).frame(width: 12)
            Text(status.title)
        }.foregroundStyle(status.color)
            .font(.caption).padding(.horizontal, 6).frame(height: 14)
            .background(status.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
    }
}

struct CheckSummary: View {
    let assessment: CheckAssessment
    var allIssues = false

    var body: some View {
        HStack(spacing: 6) {
            let issues = CheckAssessment.issueStatuses.filter { allIssues || assessment.count($0) > 0 }
            if assessment.hasIssues {
                ForEach(Array(issues.enumerated()), id: \.element) { index, status in
                    if index > 0 { separator }
                    CheckStatusLabel(status: status, count: assessment.count(status))
                }
            } else if let status = assessment.status {
                CheckStatusLabel(status: status)
            }
        }.font(.callout.weight(.semibold))
    }
    private var separator: some View {
        Text("·").foregroundStyle(.secondary).fontWeight(.regular).accessibilityHidden(true)
    }
}

extension CheckStatus {
    var color: Color {
        switch self { case .error: .red; case .warning: .orange; case .review: .cyan; case .ok: .green; case .info, .skipped: .secondary }
    }
    var symbol: String {
        switch self { case .error: "xmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .review: "questionmark.circle.fill"; case .ok: "checkmark.circle.fill"; case .info: "info.circle"; case .skipped: "minus.circle" }
    }
}
