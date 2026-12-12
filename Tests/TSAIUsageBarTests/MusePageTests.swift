import WebKit
import XCTest
@testable import TSAIUsageBar

/// Exercise the exact script in WebKit with synthetic HTML only. The base URL
/// gives the fixture an origin. No page request or signed-in session is used.
@MainActor
final class MusePageTests: XCTestCase {
    private func page(_ html: String, host: String = "muse.ai") async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800), configuration: config)
        let fixture = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'">
        <body>\(html)</body>
        """
        web.loadHTMLString(fixture, baseURL: URL(string: "https://\(host)/"))
        for _ in 0..<250 where web.isLoading { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(web.isLoading)
        return web
    }

    private func poll(_ web: WKWebView) async throws -> [String: Any] {
        let result: Any? = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(MusePage.script, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
        }
        return try XCTUnwrap(result as? [String: Any])
    }

    func testSettingsSequenceAndSeparateWeeklyAndAdditionalMeters() async throws {
        let web = try await page("""
        <button aria-haspopup="menu" aria-label="Settings" onclick="document.getElementById('menu').hidden=false"></button>
        <div id="menu" role="menu" hidden>
          <button role="menuitem" onclick="document.getElementById('panel').hidden=false">Settings</button>
        </div>
        <div id="panel" role="dialog" aria-label="Settings" hidden>
          <button role="tab" onclick="document.getElementById('general').hidden=false">General</button>
          <div id="general" hidden>
            <h2>Meta account</h2><p>Private information</p>
            <section><h2>Usage</h2>
              <div>Additional tokens <span>91% used (1.2B tokens left)</span>
                <div role="progressbar" aria-label="Additional tokens" aria-valuenow="91"></div>
              </div>
              <div>Power plan <span>28.5% used (358M tokens left)</span>
                <div role="progressbar" aria-label="Power plan" aria-valuenow="28.5"></div>
                <p>Weekly limit resets on November 21</p>
              </div>
            </section>
          </div>
        </div>
        """)
        for _ in 0..<3 {
            let transition = try await poll(web)
            XCTAssertEqual(transition["state"] as? String, "waiting")
        }
        for _ in 0..<2 {
            let actual = try await poll(web)
            XCTAssertEqual(actual as NSDictionary, ["state": "usage", "plan": "Power", "usedPercent": 28.5,
                                                     "resetLabel": "Nov 21", "additionalTokens": "1.2B"] as NSDictionary)
        }
    }

    func testJapaneseFreePlanWithZeroUsageAndDateOnly() async throws {
        let web = try await page("""
        <dialog open aria-label="設定"><h2>利用状況</h2>
          <div>無料プラン <span>0%使用済み</span>
            <div role="progressbar" aria-label="無料プラン" aria-valuenow="0"></div>
            <p>1週間の上限は<time datetime="2027-01-02">1月2日</time>にリセットされます</p>
          </div>
          <div>追加のトークン <span>0%使用済み（残り10億トークン）</span>
            <div role="progressbar" aria-label="追加のトークン" aria-valuenow="0"></div>
          </div>
        </dialog>
        """)
        let actual = try await poll(web)
        XCTAssertEqual(actual as NSDictionary, ["state": "usage", "plan": "Free", "usedPercent": 0,
                                                 "resetLabel": "1月2日", "additionalTokens": "10億"] as NSDictionary)
    }

    func testOnlyTimedResetProducesEpoch() async throws {
        let web = try await page("""
        <div role="tabpanel" aria-label="General"><h2>Usage</h2>
          <div role="progressbar" aria-label="Maximum plan" aria-valuenow="100"></div>
          <p>Weekly limit resets on <time datetime="2027-01-01T08:00:00+08:00">Jan 1</time></p>
        </div>
        """)
        let actual = try await poll(web)
        XCTAssertEqual(actual["resetsAt"] as? Double, 1_798_761_600)
        XCTAssertEqual(actual["usedPercent"] as? Double, 100)
        XCTAssertEqual(actual["plan"] as? String, "Maximum")
    }

    func testMissingInvalidAndAmbiguousUsageNeverBorrowFromAdditionalTokens() async throws {
        let web = try await page("""
        <div role="dialog" aria-label="Settings"><h2>Usage</h2>
          <div id="plan"></div>
          <div role="progressbar" aria-label="Additional tokens" aria-valuenow="44"></div>
        </div>
        """)
        let bar = #"<div role="progressbar" aria-label="Free plan" aria-valuenow="25"></div>"#
        for fragment in ["", bar + bar, bar.replacingOccurrences(of: "25", with: ""),
                         bar.replacingOccurrences(of: "25", with: "-1"),
                         bar.replacingOccurrences(of: "25", with: "101"),
                         bar.replacingOccurrences(of: "25", with: "NaN"),
                         bar.replacingOccurrences(of: "Free plan", with: "Unknown")] {
            _ = try await web.evaluateJavaScript("document.getElementById('plan').innerHTML = '\(fragment)'")
            let actual = try await poll(web)
            XCTAssertEqual(actual as NSDictionary, ["state": "waiting"] as NSDictionary)
        }
    }

    func testChatAndOtherOriginsAreIgnoredAndLoginControlsAreNeverClicked() async throws {
        let fixture = """
        <main><h1>Log in</h1><button aria-haspopup="menu" onclick="window.clicked=true">Settings</button></main>
        <article><h1>Log in</h1><button aria-haspopup="menu" onclick="window.clicked=true">Settings</button>
          <div role="dialog"><h2>Usage</h2><div role="progressbar" aria-label="Free plan" aria-valuenow="72"></div></div>
        </article>
        """
        let web = try await page(fixture)
        let ignored = try await poll(web)
        XCTAssertEqual(ignored as NSDictionary, ["state": "waiting"] as NSDictionary)
        let signIn = #"<header><button onclick="window.clicked=true">Log in</button></header>"#
        _ = try await web.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend', '\(signIn)'); true")
        let login = try await poll(web)
        XCTAssertEqual(login as NSDictionary, ["state": "login"] as NSDictionary)
        let clicked = try await web.evaluateJavaScript("!!window.clicked")
        XCTAssertEqual(clicked as? Bool, false)
        let other = try await page(signIn, host: "example.org")
        let rejected = try await poll(other)
        XCTAssertEqual(rejected as NSDictionary, ["state": "waiting"] as NSDictionary)
    }

    func testPointerMenuAndSettingsWithKeyboardShortcut() async throws {
        let web = try await page("""
        <button aria-haspopup="menu" aria-label="設定" aria-expanded="false"
          onpointerdown="this.setAttribute('aria-expanded','true'); document.getElementById('options').hidden=false"
          onclick="document.getElementById('options').hidden=true"></button>
        <div id="options" role="menu" hidden>
          <div role="menuitem" onclick="document.getElementById('prefs').hidden=false"><span>設定</span><kbd>⌘,</kbd></div>
        </div>
        <div role="dialog" id="prefs" hidden>
          <h1>設定</h1><h2>利用状況</h2>
          <section><div role="progressbar" aria-label="パワー" aria-valuenow="28"></div>
          <p>1週間の上限は12月15日にリセットされます</p></section>
        </div>
        """)
        _ = try await poll(web)
        _ = try await poll(web)
        let state = try await poll(web)
        XCTAssertEqual(state as NSDictionary, ["state": "usage", "plan": "Power", "usedPercent": 28,
                                               "resetLabel": "12月15日"] as NSDictionary)
        _ = try await web.evaluateJavaScript("document.querySelector('h1').innerText='Other'")
        let unrelated = try await poll(web)
        XCTAssertEqual(unrelated as NSDictionary, ["state": "waiting"] as NSDictionary)
    }

    func testJapaneseLandingPageHeaderInsideMain() async throws {
        let web = try await page("""
        <main><header><button>ログイン</button></header>
          <form><input type="email"></form>
        </main>
        """)
        let state = try await poll(web)
        XCTAssertEqual(state as NSDictionary, ["state": "login"] as NSDictionary)
    }

    func testUnrelatedDialogAndDatesOutsideWeeklyRowAreIgnored() async throws {
        let web = try await page("""
        <div role="dialog" aria-label="Unrelated">
          <h2>Usage</h2><div role="progressbar" aria-label="Power plan" aria-valuenow="70"></div>
          <button aria-haspopup="menu" onclick="window.clicked=true">Settings</button>
        </div>
        """)
        let outside = try await poll(web)
        XCTAssertEqual(outside as NSDictionary, ["state": "waiting"] as NSDictionary)
        let other = try await page("""
        <div role="dialog" aria-label="Settings">
          <p>Billing renews <time datetime="2027-01-01T08:00:00+08:00">Jan 1</time></p>
          <h2>Usage</h2>
          <div><div role="progressbar" aria-label="Power plan" aria-valuenow="70"></div></div>
          <section><h2>Other</h2>
            <p>Weekly limit resets on <time datetime="2027-02-02T01:00:00Z">Feb 2</time></p>
          </section>
        </div>
        """)
        let actual = try await poll(other)
        XCTAssertEqual(actual as NSDictionary, ["state": "usage", "plan": "Power", "usedPercent": 70] as NSDictionary)
    }
}
