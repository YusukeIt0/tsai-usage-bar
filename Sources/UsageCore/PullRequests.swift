import Foundation

/// One calendar month, in the Mac's time zone, of the pull requests the signed-in account opened.
public struct PullRequestMonth: Codable, Equatable, Sendable {
    /// "yyyy-MM".
    public var month: String
    /// Opened this month, and of those, closed without being merged.
    public var opened: Int
    public var closedUnmerged: Int
    /// Merged this month, and reverts that landed this month.
    public var merged: Int
    public var reverts: Int
    /// Opening to merging for the pull requests merged this month, in seconds. Nil when none was merged.
    public var medianLeadTime: TimeInterval?
    public var p90LeadTime: TimeInterval?

    public init(month: String, opened: Int, closedUnmerged: Int, merged: Int, reverts: Int,
                medianLeadTime: TimeInterval?, p90LeadTime: TimeInterval?) {
        self.month = month
        self.opened = opened
        self.closedUnmerged = closedUnmerged
        self.merged = merged
        self.reverts = reverts
        self.medianLeadTime = medianLeadTime
        self.p90LeadTime = p90LeadTime
    }

    /// Reverts per merged pull request, 0–1. Nil when nothing was merged.
    public var revertRate: Double? { merged > 0 ? Double(reverts) / Double(merged) : nil }
    /// Closed without merging per opened pull request, 0–1. Nil when none was opened.
    public var closedUnmergedRate: Double? { opened > 0 ? Double(closedUnmerged) / Double(opened) : nil }
}

/// The last six months of pull request figures for the GitHub panel.
///
/// Counted: pull requests the signed-in account opened, in the repositories its token can see.
/// That is every public repository, plus the private ones the person installed the TSAI
/// UsageBar GitHub App on ("Pull requests: read"). A revert is a merged pull request whose
/// title starts with "Revert", or a commit pushed straight to a default branch that says
/// "This reverts commit" and came with no pull request. Revert commits that came with a pull
/// request are left to that pull request's title: they can undo work inside the same pull
/// request before it was merged, which reverts nothing that had landed. Without "Contents:
/// read" commit search sees only public repositories, so in private ones only revert pull
/// requests count.
public struct PullRequestStats: Codable, Equatable, Sendable {
    /// Oldest first; the last is the current month.
    public var months: [PullRequestMonth]
    /// True when the app is installed on the account with "Pull requests: read".
    public var includesPrivate: Bool
    /// The installation, for its settings page on GitHub.
    public var installationID: Int?
    public var fetchedAt: Date

    public init(months: [PullRequestMonth], includesPrivate: Bool, installationID: Int?, fetchedAt: Date) {
        self.months = months
        self.includesPrivate = includesPrivate
        self.installationID = installationID
        self.fetchedAt = fetchedAt
    }

    public static let monthCount = 6
    /// GitHub search returns at most 1,000 results per query: 10 pages of 100.
    public static let maxPages = 10
}

/// Building the read-only requests for `PullRequestStats` and reading their replies.
public enum PullRequestQuery {
    public enum Failure: Error, Equatable { case invalid }

    /// A month in the Mac's time zone, from its first moment up to the next month's.
    public struct MonthRange: Equatable, Sendable {
        public var key: String
        public var start: Date
        public var end: Date

        /// GitHub search range, with the time zone offset of each end
        /// ("2026-11-01T00:00:00+09:00..2026-11-30T23:59:59+09:00").
        public func searchRange(timeZone: TimeZone) -> String {
            let f = ISO8601DateFormatter()
            f.timeZone = timeZone
            f.formatOptions = [.withInternetDateTime]
            return "\(f.string(from: start))..\(f.string(from: end.addingTimeInterval(-1)))"
        }
    }

    /// The last `count` months, oldest first, ending with the one containing `now`.
    public static func months(endingAt now: Date, count: Int = PullRequestStats.monthCount,
                              timeZone: TimeZone = .current) -> [MonthRange] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let current = cal.date(from: cal.dateComponents([.year, .month], from: now))!
        return (0..<count).reversed().map { back in
            let start = cal.date(byAdding: .month, value: -back, to: current)!
            let end = cal.date(byAdding: .month, value: 1, to: start)!
            let c = cal.dateComponents([.year, .month], from: start)
            return MonthRange(key: String(format: "%04d-%02d", c.year!, c.month!), start: start, end: end)
        }
    }

    /// GitHub logins are letters, digits and single hyphens. Anything else is refused so
    /// it can never change a query.
    public static func isValidLogin(_ login: String) -> Bool {
        !login.isEmpty && login.count <= 39 && login.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }

    // MARK: Pull requests (GraphQL search)

    static let mergedFields = "issueCount pageInfo { hasNextPage endCursor } nodes { ... on PullRequest { createdAt mergedAt title } }"

    /// One query for every month: opened, closed without merging (counts only), and the first
    /// 100 merged pull requests. Only reads.
    public static func overviewQuery(login: String, months: [MonthRange], timeZone: TimeZone = .current) -> String {
        var parts: [String] = []
        for (i, m) in months.enumerated() {
            let range = m.searchRange(timeZone: timeZone)
            parts.append("o\(i): search(query: \(literal("is:pr author:\(login) created:\(range)")), type: ISSUE, first: 0) { issueCount }")
            parts.append("c\(i): search(query: \(literal("is:pr author:\(login) is:closed is:unmerged created:\(range)")), type: ISSUE, first: 0) { issueCount }")
            parts.append("m\(i): search(query: \(literal(mergedSearch(login: login, month: m, timeZone: timeZone))), type: ISSUE, first: 100) { \(mergedFields) }")
        }
        return "query { \(parts.joined(separator: " ")) }"
    }

    /// The next 100 merged pull requests of one month.
    public static func mergedPageQuery(login: String, month: MonthRange, after cursor: String, timeZone: TimeZone = .current) -> String {
        "query { m: search(query: \(literal(mergedSearch(login: login, month: month, timeZone: timeZone))), type: ISSUE, first: 100, after: \(literal(cursor))) { \(mergedFields) } }"
    }

    static func mergedSearch(login: String, month: MonthRange, timeZone: TimeZone) -> String {
        "is:pr author:\(login) merged:\(month.searchRange(timeZone: timeZone))"
    }

    /// A GraphQL string literal (JSON string syntax is the same).
    static func literal(_ s: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }

    public struct MergedPullRequest: Equatable, Sendable {
        public var createdAt: Date
        public var mergedAt: Date
        public var title: String
        public init(createdAt: Date, mergedAt: Date, title: String) {
            self.createdAt = createdAt
            self.mergedAt = mergedAt
            self.title = title
        }
    }

    public struct MergedPage: Equatable, Sendable {
        public var total: Int
        public var pullRequests: [MergedPullRequest]
        /// Set when more pages follow.
        public var nextCursor: String?
    }

    public struct Overview: Equatable, Sendable {
        public var opened: [Int]
        public var closedUnmerged: [Int]
        public var merged: [MergedPage]
    }

    public static func parseOverview(_ data: Data, monthCount: Int) throws -> Overview {
        let root = try dataObject(data)
        var o = Overview(opened: [], closedUnmerged: [], merged: [])
        for i in 0..<monthCount {
            guard let opened = (root["o\(i)"] as? [String: Any])?["issueCount"] as? Int,
                  let closed = (root["c\(i)"] as? [String: Any])?["issueCount"] as? Int,
                  let merged = root["m\(i)"] as? [String: Any] else { throw Failure.invalid }
            o.opened.append(opened)
            o.closedUnmerged.append(closed)
            o.merged.append(try mergedPage(merged))
        }
        return o
    }

    public static func parseMergedPage(_ data: Data) throws -> MergedPage {
        guard let m = try dataObject(data)["m"] as? [String: Any] else { throw Failure.invalid }
        return try mergedPage(m)
    }

    static func mergedPage(_ m: [String: Any]) throws -> MergedPage {
        guard let total = m["issueCount"] as? Int, let nodes = m["nodes"] as? [[String: Any]] else { throw Failure.invalid }
        let info = m["pageInfo"] as? [String: Any]
        let prs: [MergedPullRequest] = nodes.compactMap { n in
            guard let c = (n["createdAt"] as? String).flatMap(date), let mg = (n["mergedAt"] as? String).flatMap(date) else { return nil }
            return MergedPullRequest(createdAt: c, mergedAt: mg, title: n["title"] as? String ?? "")
        }
        let next = (info?["hasNextPage"] as? Bool) == true ? info?["endCursor"] as? String : nil
        return MergedPage(total: total, pullRequests: prs, nextCursor: next)
    }

    /// The reply's `data`, refusing replies that carry GraphQL errors.
    static func dataObject(_ data: Data) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["errors"] == nil, let d = root["data"] as? [String: Any] else { throw Failure.invalid }
        return d
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    /// "Revert …", "Revert: …", "revert(scope): …": GitHub's Revert button and the usual conventions.
    public static func isRevertTitle(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.hasPrefix("revert") else { return false }
        guard let next = t.dropFirst("revert".count).first else { return true }
        return " \"'“:(!".contains(next)
    }

    // MARK: Revert commits (REST commit search)

    /// Commits by the account on default branches since `start` that say "This reverts commit".
    /// Commit search covers default branches only, and only repositories the token can read.
    public static func revertCommitsPath(login: String, since start: Date, timeZone: TimeZone = .current) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime]
        let q = "author:\(login) committer-date:>=\(f.string(from: start)) \"This reverts commit\""
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=:\"")
        return "/search/commits?q=\(q.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")&per_page=100"
    }

    public struct RevertCommit: Equatable, Sendable {
        public var owner: String
        public var repo: String
        public var sha: String
        public var committedAt: Date
        public init(owner: String, repo: String, sha: String, committedAt: Date) {
            self.owner = owner
            self.repo = repo
            self.sha = sha
            self.committedAt = committedAt
        }
    }

    public static func parseRevertCommits(_ data: Data) throws -> [RevertCommit] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { throw Failure.invalid }
        return items.compactMap { item in
            guard let sha = item["sha"] as? String,
                  let full = (item["repository"] as? [String: Any])?["full_name"] as? String,
                  let when = ((item["commit"] as? [String: Any])?["committer"] as? [String: Any])?["date"] as? String,
                  let d = date(when) else { return nil }
            let parts = full.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return RevertCommit(owner: parts[0], repo: parts[1], sha: sha, committedAt: d)
        }
    }

    /// Whether each commit came in with a merged pull request.
    public static func associatedQuery(_ commits: [RevertCommit]) -> String {
        let parts = commits.enumerated().map { i, c in
            "r\(i): repository(owner: \(literal(c.owner)), name: \(literal(c.repo))) { object(oid: \(literal(c.sha))) { ... on Commit { associatedPullRequests(first: 5) { nodes { merged } } } } }"
        }
        return "query { \(parts.joined(separator: " ")) }"
    }

    /// The commits that came with no merged pull request: pushed straight to the branch.
    public static func directCommits(_ data: Data, commits: [RevertCommit]) throws -> [RevertCommit] {
        let root = try dataObject(data)
        return try commits.enumerated().compactMap { i, c in
            guard let repo = root["r\(i)"] as? [String: Any] else { throw Failure.invalid }
            let nodes = (((repo["object"] as? [String: Any])?["associatedPullRequests"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            return nodes.contains { ($0["merged"] as? Bool) == true } ? nil : c
        }
    }

    // MARK: Figures

    /// Median and 90th percentile (nearest rank) of the lead times.
    public static func leadTimes(_ prs: [MergedPullRequest]) -> (median: TimeInterval, p90: TimeInterval)? {
        let t = prs.map { max(0, $0.mergedAt.timeIntervalSince($0.createdAt)) }.sorted()
        guard !t.isEmpty else { return nil }
        let median = t.count % 2 == 1 ? t[t.count / 2] : (t[t.count / 2 - 1] + t[t.count / 2]) / 2
        let rank = Int((0.9 * Double(t.count)).rounded(.up)) - 1
        return (median, t[min(max(rank, 0), t.count - 1)])
    }

    /// The figures for each month. `merged` holds every page read for that month.
    public static func stats(months: [MonthRange], opened: [Int], closedUnmerged: [Int],
                             merged: [(total: Int, pullRequests: [MergedPullRequest])],
                             directReverts: [RevertCommit], includesPrivate: Bool, installationID: Int?,
                             now: Date) -> PullRequestStats {
        let out = months.enumerated().map { i, m in
            let prs = merged[i].pullRequests
            let direct = directReverts.filter { $0.committedAt >= m.start && $0.committedAt < m.end }.count
            let lead = leadTimes(prs)
            return PullRequestMonth(month: m.key, opened: opened[i], closedUnmerged: closedUnmerged[i],
                                    merged: merged[i].total, reverts: prs.filter { isRevertTitle($0.title) }.count + direct,
                                    medianLeadTime: lead?.median, p90LeadTime: lead?.p90)
        }
        return PullRequestStats(months: out, includesPrivate: includesPrivate, installationID: installationID, fetchedAt: now)
    }

    // MARK: Installation

    /// From `GET /user/installations`: the app's installation on the account itself, when it
    /// may read pull requests. Installations on organisations are not counted.
    public static func installation(_ data: Data, login: String) throws -> (id: Int, readsPullRequests: Bool)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["installations"] as? [[String: Any]] else { throw Failure.invalid }
        for i in list {
            guard let account = (i["account"] as? [String: Any])?["login"] as? String,
                  account.caseInsensitiveCompare(login) == .orderedSame, let id = i["id"] as? Int else { continue }
            let pulls = (i["permissions"] as? [String: Any])?["pull_requests"] as? String
            return (id, pulls == "read" || pulls == "write")
        }
        return nil
    }
}

public enum PullRequestStore {
    public static func url(paths: AppPaths) -> URL { paths.supportDirectory.appendingPathComponent("github-pull-requests.json") }

    public static func load(paths: AppPaths) -> PullRequestStats? {
        guard let data = try? Data(contentsOf: url(paths: paths)) else { return nil }
        return try? SnapshotStore.decoder.decode(PullRequestStats.self, from: data)
    }

    public static func save(_ stats: PullRequestStats, paths: AppPaths) throws {
        try writeAtomically(try SnapshotStore.encoder.encode(stats), to: url(paths: paths), permissions: 0o600)
    }

    public static func remove(paths: AppPaths) { try? FileManager.default.removeItem(at: url(paths: paths)) }
}
