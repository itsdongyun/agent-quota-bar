import Foundation
import Observation

/// Central state store coordinating quota fetches, per-account smart polling, backoff, and user limit filtering.
///
/// Every provider can have several accounts (`QuotaSettings.accounts`). Usage, status, polling, and backoff
/// are kept per account; reset announcements and limit filters stay per provider.
@MainActor
@Observable
public final class QuotaStore {
    public private(set) var snapshots: [AccountID: ProviderQuotaSnapshot] = [:]
    /// Accounts not checked yet have no entry; read with `status(of:)`.
    public private(set) var connectionStatuses: [AccountID: ProviderConnectionStatus] = [:]
    public private(set) var resetAnnouncements: [ProviderID: ResetAnnouncement] = [:]
    /// Early resets seen in the app's own usage data (see `DetectedReset`).
    public private(set) var detectedResets: [AccountID: DetectedReset] = [:]
    public private(set) var isRefreshing = false
    public private(set) var refreshingAccounts: Set<AccountID> = []
    public private(set) var lastUpdatedAt: Date?
    /// Smart polling level of each account.
    public private(set) var refreshStates: [AccountID: SmartRefreshState] = [:]
    /// Failure backoff of each account's automatic fetches.
    public private(set) var backoffStates: [AccountID: FetchBackoffState] = [:]

    public var settings: QuotaSettings {
        didSet { settingsStore.save(settings) }
    }

    /// User-initiated fetches (refresh button, opening the popover) closer together than this are skipped:
    /// the data is already fresh and back-to-back requests are what trigger 429s.
    static let userRefreshMinimumInterval: TimeInterval = 10
    /// Opening the popover only refetches data older than this; it is opened far more often than the refresh
    /// button is pressed, and Antigravity's CLI takes seconds per run.
    static let popoverRefreshMinimumInterval: TimeInterval = 60

    private let makeProvider: (AccountID) -> (any QuotaProvider)?
    private var providerCache: [AccountID: any QuotaProvider] = [:]
    private let announcementService: ResetAnnouncementService
    private let settingsStore: QuotaSettingsStoring
    private let snapshotStore: QuotaSnapshotStoring
    private var isStarted = false
    private var scheduledTasks: [AccountID: Task<Void, Never>] = [:]
    private var announcementTask: Task<Void, Never>?
    private var refreshAllTask: Task<Void, Never>?
    private var inFlightProviderTasks: [AccountID: Task<Bool, Never>] = [:]
    /// Bumped when an account's login or enabled state changes, so a fetch that started before the change
    /// is neither reused nor allowed to write its stale result.
    private var sessionGenerations: [AccountID: Int] = [:]
    private var inFlightGenerations: [AccountID: Int] = [:]
    private var lastRequestAt: [AccountID: Date] = [:]
    private var lastUserRefreshAt: Date?
    private var appNapActivity: NSObjectProtocol?

    /// - Parameters:
    ///   - providers: adapters for the primary accounts only (tests). Ignored when `makeProvider` is given.
    ///   - makeProvider: builds the adapter of any account; defaults to `QuotaProviderFactory`.
    public init(
        providers: [any QuotaProvider]? = nil,
        makeProvider: ((AccountID) -> (any QuotaProvider)?)? = nil,
        announcementService: ResetAnnouncementService = ResetAnnouncementService(),
        settingsStore: QuotaSettingsStoring = UserDefaultsQuotaSettingsStore(),
        snapshotStore: QuotaSnapshotStoring = FileQuotaSnapshotStore()
    ) {
        if let makeProvider {
            self.makeProvider = makeProvider
        } else if let providers {
            let byProvider = Dictionary(providers.map { ($0.providerID, $0) }, uniquingKeysWith: { first, _ in first })
            self.makeProvider = { $0.isPrimary ? byProvider[$0.provider] : nil }
        } else {
            self.makeProvider = { QuotaProviderFactory.make($0) }
        }
        self.announcementService = announcementService
        self.settingsStore = settingsStore
        self.snapshotStore = snapshotStore
        self.settings = settingsStore.load()
        let accountIDs = Set(settings.accounts.map(\.id))
        // Snapshots of accounts removed while the app was not running are dropped.
        let cachedSnapshots = snapshotStore.load().filter { accountIDs.contains($0.key) }
        self.snapshots = cachedSnapshots
        self.lastUpdatedAt = cachedSnapshots.values.map(\.fetchedAt).max()
    }

    /// Fetches every enabled provider now, then keeps each on its own smart schedule.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        // A menu bar app is a prime App Nap target; napping delays the polling timers for minutes.
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Periodic quota refresh"
        )
        Task {
            await refreshAll()
        }
        scheduleAnnouncementRefresh()
    }

    public func stop() {
        isStarted = false
        announcementTask?.cancel()
        announcementTask = nil
        for task in scheduledTasks.values {
            task.cancel()
        }
        scheduledTasks.removeAll()
        if let appNapActivity {
            ProcessInfo.processInfo.endActivity(appNapActivity)
            self.appNapActivity = nil
        }
    }

    /// Refreshes all enabled providers concurrently so slower CLI probes do not block fast HTTP providers.
    /// A call made while a refresh runs is skipped, unless `force` is set: then it waits for the running pass
    /// and starts a new one, so a user-requested recheck always sees the latest login state.
    /// Providers still backing off are skipped unless `bypassBackoff` is set.
    public func refreshAll(force: Bool = false, bypassBackoff: Bool = false) async {
        if refreshAllTask != nil {
            guard force else { return }
            while let running = refreshAllTask {
                await running.value
            }
        }

        isRefreshing = true
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefreshAll(bypassBackoff: bypassBackoff)
            // Cleared inside the task so waiters that resume after it see no running pass.
            self.refreshAllTask = nil
            self.isRefreshing = false
        }
        refreshAllTask = task
        await task.value
    }

    /// The refresh button: ignores backoff and returns every account to one-minute polling.
    public func userRefresh() async {
        let now = Date()
        if let lastUserRefreshAt, now.timeIntervalSince(lastUserRefreshAt) < Self.userRefreshMinimumInterval {
            return
        }
        lastUserRefreshAt = now
        for accountID in activeAccountIDs {
            refreshStates[accountID, default: SmartRefreshState()].activate()
        }
        // Force: a pass already running (wake, start) may have skipped accounts that are backing off.
        await refreshAll(force: true, bypassBackoff: true)
    }

    /// Opening the popover means the user is looking: poll every minute again, and fetch accounts whose data
    /// is older than the minimum interval, ignoring backoff like any user action.
    public func popoverDidOpen() {
        let now = Date()
        var stale: [AccountID] = []
        for accountID in activeAccountIDs {
            refreshStates[accountID, default: SmartRefreshState()].activate()
            if let last = lastRequestAt[accountID], now.timeIntervalSince(last) < Self.popoverRefreshMinimumInterval {
                scheduleNextRefresh(for: accountID)
            } else {
                stale.append(accountID)
            }
        }
        guard !stale.isEmpty else { return }
        Task { [weak self] in
            await self?.refreshAccounts(stale, bypassBackoff: true)
        }
    }

    /// After the Mac wakes, timers that were due during sleep fire at once; refresh now within backoff.
    public func handleSystemWake() {
        AppLogger.store.info("System woke; refreshing accounts")
        Task { [weak self] in
            await self?.refreshAll()
        }
    }

    // MARK: - Accounts

    public func status(of accountID: AccountID) -> ProviderConnectionStatus {
        connectionStatuses[accountID] ?? .unknown
    }

    /// An account finished signing in: add it (or replace its email), start over with a clean schedule, and
    /// fetch right away. Usage of a previous login (maybe another person) is never compared with the new one.
    /// A sign-in that reports no email clears the old one: the new login may be another person, and a stale
    /// email would show their name and skew the duplicate check. A later fetch fills it back when it can.
    public func accountDidSignIn(_ accountID: AccountID, email: String?) {
        if let index = settings.accounts.firstIndex(where: { $0.id == accountID }) {
            settings.accounts[index].email = email
        } else {
            let insertAt = (settings.accounts.lastIndex { $0.provider == accountID.provider }).map { $0 + 1 }
                ?? settings.accounts.endIndex
            settings.accounts.insert(ProviderAccount(id: accountID, email: email), at: insertAt)
        }
        resetSession(of: accountID, status: .unknown)
        guard settings.isActive(accountID) else { return }
        Task { [weak self] in
            await self?.refreshAccounts([accountID], bypassBackoff: true)
        }
    }

    /// Forgets an account and all its data. The caller deletes its login first (Keychain item or folder).
    public func removeAccount(_ accountID: AccountID) {
        settings.accounts.removeAll { $0.id == accountID }
        resetSession(of: accountID, status: nil)
        providerCache.removeValue(forKey: accountID)
        lastRequestAt.removeValue(forKey: accountID)
    }

    public func setAccountEnabled(_ enabled: Bool, for accountID: AccountID) {
        guard let index = settings.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        settings.accounts[index].isEnabled = enabled
        if !enabled {
            sessionGenerations[accountID, default: 0] += 1
            detectedResets.removeValue(forKey: accountID)
            scheduledTasks.removeValue(forKey: accountID)?.cancel()
            return
        }
        guard settings.isActive(accountID) else { return }
        refreshStates[accountID] = SmartRefreshState()
        Task { [weak self] in
            await self?.refreshAccounts([accountID], bypassBackoff: true)
        }
    }

    /// Moves an account into `target`'s place among its provider's accounts: after it when moving down,
    /// before it when moving up. The order is the one the popover lists and colors the accounts in.
    public func moveAccount(_ moved: AccountID, onto target: AccountID) {
        guard moved != target, moved.provider == target.provider else { return }
        var ordered = settings.accounts(for: moved.provider)
        guard let from = ordered.firstIndex(where: { $0.id == moved }),
              let to = ordered.firstIndex(where: { $0.id == target })
        else {
            return
        }
        ordered.insert(ordered.remove(at: from), at: to)
        var next = ordered.makeIterator()
        settings.accounts = settings.accounts.map { $0.provider == moved.provider ? (next.next() ?? $0) : $0 }
    }

    /// Called on every keystroke, so the text is kept as typed (a trailing space may be the gap before the
    /// next word); `ProviderAccount.displayLabel` trims it when shown.
    public func setNickname(_ nickname: String, for accountID: AccountID) {
        guard let index = settings.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        let isBlank = nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        settings.accounts[index].nickname = isBlank ? nil : nickname
    }

    /// True when an earlier account of the same provider is signed in with the same email.
    public func isDuplicate(_ accountID: AccountID) -> Bool {
        let accounts = settings.accounts(for: accountID.provider)
        guard let index = accounts.firstIndex(where: { $0.id == accountID }),
              let email = accounts[index].normalizedEmail
        else {
            return false
        }
        return accounts[..<index].contains { $0.normalizedEmail == email }
    }

    private func resetSession(of accountID: AccountID, status: ProviderConnectionStatus?) {
        sessionGenerations[accountID, default: 0] += 1
        scheduledTasks.removeValue(forKey: accountID)?.cancel()
        snapshots.removeValue(forKey: accountID)
        detectedResets.removeValue(forKey: accountID)
        snapshotStore.save(snapshots)
        refreshStates[accountID] = SmartRefreshState()
        backoffStates[accountID] = .initial
        refreshingAccounts.remove(accountID)
        connectionStatuses[accountID] = status
    }

    private var activeAccountIDs: [AccountID] {
        settings.activeAccounts.map(\.id)
    }

    private var enabledProviderIDs: [ProviderID] {
        ProviderID.allCases.filter { settings.preferences(for: $0).isEnabled }
    }

    private func provider(for accountID: AccountID) -> (any QuotaProvider)? {
        if let cached = providerCache[accountID] { return cached }
        guard let created = makeProvider(accountID) else { return nil }
        providerCache[accountID] = created
        return created
    }

    private func performRefreshAll(bypassBackoff: Bool) async {
        let activeAccounts = activeAccountIDs
        let inactiveAccounts = settings.accounts.map(\.id).filter { !settings.isActive($0) }

        for providerID in ProviderID.allCases where !settings.preferences(for: providerID).isEnabled {
            resetAnnouncements.removeValue(forKey: providerID)
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                await self?.refreshAccounts(activeAccounts, bypassBackoff: bypassBackoff)
            }
            group.addTask { [weak self] in
                await self?.refreshAnnouncements()
            }
            for accountID in inactiveAccounts {
                group.addTask { [weak self] in
                    await self?.probeInactiveAccountStatus(accountID)
                }
            }
        }

        if activeAccounts.isEmpty {
            lastUpdatedAt = Date()
        }
    }

    /// Fetches usage for the given accounts concurrently.
    private func refreshAccounts(_ accountIDs: [AccountID], bypassBackoff: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            for accountID in accountIDs {
                group.addTask { [weak self] in
                    _ = await self?.refreshAccountIfAllowed(accountID, bypassBackoff: bypassBackoff)
                }
            }
        }
    }

    /// Refreshes connection statuses concurrently. When `forceVerify` is false (e.g. opening Settings),
    /// existing runtime fetch errors (rate limits, API errors, login/keychain errors) are preserved
    /// instead of being overwritten by lightweight binary/file existence checks.
    public func refreshConnectionStatuses(forceVerify: Bool = false) async {
        var probes: [(AccountID, any QuotaProvider)] = []
        for account in settings.accounts {
            if let provider = provider(for: account.id) {
                probes.append((account.id, provider))
            }
        }
        let probed = await withTaskGroup(of: (AccountID, ProviderConnectionStatus).self) { group in
            for (accountID, provider) in probes {
                group.addTask {
                    (accountID, await provider.checkConnectionStatus())
                }
            }
            var results: [(AccountID, ProviderConnectionStatus)] = []
            for await item in group {
                results.append(item)
            }
            return results
        }

        for (accountID, status) in probed where settings.account(accountID) != nil {
            if !settings.isActive(accountID) {
                connectionStatuses[accountID] = status
            } else {
                applyPassiveStatusCheck(status, for: accountID)
            }
        }

        if forceVerify {
            await refreshAll(force: true)
        }
    }

    /// The account's windows allowed by the user's filter. Windows whose reset has passed since the last
    /// successful fetch (offline, rate limited, or loaded from disk) are shown as reset, not with stale usage.
    public func visibleWindows(for accountID: AccountID, now: Date = Date()) -> [QuotaWindow] {
        guard let snapshot = snapshots[accountID] else { return [] }
        let prefs = settings.preferences(for: accountID.provider)
        return snapshot.windows
            .filter { prefs.allows($0) }
            .map { $0.resolvingPassedReset(at: now) }
    }

    /// Short and weekly window summaries for each active account, in display order.
    public func usageSummaries(now: Date = Date()) -> [ProviderUsageSummary] {
        settings.activeAccounts.map { account in
            UsageSummaryMath.summary(
                for: account.id,
                accountLabel: account.displayLabel,
                windows: visibleWindows(for: account.id, now: now),
                hasUsageData: snapshots[account.id]?.windows.isEmpty == false
            )
        }
    }

    public func setProviderEnabled(_ enabled: Bool, for providerID: ProviderID) {
        var prefs = settings.preferences(for: providerID)
        prefs.isEnabled = enabled
        settings.providerPreferences[providerID] = prefs
        let accounts = settings.accounts(for: providerID).map(\.id)
        if !enabled {
            resetAnnouncements.removeValue(forKey: providerID)
            for accountID in accounts {
                sessionGenerations[accountID, default: 0] += 1
                detectedResets.removeValue(forKey: accountID)
                scheduledTasks.removeValue(forKey: accountID)?.cancel()
            }
            return
        }

        let active = accounts.filter { settings.isActive($0) }
        for accountID in active {
            refreshStates[accountID] = SmartRefreshState()
        }
        Task { [weak self] in
            await self?.refreshAccounts(active, bypassBackoff: true)
        }
        // Cached providers answer from the cache, so only the newly enabled one is requested.
        Task { [weak self] in
            await self?.refreshAnnouncements()
        }
    }

    public func updatePreferences(_ transform: (inout ProviderLimitPreferences) -> Void, for providerID: ProviderID) {
        var prefs = settings.preferences(for: providerID)
        transform(&prefs)
        settings.providerPreferences[providerID] = prefs
    }

    // MARK: - Private

    private func refreshAccountIfAllowed(_ accountID: AccountID, bypassBackoff: Bool) async -> Bool {
        let backoff = backoffStates[accountID] ?? .initial
        if !bypassBackoff, !FetchBackoffPolicy.shouldFetch(backoff, now: Date()) {
            let remaining = Int((backoff.retryNotBefore?.timeIntervalSinceNow ?? 0).rounded(.up))
            AppLogger.store.info(
                "\(accountID.logName, privacy: .public) automatic refresh skipped: backing off \(remaining, privacy: .public)s after \(backoff.consecutiveFailures, privacy: .public) failure(s)"
            )
            scheduleNextRefresh(for: accountID)
            return false
        }
        return await refreshAccount(accountID)
    }

    @discardableResult
    private func refreshAccount(_ accountID: AccountID) async -> Bool {
        let generation = sessionGenerations[accountID, default: 0]
        while let existing = inFlightProviderTasks[accountID] {
            if inFlightGenerations[accountID] == generation {
                return await existing.value
            }
            // Started before a sign-in or sign-out: its answer belongs to the old login, so fetch again after it.
            _ = await existing.value
        }

        guard settings.account(accountID) != nil, let provider = provider(for: accountID) else {
            refreshingAccounts.remove(accountID)
            return false
        }

        refreshingAccounts.insert(accountID)
        lastRequestAt[accountID] = Date()
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                self.refreshingAccounts.remove(accountID)
                self.inFlightProviderTasks[accountID] = nil
                self.scheduleNextRefresh(for: accountID)
            }

            do {
                let snapshot = try await provider.fetchUsage()
                guard self.sessionGenerations[accountID, default: 0] == generation else { return false }
                self.recordSuccess(snapshot, for: accountID)
                return true
            } catch {
                guard self.sessionGenerations[accountID, default: 0] == generation else { return false }
                self.recordFailure(error, for: accountID)
                return false
            }
        }
        inFlightProviderTasks[accountID] = task
        inFlightGenerations[accountID] = generation
        return await task.value
    }

    private func recordSuccess(_ snapshot: ProviderQuotaSnapshot, for accountID: AccountID) {
        let previous = snapshots[accountID]
        // The CLI login of a primary account can switch to another person; never compare their usage.
        let sameIdentity = previous?.accountLabel == nil || snapshot.accountLabel == nil
            || previous?.accountLabel == snapshot.accountLabel
        if let previous, sameIdentity,
           let detected = DetectedReset.detect(previous: previous, current: snapshot, now: Date())
        {
            detectedResets[accountID] = detected
            AppLogger.store.info(
                "\(accountID.logName, privacy: .public) early reset detected: \(detected.windows.map(\.id).joined(separator: ","), privacy: .public)"
            )
        } else if !sameIdentity {
            detectedResets.removeValue(forKey: accountID)
        }
        if let label = snapshot.accountLabel, !label.isEmpty,
           let index = settings.accounts.firstIndex(where: { $0.id == accountID }),
           settings.accounts[index].email != label
        {
            settings.accounts[index].email = label
        }
        snapshots[accountID] = snapshot
        snapshotStore.save(snapshots)
        connectionStatuses[accountID] = .connected
        refreshStates[accountID, default: SmartRefreshState()].record(snapshot)
        backoffStates[accountID] = .initial
        lastUpdatedAt = Date()
        let mode = refreshStates[accountID]?.mode ?? .active
        AppLogger.store.info(
            "\(accountID.logName, privacy: .public) fetched; next in \(Int(mode.interval), privacy: .public)s (\(String(describing: mode), privacy: .public))"
        )
    }

    private func recordFailure(_ error: Error, for accountID: AccountID) {
        if let providerError = error as? QuotaProviderError {
            connectionStatuses[accountID] = providerError.connectionStatus
        } else {
            connectionStatuses[accountID] = .error(.message(error.localizedDescription))
        }

        let now = Date()
        guard let failure = FetchBackoffPolicy.failure(for: error, now: now) else {
            AppLogger.store.warning(
                "\(accountID.logName, privacy: .public) fetch failed: \(String(describing: error), privacy: .public)"
            )
            return
        }
        let next = FetchBackoffPolicy.recordFailure(
            backoffStates[accountID] ?? .initial,
            failure: failure,
            now: now,
            jitterFraction: Double.random(in: 0...FetchBackoffPolicy.maxJitterFraction)
        )
        backoffStates[accountID] = next
        let delay = Int((next.retryNotBefore?.timeIntervalSince(now) ?? 0).rounded(.up))
        AppLogger.store.warning(
            "\(accountID.logName, privacy: .public) fetch failed: \(String(describing: error), privacy: .public); backing off \(delay, privacy: .public)s after \(next.consecutiveFailures, privacy: .public) failure(s)"
        )
    }

    /// Plans the account's next automatic fetch after its smart interval, or later if it is backing off.
    /// Called after every request, so a manual or popover fetch pushes the timer back instead of letting
    /// the scheduled one follow seconds later.
    private func scheduleNextRefresh(for accountID: AccountID) {
        scheduledTasks.removeValue(forKey: accountID)?.cancel()
        guard isStarted, settings.isActive(accountID) else { return }

        // While a reset is announced as imminent, keep polling every minute so it shows up right away.
        let watching = resetAnnouncements[accountID.provider].map { $0.kind == .watch && $0.isActive(at: Date()) } ?? false
        let interval = watching ? SmartRefreshMode.active.interval : (refreshStates[accountID] ?? SmartRefreshState()).interval
        var dueAt = Date().addingTimeInterval(interval)
        if let notBefore = backoffStates[accountID]?.retryNotBefore, notBefore > dueAt {
            dueAt = notBefore
        }
        scheduledTasks[accountID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, dueAt.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            // Detach first: the fetch reschedules this account, and cancelling the running task
            // would cancel its in-flight announcement request too.
            self.scheduledTasks[accountID] = nil
            await self.refreshAccounts([accountID], bypassBackoff: false)
        }
    }

    private func probeInactiveAccountStatus(_ accountID: AccountID) async {
        guard let provider = provider(for: accountID) else {
            connectionStatuses[accountID] = .unknown
            return
        }
        let status = await provider.checkConnectionStatus()
        guard settings.account(accountID) != nil else { return }
        connectionStatuses[accountID] = status
    }

    private func applyPassiveStatusCheck(_ probed: ProviderConnectionStatus, for accountID: AccountID) {
        let current = connectionStatuses[accountID] ?? .unknown
        switch probed {
        case .notInstalled, .loginRequired, .sessionExpired, .keychainDenied:
            connectionStatuses[accountID] = probed
        case .connected:
            switch current {
            case .unknown, .notInstalled, .connected:
                connectionStatuses[accountID] = .connected
            case .loginRequired, .sessionExpired, .keychainDenied, .rateLimited, .error:
                // Keep active fetch failures until an actual fetch succeeds.
                break
            }
        case .unknown, .rateLimited, .error:
            connectionStatuses[accountID] = probed
        }
    }

    /// Fetches reset announcements for all enabled providers together, on their own slow schedule rather than
    /// with each usage refresh: they are announced hours ahead and are not usage data.
    private func refreshAnnouncements(ignoringCache: Bool = false) async {
        let enabled = enabledProviderIDs
        guard !enabled.isEmpty else { return }
        let fetched = await announcementService.fetchAnnouncements(for: enabled, ignoringCache: ignoringCache)
        for providerID in ProviderID.allCases {
            if settings.preferences(for: providerID).isEnabled, enabled.contains(providerID) {
                resetAnnouncements[providerID] = fetched[providerID]
            } else if !settings.preferences(for: providerID).isEnabled {
                resetAnnouncements.removeValue(forKey: providerID)
            }
        }
    }

    private func scheduleAnnouncementRefresh() {
        announcementTask?.cancel()
        let interval = announcementService.minimumFetchInterval
        announcementTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                // The tick lands right at the cache's edge; skip the cache so it never slips a whole period.
                await self.refreshAnnouncements(ignoringCache: true)
            }
        }
    }
}
