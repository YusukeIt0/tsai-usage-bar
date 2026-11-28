import XCTest
@testable import TSAIUsageBar

/// Token refresh with GitHub replaced: like GitHub, each refresh token works once.
final class GitHubTokenRefresherTests: XCTestCase {
    typealias Tokens = GitHubAuth.Tokens

    /// The saved token, held in memory.
    let saved = Shared<Tokens?>(nil)
    var store: GitHubTokenStore {
        let saved = saved
        return GitHubTokenStore(load: { saved.value }, save: { saved.value = $0 }, remove: { saved.value = nil })
    }

    func tokens(_ n: Int, expiresIn: TimeInterval, refreshExpiresIn: TimeInterval = 86_400, login: String? = nil) -> Tokens {
        Tokens(accessToken: "access-\(n)", accessExpires: Date().addingTimeInterval(expiresIn),
               refreshToken: "refresh-\(n)", refreshExpires: Date().addingTimeInterval(refreshExpiresIn), login: login)
    }

    /// GitHub's token endpoint: a refresh token is replaced on use; reusing it is refused.
    /// Each answer takes a moment so that reads started together overlap.
    func rotatingGitHub(calls: Shared<Int>) -> GitHubTokenRefresher.Exchange {
        let current = Shared("refresh-1")
        return { refreshToken in
            try await Task.sleep(nanoseconds: 50_000_000)
            calls.value += 1
            guard refreshToken == current.value else { return .badRefreshToken }
            let n = calls.value + 1
            current.value = "refresh-\(n)"
            return .tokens(Tokens(accessToken: "access-\(n)", accessExpires: Date().addingTimeInterval(28_800),
                                  refreshToken: "refresh-\(n)", refreshExpires: Date().addingTimeInterval(86_400), login: nil))
        }
    }

    func testReadsAtTheSameTimeShareOneRefreshAndKeepTheToken() async throws {
        saved.value = tokens(1, expiresIn: 60, login: "octocat")
        let calls = Shared(0)
        let refresher = GitHubTokenRefresher(store: store, exchange: rotatingGitHub(calls: calls))
        // Usage, contributions and per-day reads, as GitHubSource starts them.
        async let a = refresher.validAccessToken()
        async let b = refresher.validAccessToken()
        async let c = refresher.validAccessToken()
        let results = try await [a, b, c]
        XCTAssertEqual(results, ["access-2", "access-2", "access-2"])
        XCTAssertEqual(calls.value, 1, "one refresh for all reads")
        XCTAssertEqual(saved.value?.accessToken, "access-2", "the new token stays saved")
        XCTAssertEqual(saved.value?.refreshToken, "refresh-2")
        XCTAssertEqual(saved.value?.login, "octocat", "the login is kept")
    }

    func testLaterReadsUseTheRefreshedTokenWithoutRefreshingAgain() async throws {
        saved.value = tokens(1, expiresIn: 60)
        let calls = Shared(0)
        let refresher = GitHubTokenRefresher(store: store, exchange: rotatingGitHub(calls: calls))
        let first = try await refresher.validAccessToken()
        let second = try await refresher.validAccessToken()
        XCTAssertEqual(first, "access-2")
        XCTAssertEqual(second, "access-2")
        XCTAssertEqual(calls.value, 1)
    }

    func testTokenThatIsNotExpiringIsUsedAsIs() async throws {
        saved.value = tokens(1, expiresIn: 3_600)
        let calls = Shared(0)
        let refresher = GitHubTokenRefresher(store: store, exchange: rotatingGitHub(calls: calls))
        let token = try await refresher.validAccessToken()
        XCTAssertEqual(token, "access-1")
        XCTAssertEqual(calls.value, 0)
    }

    func testTokenWithoutExpiryIsUsedAsIs() async throws {
        saved.value = Tokens(accessToken: "access-1", accessExpires: nil, refreshToken: nil, refreshExpires: nil, login: nil)
        let refresher = GitHubTokenRefresher(store: store) { _ in XCTFail("no refresh"); return .failed }
        let token = try await refresher.validAccessToken()
        XCTAssertEqual(token, "access-1")
    }

    func testNotConnectedReturnsNil() async throws {
        let refresher = GitHubTokenRefresher(store: store) { _ in XCTFail("no refresh"); return .failed }
        let token = try await refresher.validAccessToken()
        XCTAssertNil(token)
    }

    func testExpiredRefreshTokenForgetsTheToken() async throws {
        saved.value = tokens(1, expiresIn: 60, refreshExpiresIn: -1)
        let refresher = GitHubTokenRefresher(store: store) { _ in XCTFail("no refresh"); return .failed }
        let token = try await refresher.validAccessToken()
        XCTAssertNil(token)
        XCTAssertNil(saved.value)
    }

    func testRefusedRefreshTokenForgetsTheToken() async throws {
        saved.value = tokens(1, expiresIn: 60)
        let refresher = GitHubTokenRefresher(store: store) { _ in .badRefreshToken }
        let token = try await refresher.validAccessToken()
        XCTAssertNil(token)
        XCTAssertNil(saved.value, "revoked on GitHub: connect again")
    }

    func testRefusedRefreshKeepsATokenSavedMeanwhile() async throws {
        saved.value = tokens(1, expiresIn: 60)
        let saved = saved
        let newer = tokens(7, expiresIn: 28_800)
        // Connected again while the refresh was on its way.
        let refresher = GitHubTokenRefresher(store: store) { _ in saved.value = newer; return .badRefreshToken }
        let token = try await refresher.validAccessToken()
        XCTAssertEqual(token, "access-7")
        XCTAssertEqual(saved.value?.accessToken, "access-7")
    }

    func testOtherRefreshFailureKeepsTheTokenAndThrows() async {
        saved.value = tokens(1, expiresIn: 60)
        let refresher = GitHubTokenRefresher(store: store) { _ in .failed }
        do {
            _ = try await refresher.validAccessToken()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GitHubAuth.AuthError, .invalid)
        }
        XCTAssertEqual(saved.value?.accessToken, "access-1")
    }

    func testFailedRefreshDoesNotBlockTheNextOne() async throws {
        saved.value = tokens(1, expiresIn: 60)
        let attempts = Shared(0)
        let refresher = GitHubTokenRefresher(store: store) { _ in
            attempts.value += 1
            if attempts.value == 1 { throw GitHubAuth.AuthError.network }
            return .tokens(Tokens(accessToken: "access-2", accessExpires: Date().addingTimeInterval(28_800),
                                  refreshToken: "refresh-2", refreshExpires: nil, login: nil))
        }
        do { _ = try await refresher.validAccessToken(); XCTFail("expected an error") } catch {}
        let token = try await refresher.validAccessToken()
        XCTAssertEqual(token, "access-2")
        XCTAssertEqual(attempts.value, 2)
    }

    func testRefusedAccessTokenIsForgottenOnlyWhileStillSaved() {
        saved.value = tokens(2, expiresIn: 28_800)
        store.remove(ifAccessToken: "access-1")
        XCTAssertEqual(saved.value?.accessToken, "access-2", "a newer token is kept")
        store.remove(ifAccessToken: "access-2")
        XCTAssertNil(saved.value)
    }
}
