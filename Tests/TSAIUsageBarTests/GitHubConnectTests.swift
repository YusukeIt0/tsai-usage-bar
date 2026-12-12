import XCTest
@testable import TSAIUsageBar
import UsageCore

/// Connecting GitHub with the device flow replaced: what the connect sheet relies on.
final class GitHubConnectTests: SourceTestCase {
    static let page = URL(string: "https://github.com/login/device")!

    let approved = Shared(false)
    let copied = Shared<[String]>([])
    let opened = Shared<[URL]>([])

    func make(start: @escaping GitHubSource.DeviceFlowStarter = {
        GitHubAuth.DeviceCode(deviceCode: "device", userCode: "ABCD-1234", verificationURL: GitHubConnectTests.page,
                              interval: 5, expiresAt: Date().addingTimeInterval(900))
    }) -> GitHubSource {
        let approved = approved, copied = copied, opened = opened
        let snap = snapshot(used: 10, amounts: (1, 12, 0))
        return GitHubSource(paths: paths,
                            readUsage: { .success(snap) },
                            readDays: { _ in .failure(.failed(nil)) },
                            readContributions: { .failure(.failed(nil)) },
                            readPullRequests: { .failure(.failed(nil)) },
                            hasToken: { approved.value },
                            forgetToken: {},
                            login: nil,
                            startDeviceFlow: start,
                            waitForApproval: { _ in
                                while !approved.value { try await Task.sleep(nanoseconds: 5_000_000) }
                                return GitHubAuth.Tokens(accessToken: "a", accessExpires: nil, refreshToken: nil,
                                                         refreshExpires: nil, login: "octocat")
                            },
                            copyText: { copied.value.append($0) },
                            openURL: { opened.value.append($0) })
    }

    func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testCodeIsCopiedAndGitHubOpensOnlyWhenAsked() async {
        let github = make()
        github.connect()
        XCTAssertTrue(github.connecting, "the sheet shows at once, while the code is requested")
        await waitUntil { github.deviceCode == "ABCD-1234" }
        XCTAssertEqual(copied.value, ["ABCD-1234"])
        XCTAssertEqual(opened.value, [], "the browser waits for Open GitHub")
        github.copyCode()
        XCTAssertEqual(copied.value, ["ABCD-1234", "ABCD-1234"])
        github.openVerificationPage()
        XCTAssertEqual(opened.value, [Self.page])
        XCTAssertTrue(github.connecting)
    }

    func testApprovalClosesTheSheetAndConnects() async {
        let github = make()
        github.connect()
        await waitUntil { github.deviceCode != nil }
        approved.value = true
        await waitUntil { !github.connecting }
        XCTAssertEqual(github.login, "octocat")
        XCTAssertNil(github.deviceCode)
        XCTAssertNil(github.connectError)
    }

    func testCancelClosesWithoutAnErrorAndCanConnectAgain() async throws {
        let github = make()
        github.connect()
        await waitUntil { github.deviceCode != nil }
        github.cancelConnect()
        XCTAssertFalse(github.connecting)
        XCTAssertNil(github.deviceCode)
        github.connect()
        try await Task.sleep(nanoseconds: 50_000_000) // the cancelled attempt has ended by now
        XCTAssertTrue(github.connecting, "the cancelled attempt does not close the new one")
        await waitUntil { github.deviceCode == "ABCD-1234" }
        XCTAssertNil(github.connectError)
    }

    func testCancelWhileRequestingTheCodeIsNotAFailure() async throws {
        let github = make(start: {
            try? await Task.sleep(nanoseconds: 20_000_000)
            throw GitHubAuth.AuthError.network // how a cancelled request ends
        })
        github.connect()
        github.cancelConnect()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(github.connecting)
        XCTAssertNil(github.connectError)
        XCTAssertEqual(copied.value, [])
    }

    func testFailedCodeRequestClosesTheSheetAndShowsTheError() async {
        let github = make(start: { throw GitHubAuth.AuthError.network })
        github.connect()
        await waitUntil { !github.connecting }
        XCTAssertEqual(github.connectError, .network)
        XCTAssertNil(github.deviceCode)
        XCTAssertEqual(opened.value, [])
    }
}
