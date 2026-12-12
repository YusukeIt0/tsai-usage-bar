import XCTest
@testable import UsageCore

final class PullRequestTests: XCTestCase {
    let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    let berlin = TimeZone(identifier: "Europe/Berlin")!

    func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    func testSixMonthsEndInTheCurrentLocalMonth() {
        // Dec 1, 00:30 in Tokyo is still Nov 30 in UTC: the current month is December there.
        let months = PullRequestQuery.months(endingAt: date("2026-11-30T15:30:00Z"), timeZone: tokyo)
        XCTAssertEqual(months.map(\.key), ["2026-07", "2026-08", "2026-09", "2026-10", "2026-11", "2026-12"])
        XCTAssertEqual(months[4].searchRange(timeZone: tokyo), "2026-11-01T00:00:00+09:00..2026-11-30T23:59:59+09:00")
        XCTAssertEqual(months[4].end, months[5].start)
    }

    func testRangesKeepEachEndsOwnOffsetAcrossDaylightSaving() {
        let march = PullRequestQuery.months(endingAt: date("2026-03-15T12:00:00Z"), count: 1, timeZone: berlin)[0]
        XCTAssertEqual(march.searchRange(timeZone: berlin), "2026-03-01T00:00:00+01:00..2026-03-31T23:59:59+02:00")
        let months = PullRequestQuery.months(endingAt: date("2027-01-10T00:00:00Z"), count: 2, timeZone: tokyo)
        XCTAssertEqual(months.map(\.key), ["2026-12", "2027-01"], "across the year")
    }

    func testQueriesOnlyReadAndCannotBeChangedByTheLogin() {
        let months = PullRequestQuery.months(endingAt: date("2026-12-12T00:00:00Z"), timeZone: tokyo)
        let q = PullRequestQuery.overviewQuery(login: "octo-cat", months: months, timeZone: tokyo)
        XCTAssertTrue(q.hasPrefix("query {"))
        XCTAssertFalse(q.contains("mutation"))
        XCTAssertTrue(q.contains(#"o5: search(query: "is:pr author:octo-cat created:2026-12-01T00:00:00+09:00..2026-12-31T23:59:59+09:00", type: ISSUE, first: 0)"#))
        XCTAssertTrue(q.contains(#"c0: search(query: "is:pr author:octo-cat is:closed is:unmerged created:2026-07-01"#))
        XCTAssertTrue(q.contains(#"m3: search(query: "is:pr author:octo-cat merged:2026-10-01"#))
        XCTAssertTrue(PullRequestQuery.mergedPageQuery(login: "octo-cat", month: months[0], after: "Y3Vy\"x", timeZone: tokyo)
            .contains(#"after: "Y3Vy\"x""#), "a cursor stays inside its string")
        XCTAssertTrue(PullRequestQuery.isValidLogin("octo-cat"))
        XCTAssertFalse(PullRequestQuery.isValidLogin(#"x" is:private"#))
        XCTAssertFalse(PullRequestQuery.isValidLogin(""))
    }

    func testCommitSearchPathIsEncoded() {
        let path = PullRequestQuery.revertCommitsPath(login: "octo-cat", since: date("2026-06-30T15:00:00Z"), timeZone: tokyo)
        XCTAssertEqual(path, "/search/commits?q=author%3Aocto-cat%20committer-date%3A%3E=2026-07-01T00%3A00%3A00%2B09%3A00%20%22This%20reverts%20commit%22&per_page=100"
            .replacingOccurrences(of: "%3E=", with: "%3E%3D"))
    }

    static func mergedJSON(_ prs: [(String, String, String)], total: Int? = nil, next: String? = nil) -> [String: Any] {
        ["issueCount": total ?? prs.count,
         "pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any],
         "nodes": prs.map { ["createdAt": $0.0, "mergedAt": $0.1, "title": $0.2] }]
    }

    func testOverviewIsParsedAndErrorsAreRefused() throws {
        var data: [String: Any] = [:]
        for i in 0..<2 {
            data["o\(i)"] = ["issueCount": 10 + i]
            data["c\(i)"] = ["issueCount": i]
            data["m\(i)"] = Self.mergedJSON([("2026-11-30T03:41:28Z", "2026-11-30T04:17:40Z", "Release 0.4.11")],
                                            total: 150, next: i == 1 ? "abc" : nil)
        }
        let o = try PullRequestQuery.parseOverview(try JSONSerialization.data(withJSONObject: ["data": data]), monthCount: 2)
        XCTAssertEqual(o.opened, [10, 11])
        XCTAssertEqual(o.closedUnmerged, [0, 1])
        XCTAssertEqual(o.merged[0].total, 150)
        XCTAssertNil(o.merged[0].nextCursor)
        XCTAssertEqual(o.merged[1].nextCursor, "abc")
        XCTAssertEqual(o.merged[0].pullRequests[0].mergedAt.timeIntervalSince(o.merged[0].pullRequests[0].createdAt), 2_172)
        XCTAssertThrowsError(try PullRequestQuery.parseOverview(Data(#"{"data":null,"errors":[{"message":"x"}]}"#.utf8), monthCount: 2))
        XCTAssertThrowsError(try PullRequestQuery.parseOverview(try JSONSerialization.data(withJSONObject: ["data": data]), monthCount: 3),
                             "a missing month is not read as zero")
    }

    func testRevertTitles() {
        for t in [#"Revert "Show the plan""#, "Revert: drop the cache", "revert(core): undo", "Revert", "  Revert the budget change"] {
            XCTAssertTrue(PullRequestQuery.isRevertTitle(t), t)
        }
        for t in ["Reverting is not supported", "Reverted states in the UI", "Show revert rate", "Prevent a crash"] {
            XCTAssertFalse(PullRequestQuery.isRevertTitle(t), t)
        }
    }

    func testOnlyRevertCommitsWithoutAMergedPullRequestCount() throws {
        let search: [String: Any] = ["total_count": 2, "items": [
            ["sha": "bb714c7d", "repository": ["full_name": "octo-cat/app"], "commit": ["committer": ["date": "2026-11-10T10:57:48.000+07:00"]]],
            ["sha": "aa000001", "repository": ["full_name": "octo-cat/web"], "commit": ["committer": ["date": "2026-10-30T16:30:48.000Z"]]],
        ]]
        let commits = try PullRequestQuery.parseRevertCommits(try JSONSerialization.data(withJSONObject: search))
        XCTAssertEqual(commits.map(\.repo), ["app", "web"])
        XCTAssertEqual(commits[0].committedAt, date("2026-11-10T03:57:48Z"))
        let q = PullRequestQuery.associatedQuery(commits)
        XCTAssertTrue(q.hasPrefix("query {"))
        XCTAssertTrue(q.contains(#"r1: repository(owner: "octo-cat", name: "web") { object(oid: "aa000001")"#))
        // The first came with a merged pull request (it undid a commit of that pull request); the second was pushed straight.
        let reply: [String: Any] = ["data": [
            "r0": ["object": ["associatedPullRequests": ["nodes": [["merged": true]]]]],
            "r1": ["object": ["associatedPullRequests": ["nodes": [["merged": false]]]]],
        ]]
        let direct = try PullRequestQuery.directCommits(try JSONSerialization.data(withJSONObject: reply), commits: commits)
        XCTAssertEqual(direct.map(\.sha), ["aa000001"])
    }

    func testLeadTimeMedianAndNinetiethPercentile() throws {
        let start = date("2026-11-01T00:00:00Z")
        func pr(_ minutes: Double) -> PullRequestQuery.MergedPullRequest {
            .init(createdAt: start, mergedAt: start.addingTimeInterval(minutes * 60), title: "x")
        }
        XCTAssertNil(PullRequestQuery.leadTimes([]))
        let odd = try XCTUnwrap(PullRequestQuery.leadTimes([5, 1, 3].map(pr)))
        XCTAssertEqual(odd.median, 180)
        XCTAssertEqual(odd.p90, 300)
        let ten = try XCTUnwrap(PullRequestQuery.leadTimes((1...10).map { pr(Double($0)) }))
        XCTAssertEqual(ten.median, 330, "mean of the middle two")
        XCTAssertEqual(ten.p90, 540, "nearest rank: the 9th of 10")
    }

    func testMonthlyFigures() throws {
        let months = PullRequestQuery.months(endingAt: date("2026-12-12T00:00:00Z"), count: 2, timeZone: tokyo)
        let nov = date("2026-11-10T00:00:00Z")
        let merged: [PullRequestQuery.MergedPullRequest] = [
            .init(createdAt: nov, mergedAt: nov.addingTimeInterval(600), title: #"Revert "Add X""#),
            .init(createdAt: nov, mergedAt: nov.addingTimeInterval(1_200), title: "Add Y"),
        ]
        let direct = [
            PullRequestQuery.RevertCommit(owner: "o", repo: "r", sha: "1", committedAt: date("2026-11-30T16:00:00Z")), // Dec 1 in Tokyo
        ]
        let stats = PullRequestQuery.stats(months: months, opened: [3, 0], closedUnmerged: [1, 0],
                                           merged: [(2, merged), (0, [])], directReverts: direct,
                                           includesPrivate: true, installationID: 7, now: nov)
        XCTAssertEqual(stats.months.map(\.month), ["2026-11", "2026-12"])
        let n = stats.months[0]
        XCTAssertEqual(n.merged, 2)
        XCTAssertEqual(n.reverts, 1)
        XCTAssertEqual(n.revertRate, 0.5)
        XCTAssertEqual(try XCTUnwrap(n.closedUnmergedRate), 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(n.medianLeadTime, 900)
        let d = stats.months[1]
        XCTAssertEqual(d.reverts, 1, "a direct revert counts in the month it landed")
        XCTAssertNil(d.revertRate, "nothing merged: no rate")
        XCTAssertNil(d.closedUnmergedRate)
        XCTAssertNil(d.medianLeadTime)
    }

    func testInstallationOnTheAccountWithPullRequestAccess() throws {
        func reply(_ installs: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["total_count": installs.count, "installations": installs])
        }
        XCTAssertNil(try PullRequestQuery.installation(try reply([]), login: "octo-cat"))
        let org: [String: Any] = ["id": 1, "account": ["login": "some-org"], "permissions": ["pull_requests": "read"]]
        let before: [String: Any] = ["id": 2, "account": ["login": "Octo-Cat"], "permissions": ["plan": "read"]]
        let after: [String: Any] = ["id": 3, "account": ["login": "octo-cat"], "permissions": ["plan": "read", "pull_requests": "read"]]
        XCTAssertNil(try PullRequestQuery.installation(try reply([org]), login: "octo-cat"), "organisations are not the account")
        let b = try XCTUnwrap(PullRequestQuery.installation(try reply([org, before]), login: "octo-cat"))
        XCTAssertEqual(b.id, 2)
        XCTAssertFalse(b.readsPullRequests, "installed before the permission was added")
        XCTAssertEqual(try PullRequestQuery.installation(try reply([after]), login: "octo-cat")?.readsPullRequests, true)
        XCTAssertThrowsError(try PullRequestQuery.installation(Data("{}".utf8), login: "octo-cat"))
    }

    func testStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppPaths(supportDirectory: dir)
        try paths.ensureDirectory()
        let stats = PullRequestStats(months: [PullRequestMonth(month: "2026-11", opened: 1, closedUnmerged: 0, merged: 1, reverts: 0,
                                                               medianLeadTime: 60, p90LeadTime: 60)],
                                     includesPrivate: false, installationID: nil, fetchedAt: Date(timeIntervalSince1970: 1_795_000_000))
        try PullRequestStore.save(stats, paths: paths)
        XCTAssertEqual(PullRequestStore.load(paths: paths), stats)
        PullRequestStore.remove(paths: paths)
        XCTAssertNil(PullRequestStore.load(paths: paths))
    }

    func testPercentText() {
        let en = Strings(TestLanguages.lang("en"))
        XCTAssertEqual(en.percent(0), "0%")
        XCTAssertEqual(en.percent(4.0 / 290), "1.4%")
        XCTAssertEqual(en.percent(0.5), "50%")
    }
}
