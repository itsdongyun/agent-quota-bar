import SwiftUI
import AgentQuotaCore

enum PopoverResetLayout: String, CaseIterable, Identifiable {
    case providerColumns
    case periodLists

    var id: String { rawValue }

    var title: String {
        L10n.string("settings.reset_layout.\(rawValue)")
    }
}

/// One provider in the reset list. Its accounts are shown as one: each window by the account whose reset
/// comes soonest. With several accounts, hovering shows each account's own reset.
private struct ProviderResetRow: Identifiable {
    let provider: ProviderID
    let accounts: [ProviderUsageSummary]

    var id: ProviderID { provider }
    var hasSeveralAccounts: Bool { accounts.count > 1 }

    var hasLimits: Bool {
        accounts.contains { $0.short != nil || $0.weekly != nil }
    }

    /// The window that resets first among the accounts; one without a known reset time comes last.
    func window(for slot: UsageSlot) -> QuotaWindow? {
        accounts.compactMap { $0.window(for: slot) }
            .min { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
    }
}

/// A reset cell of a provider with several accounts, which shows their resets when hovered.
private struct ResetCellKey: Hashable {
    let provider: ProviderID
    let slot: UsageSlot
}

private struct ResetCellBoundsKey: PreferenceKey {
    static let defaultValue: [ResetCellKey: Anchor<CGRect>] = [:]

    static func reduce(value: inout [ResetCellKey: Anchor<CGRect>], nextValue: () -> [ResetCellKey: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Displays the local reset time for each tracked limit, one row per provider.
struct UsageResetView: View {
    let summaries: [ProviderUsageSummary]
    /// Set only for providers with several accounts shown.
    let accountTitles: [AccountID: String]
    let accountColors: [AccountID: Color]
    let statuses: [AccountID: ProviderConnectionStatus]
    let loadingAccounts: Set<AccountID>
    let layout: PopoverResetLayout
    let now: Date
    @State private var hoveredCell: ResetCellKey?

    private var rows: [ProviderResetRow] {
        ProviderID.allCases.compactMap { provider in
            let accounts = summaries.filter { $0.provider == provider }
            return accounts.isEmpty ? nil : ProviderResetRow(provider: provider, accounts: accounts)
        }
    }

    var body: some View {
        Group {
            switch layout {
            case .providerColumns:
                HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                    ForEach(rows) { providerCard($0) }
                }
                .fixedSize(horizontal: false, vertical: true)
            case .periodLists:
                periodLists
            }
        }
        .overlayPreferenceValue(ResetCellBoundsKey.self) { anchors in
            GeometryReader { proxy in
                if let hoveredCell,
                   let anchor = anchors[hoveredCell],
                   let row = rows.first(where: { $0.provider == hoveredCell.provider })
                {
                    hoverCard(row, slot: hoveredCell.slot, cell: proxy[anchor], in: proxy.size)
                }
            }
            .allowsHitTesting(false)
        }
        // Closing the popover while a cell is hovered sends no hover-exit, so the card would still be up
        // the next time it opens.
        .onDisappear { hoveredCell = nil }
    }

    // MARK: - Account hover card

    /// Marks a reset cell of a provider with several accounts so hovering it shows their resets.
    @ViewBuilder
    private func hoverTarget(_ content: some View, row: ProviderResetRow, slot: UsageSlot) -> some View {
        if row.hasSeveralAccounts && row.hasLimits {
            let key = ResetCellKey(provider: row.provider, slot: slot)
            content
                .anchorPreference(key: ResetCellBoundsKey.self, value: .bounds) { [key: $0] }
                .onHover { inside in
                    if inside {
                        hoveredCell = key
                    } else if hoveredCell == key {
                        hoveredCell = nil
                    }
                }
        } else {
            content
                .help(row.window(for: slot).map { L10n.resetInText(until: $0.resetsAt, now: now) } ?? "")
        }
    }

    /// The card beside a hovered cell: below it in the upper half of the list, above it in the lower half,
    /// and lined up with whichever side of the cell keeps it inside the list.
    private func hoverCard(_ row: ProviderResetRow, slot: UsageSlot, cell: CGRect, in size: CGSize) -> some View {
        let below = cell.midY < size.height / 2
        let leading = cell.midX < size.width / 2
        let gap = DesignTokens.Spacing.xxs
        return accountsCard(row, slot: slot)
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: below ? (leading ? .topLeading : .topTrailing) : (leading ? .bottomLeading : .bottomTrailing)
            )
            .offset(
                x: leading ? cell.minX : cell.maxX - size.width,
                y: below ? cell.maxY + gap : cell.minY - gap - size.height
            )
    }

    /// Each account's own reset, or what keeps it from one, by its color on the charts.
    private func accountsCard(_ row: ProviderResetRow, slot: UsageSlot) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            ForEach(row.accounts) { summary in
                let problem = problem(of: summary.account)
                let value = summary.window(for: slot).map { L10n.resetClockText(until: $0.resetsAt, now: now) }
                    ?? problem.map { L10n.statusText($0, account: summary.account, now: now) }
                    ?? L10n.string("popover.no_value")
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Circle()
                        .fill(accountColors[summary.account] ?? DesignTokens.Colors.provider(summary.provider))
                        .frame(width: DesignTokens.Layout.hoverCardDotSize, height: DesignTokens.Layout.hoverCardDotSize)
                    Text(accountTitles[summary.account] ?? summary.provider.displayName)
                        .font(.system(size: DesignTokens.Typography.captionSize, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Spacer(minLength: DesignTokens.Spacing.md)
                    Text(value)
                        .font(.system(size: DesignTokens.Typography.captionSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(
                            summary.window(for: slot) == nil && problem != nil
                                ? DesignTokens.Colors.statusWarning
                                : DesignTokens.Colors.textPrimary
                        )
                }
                .lineLimit(1)
            }
        }
        .padding(DesignTokens.Spacing.sm)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                .fill(DesignTokens.Colors.hoverCardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                .stroke(DesignTokens.Colors.borderSubtle, lineWidth: DesignTokens.Stroke.hairline)
        )
        .shadow(color: DesignTokens.Colors.shadowColor, radius: DesignTokens.Shadow.cardRadius, y: DesignTokens.Shadow.cardYOffset)
    }

    private func providerCard(_ row: ProviderResetRow) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            providerLabel(row)
            if row.hasLimits {
                ForEach(UsageSlot.allCases) { slot in
                    providerPeriod(row, slot: slot)
                }
            } else {
                emptyState(row)
            }
        }
        .padding(DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DesignTokens.Colors.cardBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(DesignTokens.Colors.provider(row.provider))
                .frame(height: DesignTokens.Stroke.resetCardAccentWidth)
        }
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
    }

    private func providerPeriod(_ row: ProviderResetRow, slot: UsageSlot) -> some View {
        let window = row.window(for: slot)
        let time = L10n.resetClock(until: window?.resetsAt, now: now)
        let cell = VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            Divider()
            HStack(spacing: DesignTokens.Spacing.xxs) {
                if window != nil {
                    periodMarker(slot, color: DesignTokens.Colors.provider(row.provider))
                }
                periodTitle(limitTitle(slot, window: window))
            }
            resetMoment(time, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        return hoverTarget(cell, row: row, slot: slot)
    }

    private var periodLists: some View {
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.xs, verticalSpacing: DesignTokens.Spacing.xs) {
            GridRow {
                ForEach(UsageSlot.allCases) { slot in
                    HStack(spacing: DesignTokens.Spacing.xxs) {
                        periodMarker(slot, color: DesignTokens.Colors.legendMarker)
                        periodTitle(columnTitle(slot))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.top, .horizontal], DesignTokens.Spacing.sm)
                }
            }
            ForEach(rows) { row in
                GridRow(alignment: .top) {
                    ForEach(UsageSlot.allCases) { slot in
                        periodListEntry(row, slot: slot)
                    }
                }
            }
        }
        .padding(.bottom, DesignTokens.Spacing.sm)
        .background {
            HStack(spacing: DesignTokens.Spacing.xs) {
                ForEach(UsageSlot.allCases) { _ in
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .fill(DesignTokens.Colors.cardBackground)
                }
            }
        }
    }

    private func periodListEntry(_ row: ProviderResetRow, slot: UsageSlot) -> some View {
        let cell = VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Divider()
            HStack(spacing: DesignTokens.Spacing.xxs) {
                providerLabel(row)
                Spacer(minLength: 0)
                if row.hasLimits {
                    let time = L10n.resetClock(until: row.window(for: slot)?.resetsAt, now: now)
                    resetMoment(time, alignment: .trailing, compact: true)
                        .frame(width: DesignTokens.Layout.resetListTimeWidth, alignment: .trailing)
                } else {
                    emptyState(row)
                        .frame(maxWidth: DesignTokens.Layout.resetListTimeWidth, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .contentShape(Rectangle())
        return hoverTarget(cell, row: row, slot: slot)
    }

    /// The provider's icon and name, with a spinner while any of its accounts loads and a warning when
    /// any of them has a problem.
    private func providerLabel(_ row: ProviderResetRow) -> some View {
        let provider = row.provider
        let problems = row.accounts.compactMap { summary in
            problem(of: summary.account).map { (summary.account, $0) }
        }
        return HStack(spacing: DesignTokens.Spacing.xxs) {
            ProviderIconView(provider: provider, size: DesignTokens.Layout.resetProviderIconSize)
            Text(provider.displayName)
                .font(.system(size: DesignTokens.Typography.captionSize, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)

            if row.hasLimits {
                if row.accounts.contains(where: { loadingAccounts.contains($0.account) }) {
                    ProgressView().controlSize(.mini)
                } else if !problems.isEmpty {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: DesignTokens.Layout.iconSmallSize))
                        .foregroundStyle(DesignTokens.Colors.statusWarning)
                        .help(problems.map { account, status in
                            let text = L10n.statusText(status, account: account, now: now)
                            guard row.hasSeveralAccounts else { return text }
                            let name = accountTitles[account] ?? provider.displayName
                            return L10n.format("popover.account_reset_line", name, text)
                        }.joined(separator: "\n"))
                }
            }
        }
    }

    /// The account's status when it keeps the account from being read; `nil` when fine or not yet known.
    private func problem(of account: AccountID) -> ProviderConnectionStatus? {
        let status = statuses[account] ?? .unknown
        return status.isHealthy || status == .unknown ? nil : status
    }

    @ViewBuilder
    private func emptyState(_ row: ProviderResetRow) -> some View {
        let problem = row.accounts.lazy.compactMap { summary in
            self.problem(of: summary.account).map { (summary.account, $0) }
        }.first
        if row.accounts.contains(where: { loadingAccounts.contains($0.account) }) {
            ProgressView().controlSize(.small)
        } else if let (account, status) = problem {
            Text(L10n.statusText(status, account: account, now: now))
                .font(.system(size: DesignTokens.Typography.captionSize))
                .foregroundStyle(DesignTokens.Colors.statusWarning)
                .lineLimit(2)
                .help(L10n.statusText(status, account: account, now: now))
        } else {
            Text(L10n.string("popover.no_visible_limits_short"))
                .font(.system(size: DesignTokens.Typography.captionSize))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
    }

    private func resetMoment(
        _ reset: (day: String?, time: String),
        alignment: HorizontalAlignment,
        compact: Bool = false
    ) -> some View {
        let clockSize = compact ? DesignTokens.Typography.captionSize : DesignTokens.Typography.resetTimeSize
        return VStack(alignment: alignment, spacing: DesignTokens.Spacing.xxxs) {
            // Reserve the day line even without a day so every row keeps the same height.
            Text(reset.day ?? " ")
                .font(.system(size: DesignTokens.Typography.microSize))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .multilineTextAlignment(alignment == .leading ? .leading : .trailing)
                .opacity(reset.day == nil ? 0 : 1)
                .accessibilityHidden(reset.day == nil)
            Text(reset.time)
                .font(.system(size: clockSize, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func periodTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: DesignTokens.Typography.captionSize, weight: .semibold))
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }

    private func periodMarker(_ slot: UsageSlot, color: Color) -> some View {
        Group {
            switch slot {
            case .short:
                Circle().strokeBorder(color, lineWidth: DesignTokens.Stroke.legendRingWidth)
            case .weekly:
                Circle().fill(color)
            }
        }
        .frame(width: DesignTokens.Layout.resetMarkerSize, height: DesignTokens.Layout.resetMarkerSize)
        .accessibilityHidden(true)
    }

    private func limitTitle(_ slot: UsageSlot, window: QuotaWindow?) -> String {
        if slot == .weekly { return L10n.string("popover.limit.weekly") }
        guard let window, window.cadence != .fiveHour else {
            return L10n.string("popover.limit.five_hour")
        }
        let isDaily = window.windowDurationSeconds == QuotaCadence.other.durationSeconds
        return L10n.string(isDaily ? "popover.limit.daily" : "popover.limit.short")
    }

    private func columnTitle(_ slot: UsageSlot) -> String {
        let windows = summaries.compactMap { $0.window(for: slot) }
        let first = limitTitle(slot, window: windows.first)
        if windows.allSatisfy({ limitTitle(slot, window: $0) == first }) {
            return first
        }
        if windows.allSatisfy({ $0.cadence == .fiveHour || $0.windowDurationSeconds == QuotaCadence.other.durationSeconds }) {
            return L10n.string("popover.limit.five_hour_and_daily")
        }
        return L10n.string("popover.limit.short")
    }
}
