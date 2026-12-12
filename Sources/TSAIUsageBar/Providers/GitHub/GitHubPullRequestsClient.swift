import Foundation
import UsageCore

/// Reads the last six months of the account's pull request figures (see `PullRequestStats`).
/// Public repositories need no permission. Private ones are counted once the person installs
/// the app on them, which grants "Pull requests: read"; nothing here writes.
enum GitHubPullRequestsClient {
    /// The app's page on GitHub for installing it and choosing repositories.
    static let installURL = URL(string: "https://github.com/apps/tsai-usagebar/installations/new")!

    /// The installation's settings on GitHub, where the chosen repositories can be changed.
    static func installationURL(_ id: Int) -> URL { URL(string: "https://github.com/settings/installations/\(id)")! }

    static func read(now: Date = Date(), timeZone: TimeZone = .current) async -> Result<PullRequestStats, ProviderError> {
        do {
            guard let token = try await GitHubAuth.validAccessToken() else { return .failure(.notSignedIn) }
            guard let login = try await login(token: token) else { return .failure(.failed(nil)) }
            guard PullRequestQuery.isValidLogin(login) else { return .failure(.failed(nil)) }

            let (instData, instStatus) = try await GitHubAPI.get("/user/installations", token: token)
            if instStatus == 401 { return .failure(.notSignedIn) }
            guard instStatus == 200 else { return .failure(.failed(nil)) }
            let installation = try PullRequestQuery.installation(instData, login: login)

            let months = PullRequestQuery.months(endingAt: now, timeZone: timeZone)
            let (data, status) = try await GitHubAPI.graphQL(
                PullRequestQuery.overviewQuery(login: login, months: months, timeZone: timeZone), token: token)
            guard status == 200 else { return .failure(.failed(nil)) }
            let overview = try PullRequestQuery.parseOverview(data, monthCount: months.count)

            // Months with more than 100 merged pull requests, up to GitHub's 1,000 search results.
            var merged = overview.merged.map { (total: $0.total, pullRequests: $0.pullRequests) }
            for (i, first) in overview.merged.enumerated() {
                var cursor = first.nextCursor
                var pages = 1
                while let after = cursor, pages < PullRequestStats.maxPages {
                    let (d, s) = try await GitHubAPI.graphQL(
                        PullRequestQuery.mergedPageQuery(login: login, month: months[i], after: after, timeZone: timeZone), token: token)
                    guard s == 200 else { return .failure(.failed(nil)) }
                    let page = try PullRequestQuery.parseMergedPage(d)
                    merged[i].pullRequests += page.pullRequests
                    cursor = page.nextCursor
                    pages += 1
                }
            }

            // Revert commits pushed straight to a default branch (public repositories).
            let (cData, cStatus) = try await GitHubAPI.get(
                PullRequestQuery.revertCommitsPath(login: login, since: months[0].start, timeZone: timeZone), token: token)
            guard cStatus == 200 else { return .failure(.failed(nil)) }
            let commits = try PullRequestQuery.parseRevertCommits(cData)
            var direct: [PullRequestQuery.RevertCommit] = []
            if !commits.isEmpty {
                let (aData, aStatus) = try await GitHubAPI.graphQL(PullRequestQuery.associatedQuery(commits), token: token)
                guard aStatus == 200 else { return .failure(.failed(nil)) }
                direct = try PullRequestQuery.directCommits(aData, commits: commits)
            }

            return .success(PullRequestQuery.stats(
                months: months, opened: overview.opened, closedUnmerged: overview.closedUnmerged, merged: merged,
                directReverts: direct, includesPrivate: installation?.readsPullRequests == true,
                installationID: installation?.id, now: now))
        } catch let e as ProviderError {
            return .failure(e)
        } catch {
            return .failure(.failed(nil))
        }
    }

    private static func login(token: String) async throws -> String? {
        if let saved = GitHubAuth.load()?.login { return saved }
        return try await GitHubAuth.fetchLogin(token)
    }
}
