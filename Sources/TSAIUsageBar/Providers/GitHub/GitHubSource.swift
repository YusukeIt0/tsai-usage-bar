import AppKit
import UsageCore

/// GitHub Actions: this month's included usage for private repositories, read about hourly
/// from GitHub's billing summary, plus per-day usage for the chart, and the account's
/// contribution calendar and pull request figures, read together with the usage.
@MainActor
final class GitHubSource: ObservableObject, UsageSource {
    typealias UsageReader = @Sendable () async -> Result<ProviderSnapshot, ProviderError>
    typealias DailyReader = @Sendable ([String]) async -> Result<GitHubDailyClient.Result, ProviderError>
    typealias ContributionsReader = @Sendable () async -> Result<ContributionCalendar, ProviderError>
    typealias PullRequestsReader = @Sendable () async -> Result<PullRequestStats, ProviderError>
    typealias DeviceFlowStarter = @Sendable () async throws -> GitHubAuth.DeviceCode
    typealias ApprovalWaiter = @Sendable (GitHubAuth.DeviceCode) async throws -> GitHubAuth.Tokens

    let provider = Provider.github
    /// GitHub's "Budgets and alerts" page for the signed-in personal account.
    static let budgetsURL = URL(string: "https://github.com/settings/billing/budgets")!
    @Published private(set) var status = ProviderStatus()
    @Published private(set) var login: String?
    /// True from pressing Connect until GitHub approves, connecting fails or it is cancelled.
    @Published private(set) var connecting = false
    /// Shown while connecting: the code the person enters in the browser.
    @Published private(set) var deviceCode: String?
    @Published private(set) var connectError: GitHubAuth.AuthError?
    /// Per-day private Actions usage read from GitHub for the chart.
    @Published private(set) var daily: GitHubDailyCache
    @Published private(set) var dailyLoading = false
    @Published private(set) var dailyFailed = false
    /// The last contribution calendar read; kept when a later read fails.
    @Published private(set) var contributions: ContributionCalendar?
    @Published private(set) var contributionsFailed = false
    /// The last pull request figures read; kept when a later read fails.
    @Published private(set) var pullRequests: PullRequestStats?
    @Published private(set) var pullRequestsFailed = false
    /// Monthly Actions budget from Settings; changes the percent without reading again.
    @Published var budgetUSD: Double? {
        didSet {
            // Values saved by 0.1.6 have no amounts; read again so the budget can apply.
            let w = status.snapshot?.windows[.month]
            if budgetUSD != nil, w?.usedAmount == nil || w?.chargedAmount == nil { refresh(force: true) }
        }
    }
    var onUpdate: ((ProviderSnapshot?) -> Void)?

    private let paths: AppPaths
    private let readUsage: UsageReader
    private let readDays: DailyReader
    private let readContributions: ContributionsReader
    private let readPullRequests: PullRequestsReader
    /// Set after GitHub was opened to choose repositories, so the next panel opening reads again.
    private var recheckOnPanelOpen = false
    private let hasToken: () -> Bool
    private let forgetToken: () -> Void
    private let policy = GitHubFetchPolicy()
    private var timer: Timer?
    private var connectTask: Task<Void, Never>?
    /// Identifies the current connection attempt, so a cancelled one cannot clear a newer one.
    private var connectID = UUID()
    private var verificationURL: URL?
    private let startDeviceFlow: DeviceFlowStarter
    private let waitForApproval: ApprovalWaiter
    private let copyText: (String) -> Void
    private let openURL: (URL) -> Void
    private var active = true
    private var sleeping = false

    init(paths: AppPaths,
         readUsage: @escaping UsageReader = { await GitHubClient.readUsage() },
         readDays: @escaping DailyReader = { await GitHubDailyClient.read(days: $0) },
         readContributions: @escaping ContributionsReader = { await GitHubContributionsClient.read() },
         readPullRequests: @escaping PullRequestsReader = { await GitHubPullRequestsClient.read() },
         hasToken: @escaping () -> Bool = { GitHubAuth.load() != nil },
         forgetToken: @escaping () -> Void = { GitHubAuth.remove() },
         login: String? = GitHubAuth.load()?.login,
         startDeviceFlow: @escaping DeviceFlowStarter = { try await GitHubAuth.startDeviceFlow() },
         waitForApproval: @escaping ApprovalWaiter = { try await GitHubAuth.waitForApproval($0) },
         copyText: @escaping (String) -> Void = { text in
             NSPasteboard.general.clearContents()
             NSPasteboard.general.setString(text, forType: .string)
         },
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.paths = paths
        self.readUsage = readUsage
        self.readDays = readDays
        self.readContributions = readContributions
        self.readPullRequests = readPullRequests
        self.hasToken = hasToken
        self.forgetToken = forgetToken
        self.login = login
        self.startDeviceFlow = startDeviceFlow
        self.waitForApproval = waitForApproval
        self.copyText = copyText
        self.openURL = openURL
        daily = GitHubDailyStore.load(paths: paths)
        contributions = login == nil ? nil : ContributionStore.load(paths: paths)
        pullRequests = login == nil ? nil : PullRequestStore.load(paths: paths)
        status.snapshot = SnapshotStore.load(paths.snapshotURL(.github))
    }

    /// The month window measured against free usage plus the budget, when one is set.
    func display(_ window: WindowKind, now: Date) -> WindowDisplay {
        var snapshot = status.snapshot
        if var s = snapshot, let w = s.windows[.month] {
            s.windows[.month] = GitHubActionsUsage.applyingBudget(w, budgetUSD: budgetUSD)
            snapshot = s
        }
        return WindowDisplay.evaluate(snapshot, window, now: now)
    }

    func start() { refresh(force: false) }

    func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        if active { refresh(force: true) } else { timer?.invalidate() }
    }

    func refreshNow() { refresh(force: true) }

    func panelDidOpen(showing: Provider) {
        guard showing == .github else { return }
        if recheckOnPanelOpen {
            recheckOnPanelOpen = false
            refresh(force: true)
        } else if policy.shouldFetchOnPanelOpen(now: Date(), lastAttempt: status.lastAttempt) {
            refresh(force: true)
        }
    }

    func willSleep() { sleeping = true }

    func didWake() {
        sleeping = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated { self.refresh(force: false) }
        }
    }

    // MARK: Reading

    func refresh(force: Bool) {
        guard active, !status.isFetching, !sleeping else { return }
        guard hasToken() else {
            status.lastError = .notSignedIn
            return
        }
        guard policy.shouldFetch(force: force, now: Date(), lastAttempt: status.lastAttempt) else {
            schedule()
            return
        }
        status.begin(at: Date())
        timer?.invalidate()
        let readUsage = readUsage
        let readContributions = readContributions
        let readPullRequests = readPullRequests
        Task {
            async let calendar = readContributions()
            async let pulls = readPullRequests()
            let result = await readUsage()
            switch await calendar {
            case .success(let c):
                self.contributions = c
                self.contributionsFailed = false
                try? self.paths.ensureDirectory()
                try? ContributionStore.save(c, paths: self.paths)
            case .failure:
                self.contributionsFailed = true
            }
            switch await pulls {
            case .success(let p):
                self.pullRequests = p
                self.pullRequestsFailed = false
                try? self.paths.ensureDirectory()
                try? PullRequestStore.save(p, paths: self.paths)
            case .failure:
                self.pullRequestsFailed = true
            }
            switch result {
            case .success(let snap):
                self.status.succeed(snap)
                try? self.paths.ensureDirectory()
                try? SnapshotStore.save(snap, to: self.paths.snapshotURL(.github))
                self.onUpdate?(snap)
            case .failure(let e):
                self.status.fail(e)
                if e == .notSignedIn { self.login = nil }
                self.onUpdate?(nil)
            }
            self.schedule()
        }
    }

    private func schedule() {
        timer?.invalidate()
        guard !sleeping, active, hasToken() else { return }
        timer = scheduleTimer(after: policy.nextDelay(consecutiveFailures: status.consecutiveFailures), tolerance: 300) { [weak self] in
            self?.refresh(force: true)
        }
    }

    /// Reads the shown days that are missing or recent. One read at a time.
    func loadDays(_ keys: [String]) {
        guard login != nil, !dailyLoading else { return }
        let needed = daily.needsRead(keys, now: Date())
        guard !needed.isEmpty else { return }
        dailyLoading = true
        let readDays = readDays
        Task {
            let result = await readDays(needed)
            self.dailyLoading = false
            switch result {
            case .success(let r):
                var cache = self.daily
                cache.apply(amounts: r.amounts, included: r.included, now: Date())
                self.daily = cache
                self.dailyFailed = false
                try? GitHubDailyStore.save(cache, paths: self.paths)
            case .failure:
                self.dailyFailed = true
            }
        }
    }

    // MARK: Pull requests

    /// Opens GitHub to install the app on chosen repositories (first time) or to change them.
    /// The figures are read again the next time the GitHub panel opens.
    func choosePrivateRepositories() {
        let url = pullRequests?.installationID.map(GitHubPullRequestsClient.installationURL) ?? GitHubPullRequestsClient.installURL
        recheckOnPanelOpen = true
        openURL(url)
    }

    // MARK: Connection

    /// Device flow: gets a code, copies it and waits for approval. The connect sheet shows the
    /// code first; GitHub opens only from its Open GitHub button (`openVerificationPage`).
    func connect() {
        guard connectTask == nil else { return }
        connectError = nil
        connecting = true
        let id = UUID()
        connectID = id
        let startDeviceFlow = startDeviceFlow
        let waitForApproval = waitForApproval
        connectTask = Task {
            defer { if self.connectID == id { self.endConnecting() } }
            do {
                let code = try await startDeviceFlow()
                try Task.checkCancellation()
                self.deviceCode = code.userCode
                self.verificationURL = code.verificationURL
                self.copyText(code.userCode)
                let tokens = try await waitForApproval(code)
                self.login = tokens.login
                self.status.lastError = nil
                self.refresh(force: true)
            } catch is CancellationError {
                return
            } catch {
                // A cancelled attempt can also end in a network error; it is not a failure.
                guard self.connectID == id else { return }
                self.connectError = (error as? GitHubAuth.AuthError) ?? .network
            }
        }
    }

    /// Copies the code again, for the connect sheet.
    func copyCode() {
        if let deviceCode { copyText(deviceCode) }
    }

    /// Opens GitHub's code entry page, for the connect sheet.
    func openVerificationPage() {
        if let verificationURL { openURL(verificationURL) }
    }

    func cancelConnect() {
        connectTask?.cancel()
        connectID = UUID()
        endConnecting()
    }

    private func endConnecting() {
        connectTask = nil
        connecting = false
        deviceCode = nil
        verificationURL = nil
    }

    /// Forgets the token on this Mac. The authorization itself can be revoked on GitHub.
    func disconnect() {
        forgetToken()
        timer?.invalidate()
        login = nil
        status = ProviderStatus(lastError: .notSignedIn)
        daily = GitHubDailyCache()
        GitHubDailyStore.remove(paths: paths)
        contributions = nil
        ContributionStore.remove(paths: paths)
        pullRequests = nil
        PullRequestStore.remove(paths: paths)
        try? FileManager.default.removeItem(at: paths.snapshotURL(.github))
    }
}
