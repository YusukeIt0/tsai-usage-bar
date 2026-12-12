import SwiftUI
import UsageCore

/// The GitHub panel's pull request figures: merged pull requests per month for six months as
/// bars, and for the month picked on them the merged count, revert rate, share closed without
/// merging and lead time. Public repositories count from the start; private ones after the
/// person chooses them on GitHub.
struct PullRequestsSection: View {
    @ObservedObject var source: GitHubSource
    let strings: Strings
    let lang: AppLanguage
    let now: Date
    /// Index into the months; nil shows the latest.
    @State private var picked: Int?

    private var s: Strings { strings }
    private static let barArea: CGFloat = 36

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let stats = source.pullRequests, let last = stats.months.indices.last {
                let i = min(picked ?? last, last)
                header(monthTitle(stats.months[i].month))
                scope(stats)
                bars(stats, picked: i)
                figures(stats.months[i])
                Text(stats.includesPrivate ? "\(s.prNote) \(s.prPrivateRevertNote)" : s.prNote)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if source.pullRequestsFailed {
                    Label("\(s.fetchFailed) · \(s.showingLastValues)", systemImage: "exclamationmark.triangle")
                        .font(.caption2).foregroundStyle(.orange)
                }
            } else {
                header(nil)
                Text(source.pullRequestsFailed ? s.fetchFailed : s.loading).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Parts

    private func header(_ month: String?) -> some View {
        HStack {
            Text(s.prTitle).font(.caption.weight(.semibold))
            Spacer()
            if let month { Text(month).font(.caption2).foregroundStyle(.secondary) }
        }
    }

    /// Which repositories are counted, and the way to choose private ones.
    @ViewBuilder
    private func scope(_ stats: PullRequestStats) -> some View {
        if stats.includesPrivate {
            HStack(alignment: .firstTextBaseline) {
                Text(s.prPrivateIncluded).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(s.prChangeRepositories) { source.choosePrivateRepositories() }
                    .buttonStyle(.link).font(.caption2)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(s.prPublicOnly).font(.caption2).foregroundStyle(.secondary)
                Button(s.prIncludePrivate) { source.choosePrivateRepositories() }
                    .controlSize(.small)
            }
        }
    }

    private func bars(_ stats: PullRequestStats, picked i: Int) -> some View {
        let peak = max(1, stats.months.map(\.merged).max() ?? 0)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(Array(stats.months.enumerated()), id: \.offset) { k, m in
                    Button { picked = k } label: {
                        VStack(spacing: 3) {
                            Text(s.number(m.merged))
                                .font(.system(size: 9).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .frame(height: 11)
                            ZStack(alignment: .bottom) {
                                Color.clear
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(k == i ? Color.accentColor : Color.primary.opacity(0.35))
                                    .frame(height: m.merged > 0 ? max(2, Self.barArea * Double(m.merged) / Double(peak)) : 1)
                            }
                            .frame(height: Self.barArea)
                            Text(monthShort(m.month))
                                .font(.system(size: 9, weight: k == i ? .bold : .regular))
                                .foregroundStyle(k == i ? .primary : .secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(s.prBarLabel(monthLong(m.month), m.merged))
                    .accessibilityAddTraits(k == i ? .isSelected : [])
                }
            }
            Text(s.prMergedPerMonth).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func figures(_ m: PullRequestMonth) -> some View {
        let time = TimeText(lang)
        return VStack(alignment: .leading, spacing: 4) {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    tile(s.prMerged, s.number(m.merged), s.prOpened(m.opened))
                    tile(s.prRevertRate, m.revertRate.map(s.percent) ?? "—",
                         m.merged > 0 ? s.prOfCount(m.reverts, m.merged) : s.prNoPullRequests)
                }
                GridRow {
                    tile(s.prClosedUnmerged, m.closedUnmergedRate.map(s.percent) ?? "—",
                         m.opened > 0 ? s.prOfCount(m.closedUnmerged, m.opened) : s.prNoPullRequests)
                    tile(s.prLeadTime, m.medianLeadTime.map(time.duration) ?? "—", s.prMedian)
                }
            }
            if let median = m.medianLeadTime, let p90 = m.p90LeadTime {
                Text(s.prLeadRange(half: time.duration(median), p90: time.duration(p90)))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tile(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Text(value).font(.headline.monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
    }

    // MARK: Month names

    /// "November 2026", or "December 2026 (so far)" for the current month.
    private func monthTitle(_ key: String) -> String {
        let name = monthLong(key)
        return key == PullRequestQuery.months(endingAt: now, count: 1).last?.key ? s.prMonthSoFar(name) : name
    }

    private func monthLong(_ key: String) -> String { format(key, "yMMMM") }
    private func monthShort(_ key: String) -> String { format(key, "MMM") }

    private func format(_ key: String, _ template: String) -> String {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: 15)) else { return key }
        let f = DateFormatter()
        f.locale = lang.locale
        f.setLocalizedDateFormatFromTemplate(template)
        return f.string(from: date)
    }
}
