import Foundation

/// Popover grouping of quota windows: short rolling limits (5-hour or daily) vs weekly limits.
public enum UsageSlot: String, CaseIterable, Sendable, Identifiable {
    case short
    case weekly

    public var id: String { rawValue }
}

/// How urgently a window needs attention, judged from usage and projected burn at reset.
public enum PaceLevel: Int, Comparable, Sendable {
    case normal = 0
    case warning
    case critical

    public static func < (lhs: PaceLevel, rhs: PaceLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One account's representative short and weekly windows for the popover and menu bar.
public struct ProviderUsageSummary: Identifiable, Equatable, Sendable {
    public let account: AccountID
    /// The account's nickname or email, for telling accounts of one provider apart.
    public let accountLabel: String?
    public let short: QuotaWindow?
    public let weekly: QuotaWindow?
    /// Whether the account's fetched usage lists any limit, even one at 0% or hidden in settings. Tells
    /// "no such limit" apart from "not known yet" when a window is `nil`.
    public let hasUsageData: Bool

    public var id: AccountID { account }
    public var provider: ProviderID { account.provider }

    public init(
        account: AccountID,
        accountLabel: String? = nil,
        short: QuotaWindow?,
        weekly: QuotaWindow?,
        hasUsageData: Bool = true
    ) {
        self.account = account
        self.accountLabel = accountLabel
        self.short = short
        self.weekly = weekly
        self.hasUsageData = hasUsageData
    }

    public init(provider: ProviderID, short: QuotaWindow?, weekly: QuotaWindow?) {
        self.init(account: .primary(provider), short: short, weekly: weekly)
    }

    public func window(for slot: UsageSlot) -> QuotaWindow? {
        switch slot {
        case .short: return short
        case .weekly: return weekly
        }
    }
}

/// Pure calculations behind the popover summary table, pace charts, and menu bar rings.
public enum UsageSummaryMath {
    public static let warningUsedPercent: Double = 75
    public static let criticalUsedPercent: Double = 90
    /// Projected usage at reset (`used / elapsed`) that flags a window.
    public static let warningProjectedPercent: Double = 80
    public static let criticalProjectedPercent: Double = 100
    /// Below this elapsed fraction the projection is too noisy to judge.
    public static let minimumElapsedForProjection: Double = 0.1

    /// Maps a window to its popover slot; windows longer than a day but shorter than a week are not shown.
    public static func slot(for window: QuotaWindow) -> UsageSlot? {
        switch window.cadence {
        case .fiveHour:
            return .short
        case .sevenDay:
            return .weekly
        case .other:
            let day: TimeInterval = 24 * 3600
            if window.windowDurationSeconds <= day * 1.5 { return .short }
            if window.windowDurationSeconds >= day * 6 { return .weekly }
            return nil
        }
    }

    /// Picks the provider-wide window for each slot. For Antigravity, where every bucket is
    /// model-scoped, prefers the primary Gemini group over secondary model groups (such as
    /// Claude/GPT or Argon) before falling back to the most used model-specific window.
    public static func summary(for provider: ProviderID, windows: [QuotaWindow]) -> ProviderUsageSummary {
        summary(for: .primary(provider), accountLabel: nil, windows: windows)
    }

    public static func summary(
        for account: AccountID,
        accountLabel: String?,
        windows: [QuotaWindow],
        hasUsageData: Bool = true
    ) -> ProviderUsageSummary {
        let provider = account.provider
        func pick(_ target: UsageSlot) -> QuotaWindow? {
            let candidates = windows.filter { slot(for: $0) == target }
            if let primary = candidates.first(where: { $0.category != .modelSpecific }) {
                return primary
            }
            if provider == .antigravity,
               let gemini = candidates.first(where: isPrimaryAntigravityWindow)
            {
                return gemini
            }
            return candidates.max { $0.usedPercent < $1.usedPercent }
        }
        return ProviderUsageSummary(
            account: account,
            accountLabel: accountLabel,
            short: pick(.short),
            weekly: pick(.weekly),
            hasUsageData: hasUsageData
        )
    }

    /// Each shown account's position among its provider's shown accounts (`0` for the first). The views
    /// color an account by it, so the popover and the menu bar give one account the same shade.
    public static func accountIndices(_ summaries: [ProviderUsageSummary]) -> [AccountID: Int] {
        var next: [ProviderID: Int] = [:]
        var indices: [AccountID: Int] = [:]
        for summary in summaries {
            indices[summary.account] = next[summary.provider, default: 0]
            next[summary.provider, default: 0] += 1
        }
        return indices
    }

    /// The short-term usage of one account, for a menu bar ring.
    public struct AccountShortUsage: Equatable, Sendable {
        public let account: AccountID
        /// Position among the provider's shown accounts, as in `accountIndices`.
        public let index: Int
        public let usedPercent: Double
    }

    /// The short-term (5-hour or daily) usage of every account, grouped by provider in display order and
    /// most used first. A provider whose fetched usage has no short window to show (a weekly-only plan, or
    /// the 5-hour limit switched off) is left out; one with no known limits yet gets an entry with no usages.
    public static func shortUsageByProvider(
        _ summaries: [ProviderUsageSummary]
    ) -> [(provider: ProviderID, usages: [AccountShortUsage])] {
        let indices = accountIndices(summaries)
        return ProviderID.allCases.compactMap { provider in
            let shown = summaries.filter { $0.provider == provider }
            guard !shown.isEmpty else { return nil }
            let usages = shown.compactMap { summary -> AccountShortUsage? in
                guard let window = summary.short else { return nil }
                return AccountShortUsage(
                    account: summary.account,
                    index: indices[summary.account] ?? 0,
                    usedPercent: window.usedPercent
                )
            }
            if usages.isEmpty, shown.contains(where: \.hasUsageData) { return nil }
            return (provider, usages.sorted { $0.usedPercent > $1.usedPercent })
        }
    }

    private static func isPrimaryAntigravityWindow(_ window: QuotaWindow) -> Bool {
        if window.modelName?.caseInsensitiveCompare("Gemini") == .orderedSame {
            return true
        }
        return window.id == "antigravity.gemini-5h" || window.id == "antigravity.gemini-weekly"
    }

    /// Usage percent the window would reach at reset if the current burn rate holds.
    public static func projectedPercent(for window: QuotaWindow, now: Date = Date()) -> Double? {
        guard let elapsed = window.elapsedFraction(at: now), elapsed >= minimumElapsedForProjection else {
            return nil
        }
        return window.usedPercent / elapsed
    }

    public static func paceLevel(for window: QuotaWindow, now: Date = Date()) -> PaceLevel {
        let projected = projectedPercent(for: window, now: now) ?? 0
        if window.usedPercent >= criticalUsedPercent || projected >= criticalProjectedPercent {
            return .critical
        }
        if window.usedPercent >= warningUsedPercent || projected >= warningProjectedPercent {
            return .warning
        }
        return .normal
    }}
