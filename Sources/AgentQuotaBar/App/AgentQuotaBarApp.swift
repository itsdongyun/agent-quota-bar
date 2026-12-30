import AppKit
import SwiftUI
import AgentQuotaCore

@main
struct AgentQuotaBarApp: App {
    @AppStorage("AgentQuotaBar.PopoverChartLayout") private var chartLayout: PopoverChartLayout = .byProvider
    @AppStorage("AgentQuotaBar.PopoverResetLayout") private var resetLayout: PopoverResetLayout = .providerColumns
    @AppStorage("AgentQuotaBar.MenuBarStyle") private var menuBarStyle: MenuBarStyle = .ringsWithPercent
    @State private var store: QuotaStore
    @State private var launchAtLogin: LaunchAtLoginManager
    @State private var accountLogin: AccountLoginCoordinator
    @State private var wakeObserver: SystemWakeObserver

    init() {
        // Claude used to keep a 429 cooldown here; backoff now lives in QuotaStore.
        UserDefaults.standard.removeObject(forKey: "AgentQuotaBar.RateLimitCooldown.claude.v1")
        let quotaStore = QuotaStore()
        _store = State(initialValue: quotaStore)
        _launchAtLogin = State(initialValue: LaunchAtLoginManager())
        _accountLogin = State(initialValue: AccountLoginCoordinator(store: quotaStore))
        _wakeObserver = State(initialValue: SystemWakeObserver { quotaStore.handleSystemWake() })
        quotaStore.start()
    }

    var body: some Scene {
        MenuBarExtra {
            UsagePopoverView(
                store: store,
                chartLayout: chartLayout,
                resetLayout: resetLayout
            )
            .background(MenuBarPopoverCentering())
        } label: {
            let rings = menuBarRings()
            MenuBarIconView(style: menuBarStyle, rings: rings.rings, accessibilityText: rings.accessibilityText)
        }
        .menuBarExtraStyle(.window)

        Window(L10n.string("settings.title"), id: "settings") {
            SettingsView(
                store: store,
                launchAtLogin: launchAtLogin,
                accountLogin: accountLogin,
                menuBarStyle: $menuBarStyle,
                chartLayout: $chartLayout,
                resetLayout: $resetLayout
            )
            .background(DesktopWindowPresence())
        }
        .windowResizability(.contentSize)
    }

    /// Each ring shows the provider's short-term (5-hour, or daily where that is the short window) usage.
    /// A provider without a short window has no ring; an empty ring means its limits are not known yet.
    /// With several accounts, each account gets an arc in its shade of the provider color, the most used
    /// underneath, and the number is the most used.
    private func menuBarRings() -> (rings: [MenuBarRing], accessibilityText: String) {
        var parts: [String] = []
        let now = Date()
        let rings = UsageSummaryMath.shortUsageByProvider(store.usageSummaries(now: now)).map { entry in
            if !entry.usages.isEmpty {
                let percents = entry.usages.map { "\(Int($0.usedPercent.rounded()))%" }
                parts.append("\(entry.provider.displayName) \(percents.joined(separator: ", "))")
            }
            return MenuBarRing(
                provider: entry.provider,
                arcs: entry.usages.map { MenuBarRing.Arc(fraction: $0.usedPercent / 100, accountIndex: $0.index) }
            )
        }
        let title = L10n.string("app.title")
        return (rings, parts.isEmpty ? title : "\(title): \(parts.joined(separator: ", "))")
    }
}
