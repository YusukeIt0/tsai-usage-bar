import UsageCore
import WebKit
import XCTest
@testable import TSAIUsageBar

@MainActor
final class MuseBrowserTests: XCTestCase {
    func testOnlyTheAppOriginCanSupplyUsage() async {
        XCTAssertTrue(MuseBrowser.permitted(URL(string: "https://muse.ai/"), settings: true))
        for site in ["https://auth.muse.ai/", "https://www.facebook.com/", "https://www.instagram.com/"] {
            XCTAssertTrue(MuseBrowser.permitted(URL(string: site)))
            XCTAssertFalse(MuseBrowser.permitted(URL(string: site), settings: true))
        }
        for site in ["http://muse.ai", "https://muse.ai.example.com/", "https://muse.ai:444/",
                     "https://example.com@muse.ai", "https://muse.ai@example.com/", "file:///tmp/a", "data:text/html,test"] {
            XCTAssertFalse(MuseBrowser.permitted(URL(string: site)))
        }
    }

    func testSnapshotKeepsOnlyDisplayValuesAndDoesNotInventResetTime() async throws {
        let data: [String: Any] = ["state": "usage", "usedPercent": 28, "plan": "Power", "resetLabel": "12月15日",
                                   "additionalTokens": "1.2B", "other": "ignored"]
        let snapshot = try XCTUnwrap(MuseBrowser.snapshot(data))
        XCTAssertEqual(snapshot.reportedKinds, [.sevenDay])
        XCTAssertEqual(snapshot.museResetLabel, "12月15日")
        XCTAssertEqual(snapshot.museAdditionalTokens, "1.2B")
        XCTAssertNil(snapshot[.sevenDay]?.resetsAt)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("ignored"))
        let display = WindowDisplay.evaluate(snapshot, .sevenDay, now: Date())
        XCTAssertEqual(display.label(.sevenDay, mode: .remaining), "W72%")
        XCTAssertEqual(display.label(.sevenDay, mode: .used), "W28%")
        XCTAssertEqual(Provider.muse.windows, [.sevenDay])
        XCTAssertEqual(ItemVisibility.defaultItem(for: .muse, snapshot: snapshot), ItemID(.muse, .sevenDay))
        let icon = IconRenderer.image(provider: .muse, label: "W72%", fill: 72)
        XCTAssertEqual(icon.size, IconRenderer.image(provider: .codex, label: "W72%", fill: 72).size)
    }

    func testInvalidOrUnrelatedValuesStayOutOfStorage() async {
        var data: [String: Any] = ["state": "usage", "usedPercent": 0, "plan": "Free", "resetLabel": "arbitrary text",
                                   "additionalTokens": "not an amount"]
        XCTAssertEqual(MuseBrowser.snapshot(data)?[.sevenDay]?.usedPercent, 0)
        XCTAssertNil(MuseBrowser.snapshot(data)?.museResetLabel)
        XCTAssertNil(MuseBrowser.snapshot(data)?.museAdditionalTokens)
        for value in [-1, 101, Double.infinity, Double.nan, true, "50"] as [Any] {
            data["usedPercent"] = value
            XCTAssertNil(MuseBrowser.snapshot(data))
        }
        data["usedPercent"] = 100
        data["resetsAt"] = Date().addingTimeInterval(-10).timeIntervalSince1970
        XCTAssertNil(MuseBrowser.snapshot(data))
        data["resetsAt"] = Date().addingTimeInterval(1200).timeIntervalSince1970
        XCTAssertNotNil(MuseBrowser.snapshot(data)?[.sevenDay]?.resetsAt)
        data["plan"] = "Additional tokens"
        XCTAssertNil(MuseBrowser.snapshot(data))
    }

    func testProfileCleanupIsIsolatedAndRepeatable() async throws {
        let id = UUID()
        let other = UUID()
        let first = MuseBrowser(profile: id)
        let second = MuseBrowser(profile: other)
        for key in [id, other] {
            let store = WKWebsiteDataStore(forIdentifier: key)
            _ = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        }
        try await first.clear()
        try await first.clear()
        let remaining = await WKWebsiteDataStore.allDataStoreIdentifiers
        XCTAssertFalse(remaining.contains(id))
        XCTAssertTrue(remaining.contains(other))
        try await second.clear()
    }
}
