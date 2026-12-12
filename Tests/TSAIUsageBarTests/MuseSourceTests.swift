import XCTest
@testable import TSAIUsageBar
import UsageCore

@MainActor
private final class MuseReaderStub: MuseReading {
    var result: Result<ProviderSnapshot, ProviderError> = .failure(.notSignedIn)
    var reads: [Bool] = []
    var cancelled = 0
    var clears = 0
    var failClear = false
    var suspendNextRead = false
    var pending: CheckedContinuation<Result<ProviderSnapshot, ProviderError>, Never>?

    func read(interactive: Bool) async -> Result<ProviderSnapshot, ProviderError> {
        reads.append(interactive)
        if suspendNextRead {
            suspendNextRead = false
            return await withCheckedContinuation { pending = $0 }
        }
        return result
    }

    func cancel() { cancelled += 1 }

    func clear() async throws {
        clears += 1
        if failClear { throw CocoaError(.fileWriteUnknown) }
    }
}

final class MuseSourceTests: SourceTestCase {
    func testExplicitConnectOnlyAndRelaunchWithoutLoginWindow() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        source.start()
        source.refreshNow()
        source.panelDidOpen(showing: .muse)
        source.networkDidReturn()
        source.didWake()
        await settle()
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertFalse(source.connected)

        let first = snapshot()
        reader.result = .success(first)
        await whenUpdated(source) {
            source.connect()
            XCTAssertTrue(source.signingIn)
            source.connect()
            source.refreshNow()
        }
        XCTAssertEqual(reader.reads, [true])
        XCTAssertTrue(source.connected)
        XCTAssertFalse(source.signingIn)
        XCTAssertEqual(source.display(.sevenDay, now: now).percent(mode: .remaining), 60)
        source.setActive(false)

        let restarted = MuseSource(paths: paths, reader: reader)
        XCTAssertEqual(restarted.status.snapshot, first)
        reader.result = .failure(.timedOut)
        await whenUpdated(restarted) { restarted.start() }
        XCTAssertEqual(reader.reads, [true, false])
        XCTAssertEqual(restarted.status.lastError, .timedOut)
        XCTAssertTrue(restarted.status.isStale)
        XCTAssertTrue(restarted.connected)
        XCTAssertEqual(reader.clears, 0)
    }

    func testDateOnlyUsageKeepsDailyHistoryWithoutAssumingAResetTime() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        let time = now
        func reading(_ used: Double, _ date: String, plan: String = "Free") -> ProviderSnapshot {
            var value = ProviderSnapshot(windows: [.sevenDay: UsageWindow(usedPercent: used, resetsAt: nil)],
                                         fetchedAt: time)
            value.plan = plan
            value.museResetLabel = date
            value.museAdditionalTokens = "1B"
            return value
        }

        reader.result = .success(reading(20, "Nov 22"))
        await whenUpdated(source) { source.connect() }
        reader.result = .success(reading(28, "11月22日"))
        await whenUpdated(source) { source.refreshNow() }
        reader.result = .success(reading(3, "11月29日"))
        await whenUpdated(source) { source.refreshNow() }
        reader.result = .success(reading(12, "11月29日", plan: "Power"))
        await whenUpdated(source) { source.refreshNow() }
        let stored = MuseSource(paths: paths, reader: reader)
        XCTAssertEqual(stored.daily.days[DailyUsageLog.dayKey(time)], 11)
        XCTAssertEqual(stored.status.snapshot?.museResetLabel, "11月29日")
        XCTAssertEqual(stored.status.snapshot?.museAdditionalTokens, "1B")
        XCTAssertNil(stored.daily.last?.resetsAt)
        XCTAssertNil(stored.status.snapshot?[.sevenDay]?.resetsAt)
    }

    func testOverlappingReadsAndPauseDuringSleepOrWhileHidden() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        reader.result = .success(snapshot())
        await whenUpdated(source) { source.connect() }
        source.panelDidOpen(showing: .muse)
        source.panelDidOpen(showing: .codex)
        source.willSleep()
        source.refreshNow()
        source.networkDidReturn()
        await settle()
        XCTAssertEqual(reader.reads, [true])
        await whenUpdated(source) {
            source.didWake()
            source.refreshNow()
            source.networkDidReturn()
        }
        XCTAssertEqual(reader.reads, [true, false])
        source.setActive(false)
        source.refreshNow()
        source.networkDidReturn()
        source.didWake()
        await settle()
        XCTAssertEqual(reader.reads.count, 2)
        await whenUpdated(source) { source.setActive(true) }
        XCTAssertEqual(reader.reads, [true, false, false])
    }

    func testExpiredSessionHidesUsageAndPreservesHistoryUntilSuccessfulReconnection() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        reader.result = .success(snapshot())
        await whenUpdated(source) { source.connect() }
        let previous = source.daily
        reader.result = .failure(.notSignedIn)
        await whenUpdated(source) { source.refreshNow() }
        XCTAssertFalse(source.connected)
        XCTAssertTrue(source.expired)
        XCTAssertEqual(source.status.lastError, .notSignedIn)
        XCTAssertEqual(reader.clears, 1)
        XCTAssertNil(SnapshotStore.load(paths.snapshotURL(.muse)))
        XCTAssertEqual(DailyUsageStore.load(.muse, paths: paths), previous)
        let restart = MuseSource(paths: paths, reader: reader)
        XCTAssertTrue(restart.expired)
        restart.start()
        restart.refreshNow()
        restart.didWake()
        await settle()
        XCTAssertEqual(reader.reads, [true, false])
        await whenUpdated(restart) { restart.connect() }
        XCTAssertTrue(restart.expired)
        XCTAssertEqual(DailyUsageStore.load(.muse, paths: paths), previous)
        XCTAssertFalse(restart.connected)
        XCTAssertEqual(reader.clears, 2)
        reader.result = .success(snapshot(used: 87))
        await whenUpdated(restart) { restart.connect() }
        XCTAssertFalse(restart.expired)
        XCTAssertTrue(restart.daily.days.isEmpty)
        XCTAssertEqual(DailyUsageStore.load(.muse, paths: paths).last?.usedPercent, 87)
    }

    func testLateReadCannotRestoreAccountAfterDisconnect() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        let first = snapshot()
        reader.result = .success(first)
        await whenUpdated(source) { source.connect() }
        reader.suspendNextRead = true
        source.refreshNow()
        await settle()
        XCTAssertNotNil(reader.pending)
        await whenUpdated(source) { source.disconnect() }
        XCTAssertEqual(reader.cancelled, 1)
        XCTAssertEqual(reader.clears, 1)
        XCTAssertFalse(source.connected)
        XCTAssertEqual(source.daily, DailyUsageLog())
        let other = snapshot(used: 87)
        reader.result = .success(other)
        await whenUpdated(source) { source.connect() }
        reader.pending?.resume(returning: .success(first))
        await settle()
        XCTAssertEqual(source.status.snapshot, other)
        XCTAssertTrue(source.daily.days.isEmpty, "The new account starts with a fresh baseline")
        XCTAssertEqual(SnapshotStore.load(paths.snapshotURL(.muse)), other)
    }

    func testFailedClearBlocksReadsUntilCleanupIsRetriedEvenAfterRestart() async {
        let reader = MuseReaderStub()
        let source = MuseSource(paths: paths, reader: reader)
        reader.result = .success(snapshot())
        await whenUpdated(source) { source.connect() }
        reader.failClear = true
        await whenUpdated(source) { source.disconnect() }
        XCTAssertTrue(source.clearFailed)
        XCTAssertFalse(source.connected)
        source.connect()
        source.refreshNow()
        await settle()
        XCTAssertEqual(reader.reads, [true])
        let restart = MuseSource(paths: paths, reader: reader)
        reader.failClear = false
        await whenUpdated(restart) { restart.start() }
        XCTAssertEqual(reader.clears, 2)
        XCTAssertFalse(restart.clearFailed)
        XCTAssertFalse(restart.connected)
        XCTAssertEqual(reader.reads, [true])
    }
}
