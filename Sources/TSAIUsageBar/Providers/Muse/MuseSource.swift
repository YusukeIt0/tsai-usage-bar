import Combine
import Foundation
import UsageCore

@MainActor
protocol MuseReading: AnyObject {
    func read(interactive: Bool) async -> Result<ProviderSnapshot, ProviderError>
    func cancel()
    func clear() async throws
}

/// Only Connect can create a Muse session. Automatic reads never show a login window.
@MainActor
final class MuseSource: UsageSource {
    let provider = Provider.muse
    @Published private(set) var status: ProviderStatus
    @Published private(set) var daily: DailyUsageLog
    @Published private(set) var expired: Bool
    @Published private(set) var signingIn = false
    @Published private(set) var clearing = false
    @Published private(set) var clearFailed = false
    var onUpdate: ((ProviderSnapshot?) -> Void)?
    var dailyLog: DailyUsageLog? { daily }
    var connected: Bool { status.snapshot != nil }

    private let paths: AppPaths
    private let makeReader: () -> any MuseReading
    private lazy var reader = makeReader()
    private let policy: FetchPolicy
    private var timer: Timer?
    private var readTask: Task<Void, Never>?
    private var active = true
    private var sleeping = false
    /// If interrupted mid-login or mid-disconnect, finish clearing the profile on relaunch.
    /// Expiration and an aborted reconnect both preserve the previous history.
    private enum Recovery: String { case disconnect, reconnect, expired }
    private let recoveryURL: URL

    init(paths: AppPaths, reader: (any MuseReading)? = nil) {
        self.paths = paths
        makeReader = { reader ?? MuseBrowser() }
        var policy = FetchPolicy()
        policy.backgroundInterval = 15 * 60
        policy.maxBackoff = 60 * 60
        self.policy = policy
        recoveryURL = paths.supportDirectory.appendingPathComponent("muse-recovery")
        let recovery = (try? String(contentsOf: recoveryURL, encoding: .utf8)).flatMap(Recovery.init(rawValue:))
        let saved = recovery == nil ? SnapshotStore.load(paths.snapshotURL(.muse)) : nil
        let needsLogin = recovery == .expired || recovery == .reconnect
        expired = needsLogin
        clearFailed = recovery == .disconnect || recovery == .reconnect
        status = ProviderStatus(snapshot: saved, lastError: needsLogin ? .notSignedIn : nil)
        daily = saved == nil ? DailyUsageLog() : DailyUsageStore.load(.muse, paths: paths)
    }

    func start() {
        if clearFailed {
            erase(error: status.lastError, keepingHistory: expired)
        } else {
            refreshNow()
        }
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        if active { refreshNow() } else { pause() }
    }

    func willSleep() {
        sleeping = true
        pause()
    }

    func didWake() {
        sleeping = false
        refreshNow()
    }

    func clockDidChange() { schedule() }
    func networkDidReturn() { refreshNow() }

    func panelDidOpen(showing: Provider) {
        guard showing == .muse,
              policy.shouldFetchOnDemand(now: Date(), lastAttempt: status.lastAttempt,
                                         lastSuccess: status.snapshot?.fetchedAt) else { return }
        refreshNow()
    }

    func refreshNow() {
        guard connected, active, !sleeping, !status.isFetching else { return }
        fetch(interactive: false)
    }

    private func schedule() {
        timer?.invalidate()
        guard connected, active, !sleeping, !status.isFetching else { return }
        let reset = status.snapshot?[.sevenDay]?.resetsAt
        let delay = policy.nextDelay(now: Date(), lastAttempt: status.lastAttempt,
                                     consecutiveFailures: status.consecutiveFailures,
                                     popoverOpen: false, resetTimes: reset.map { [$0] } ?? [])
        timer = scheduleTimer(after: max(1, delay), tolerance: min(30, delay * 0.1)) { [weak self] in
            self?.refreshNow()
        }
    }

    func connect() {
        guard active, !sleeping, !connected, !status.isFetching, !clearing, !clearFailed else { return }
        do {
            try mark(expired ? .reconnect : .disconnect)
        } catch {
            status.fail(.failed(nil))
            onUpdate?(nil)
            return
        }
        signingIn = true
        status.lastError = nil
        fetch(interactive: true)
    }

    private func fetch(interactive: Bool) {
        timer?.invalidate()
        status.begin(at: Date())
        readTask = Task { [weak self, reader] in
            guard !Task.isCancelled else { return }
            let result = await reader.read(interactive: interactive)
            guard !Task.isCancelled, let self else { return }
            self.readTask = nil
            self.signingIn = false
            switch result {
            case .success(let snapshot):
                self.accept(snapshot, interactive: interactive)
            case .failure(let error):
                // Closing the login window is cancellation, not an expired session.
                if interactive {
                    self.erase(error: error == .notSignedIn ? nil : error, keepingHistory: self.expired)
                } else if error == .notSignedIn {
                    self.erase(error: error, keepingHistory: true)
                } else {
                    self.status.fail(error)
                    self.onUpdate?(nil)
                    self.schedule()
                }
            }
        }
    }

    private func accept(_ snapshot: ProviderSnapshot, interactive: Bool) {
        // A saved snapshot is also our opt-in for background updates after a restart.
        do {
            try SnapshotStore.save(snapshot, to: paths.snapshotURL(.muse))
            if interactive {
                // Even if the person signs back in with the same account, there is no
                // account identifier in our readings to verify continuity.
                try DailyUsageStore.save(DailyUsageLog(), .muse, paths: paths)
                try FileManager.default.removeItem(at: recoveryURL)
                expired = false
            }
        } catch {
            if interactive {
                erase(error: .failed(nil), keepingHistory: expired)
                return
            }
        }
        record(snapshot)
        status.succeed(snapshot)
        onUpdate?(snapshot)
        schedule()
    }

    private func record(_ snapshot: ProviderSnapshot) {
        guard let window = snapshot[.sevenDay] else { return }
        let previous = status.snapshot
        var log = daily
        if previous?.plan != snapshot.plan { log.last = nil }
        log.record(window, at: snapshot.fetchedAt)
        // DailyUsageLog handles full timestamps. A date-only reset still identifies
        // the week, but must never be presented as a countdown to an invented time.
        if let previous, previous.plan == snapshot.plan, let old = previous[.sevenDay],
           old.resetsAt == nil || window.resetsAt == nil,
           let before = previous.museResetLabel, let after = snapshot.museResetLabel {
            let same = Self.monthDay(before) == Self.monthDay(after)
            let amount = same ? window.usedPercent - old.usedPercent : window.usedPercent
            if amount > 0 { log.days[DailyUsageLog.dayKey(snapshot.fetchedAt), default: 0] += amount }
        }
        if daily != log {
            daily = log
            try? DailyUsageStore.save(log, .muse, paths: paths)
        }
    }

    /// A language change from "Nov 22" to "11月22日" is not a new week.
    private static func monthDay(_ label: String) -> String {
        let parts = label.split(separator: " ")
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 2, let month = months.firstIndex(of: String(parts[0])),
              let day = Int(parts[1]) else { return label }
        return "\(month + 1)月\(day)日"
    }

    private func pause() {
        let wasSigningIn = signingIn
        cancelRead()
        if wasSigningIn { erase(error: nil, keepingHistory: expired) }
    }

    private func cancelRead() {
        timer?.invalidate()
        guard let task = readTask else { return }
        task.cancel()
        readTask = nil
        reader.cancel()
        status.isFetching = false
        signingIn = false
    }

    private func mark(_ action: Recovery) throws {
        try paths.ensureDirectory()
        try writeAtomically(Data(action.rawValue.utf8), to: recoveryURL, permissions: 0o600)
    }

    func disconnect() {
        guard !clearing else { return }
        cancelRead()
        erase(error: nil, keepingHistory: false)
    }

    private func erase(error: ProviderError?, keepingHistory: Bool) {
        clearing = true
        clearFailed = false
        expired = keepingHistory
        status = ProviderStatus(lastError: error)
        daily = DailyUsageLog()
        let manager = FileManager.default
        try? mark(keepingHistory ? .reconnect : .disconnect)
        var removed = true
        var files = [paths.snapshotURL(.muse)]
        if !keepingHistory { files.append(DailyUsageStore.url(.muse, paths: paths)) }
        for file in files {
            do { try manager.removeItem(at: file) }
            catch CocoaError.fileNoSuchFile { }
            catch { removed = false }
        }
        Task {
            do {
                try await reader.clear()
                if removed {
                    if keepingHistory {
                        try mark(.expired)
                    } else if manager.fileExists(atPath: recoveryURL.path) {
                        try manager.removeItem(at: recoveryURL)
                    }
                }
                clearFailed = !removed
            } catch {
                clearFailed = true
            }
            clearing = false
            onUpdate?(nil)
        }
    }
}
