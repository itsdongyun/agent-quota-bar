import SwiftUI
import AgentQuotaCore

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case popover
    case providers

    var id: String { rawValue }

    var title: String {
        L10n.string("settings.tab.\(rawValue)")
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .popover: return "macwindow"
        case .providers: return "square.stack.3d.up"
        }
    }
}

/// Tabbed settings window for app behavior, popover layout, and per-provider quota limits.
struct SettingsView: View {
    @Bindable var store: QuotaStore
    @Bindable var launchAtLogin: LaunchAtLoginManager
    var accountLogin: AccountLoginCoordinator
    @Binding var menuBarStyle: MenuBarStyle
    @Binding var chartLayout: PopoverChartLayout
    @Binding var resetLayout: PopoverResetLayout

    @State private var selectedTab: SettingsTab = .general
    @State private var selectedProvider: ProviderID = .claude
    @State private var pendingRemoval: ProviderAccount?
    @State private var accountDropTarget: AccountID?

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.none) {
            tabBar
            Divider()
            tabContent
        }
        .frame(width: DesignTokens.Layout.settingsWidth)
        .frame(minHeight: DesignTokens.Layout.settingsMinHeight)
        .task {
            launchAtLogin.refresh()
            await store.refreshConnectionStatuses()
        }
    }

    // MARK: - Top Tab Bar

    private var tabBar: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(SettingsTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: DesignTokens.Spacing.xxs) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: DesignTokens.Layout.settingsTabIconSize, weight: .medium))
                        Text(tab.title)
                            .font(.system(size: DesignTokens.Typography.captionSize, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundStyle(isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                    .frame(minWidth: DesignTokens.Layout.settingsTabMinWidth)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                            .fill(isSelected ? DesignTokens.Colors.settingsTabSelectedBackground : DesignTokens.Colors.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                            .stroke(
                                isSelected ? DesignTokens.Colors.settingsTabSelectedBorder : DesignTokens.Colors.clear,
                                lineWidth: DesignTokens.Stroke.hairline
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.sm)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .general:
            generalTab
        case .popover:
            popoverTab
        case .providers:
            providersTab
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                )) {
                    Label(L10n.string("settings.launch_at_login"), systemImage: "arrow.up.forward.app")
                }
                .toggleStyle(.switch)
                .disabled(!launchAtLogin.isSupportedInCurrentEnvironment)
            } header: {
                Text(L10n.string("settings.section.behavior"))
            }

            Section {
                Picker(selection: $menuBarStyle) {
                    ForEach(MenuBarStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                } label: {
                    Label(L10n.string("settings.menu_bar_style"), systemImage: "menubar.rectangle")
                }
                .pickerStyle(.menu)
            } header: {
                Text(L10n.string("settings.section.menu_bar"))
            }
        }
        .formStyle(.grouped)
        .font(.system(size: DesignTokens.Typography.bodySize))
    }

    // MARK: - Popover Tab

    private var popoverTab: some View {
        Form {
            Section {
                Picker(selection: $chartLayout) {
                    ForEach(PopoverChartLayout.allCases) { option in
                        Text(option.title).tag(option)
                    }
                } label: {
                    Label(L10n.string("settings.chart_layout"), systemImage: "chart.xyaxis.line")
                }
                .pickerStyle(.menu)
            } header: {
                Text(L10n.string("settings.section.charts"))
            }

            Section {
                Picker(selection: $resetLayout) {
                    ForEach(PopoverResetLayout.allCases) { option in
                        Text(option.title).tag(option)
                    }
                } label: {
                    Label(L10n.string("settings.reset_layout"), systemImage: "rectangle.3.group")
                }
                .pickerStyle(.menu)
            } header: {
                Text(L10n.string("settings.section.resets"))
            }
        }
        .formStyle(.grouped)
        .font(.system(size: DesignTokens.Typography.bodySize))
    }

    // MARK: - Providers Tab

    private var providersTab: some View {
        VStack(spacing: DesignTokens.Spacing.none) {
            providerSelectorHeader
            Divider()
            providerDetailForm(for: selectedProvider)
        }
    }

    private var providerSelectorHeader: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text(L10n.string("settings.section.providers"))
                    .font(.system(size: DesignTokens.Typography.sectionHeaderSize, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer()
                Button {
                    Task { await store.refreshConnectionStatuses(forceVerify: true) }
                } label: {
                    Label(L10n.string("action.recheck"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: DesignTokens.Typography.captionSize))
                }
                .buttonStyle(.borderless)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(ProviderID.allCases) { provider in
                    providerSelectorPill(provider)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
    }

    private func providerSelectorPill(_ provider: ProviderID) -> some View {
        let isSelected = selectedProvider == provider
        let prefs = store.settings.preferences(for: provider)
        let activeStatuses = store.settings.accounts(for: provider)
            .filter(\.isEnabled)
            .map { store.status(of: $0.id) }

        return Button {
            selectedProvider = provider
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                ProviderIconView(provider: provider, size: DesignTokens.Layout.iconMediumSize)
                Text(provider.displayName)
                    .font(.system(size: DesignTokens.Typography.bodySize, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Circle()
                    .fill(statusDotColor(statuses: activeStatuses, isEnabled: prefs.isEnabled))
                    .frame(
                        width: DesignTokens.Layout.settingsStatusDotSize,
                        height: DesignTokens.Layout.settingsStatusDotSize
                    )
            }
            .foregroundStyle(DesignTokens.Colors.textPrimary)
            .opacity(prefs.isEnabled ? 1.0 : DesignTokens.Opacity.disabledControl)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(isSelected ? DesignTokens.Colors.resetBadgeBackground(provider) : DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .stroke(
                        isSelected ? DesignTokens.Colors.resetBadgeBorder(provider) : DesignTokens.Colors.borderSubtle,
                        lineWidth: DesignTokens.Stroke.hairline
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        }
        .buttonStyle(.plain)
    }

    private func providerDetailForm(for provider: ProviderID) -> some View {
        let prefs = store.settings.preferences(for: provider)
        let modelWindows = discoveredModelWindows(for: provider)

        return Form {
            Section {
                Toggle(isOn: Binding(
                    get: { prefs.isEnabled },
                    set: { store.setProviderEnabled($0, for: provider) }
                )) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        ProviderIconView(provider: provider, size: DesignTokens.Layout.iconMediumSize)
                        Text(L10n.format("settings.provider.enabled", provider.displayName))
                    }
                }
                .toggleStyle(.switch)
            } header: {
                Text(L10n.string("settings.section.provider_connection"))
            }

            accountsSection(for: provider, isProviderEnabled: prefs.isEnabled)

            if prefs.isEnabled {
                Section {
                    Toggle(L10n.string("settings.limit.five_hour"), isOn: Binding(
                        get: { prefs.showFiveHour },
                        set: { value in store.updatePreferences({ $0.showFiveHour = value }, for: provider) }
                    ))
                    .toggleStyle(.switch)

                    Toggle(L10n.string("settings.limit.seven_day"), isOn: Binding(
                        get: { prefs.showSevenDay },
                        set: { value in store.updatePreferences({ $0.showSevenDay = value }, for: provider) }
                    ))
                    .toggleStyle(.switch)

                    if provider != .claude {
                        Toggle(L10n.string("settings.limit.model_specific"), isOn: Binding(
                            get: { prefs.showModelSpecific },
                            set: { value in store.updatePreferences({ $0.showModelSpecific = value }, for: provider) }
                        ))
                        .toggleStyle(.switch)
                    }
                } header: {
                    Text(L10n.string("settings.section.provider_limits"))
                }

                if prefs.showModelSpecific && !modelWindows.isEmpty {
                    Section {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading),
                            ],
                            alignment: .leading,
                            spacing: DesignTokens.Spacing.xs
                        ) {
                            ForEach(modelWindows) { window in
                                let cadenceEnabled = isParentCadenceEnabled(for: window, prefs: prefs)
                                Toggle(L10n.localizedWindowLabel(window), isOn: Binding(
                                    get: { !prefs.disabledWindowIDs.contains(window.id) },
                                    set: { enabled in
                                        store.updatePreferences({
                                            if enabled {
                                                $0.disabledWindowIDs.remove(window.id)
                                            } else {
                                                $0.disabledWindowIDs.insert(window.id)
                                            }
                                        }, for: provider)
                                    }
                                ))
                                .toggleStyle(.checkbox)
                                .font(.system(size: DesignTokens.Typography.captionSize))
                                .disabled(!cadenceEnabled)
                                .opacity(cadenceEnabled ? 1.0 : DesignTokens.Opacity.disabledControl)
                            }
                        }
                    } header: {
                        Text(L10n.string("settings.limit.models_discovered"))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .font(.system(size: DesignTokens.Typography.bodySize))
        .confirmationDialog(
            pendingRemoval.map { L10n.format("settings.account.remove_confirm_title", removalTitle($0)) } ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            presenting: pendingRemoval
        ) { account in
            Button(L10n.string("settings.account.remove"), role: .destructive) {
                accountLogin.remove(account)
                pendingRemoval = nil
            }
            Button(L10n.string("action.cancel"), role: .cancel) {
                pendingRemoval = nil
            }
        } message: { _ in
            Text(L10n.string("settings.account.remove_confirm_message"))
        }
    }

    /// Model-scoped windows reported by any of the provider's accounts, once each.
    private func discoveredModelWindows(for provider: ProviderID) -> [QuotaWindow] {
        var seen = Set<String>()
        return store.settings.accounts(for: provider)
            .flatMap { store.snapshots[$0.id]?.windows ?? [] }
            .filter { $0.category == .modelSpecific && seen.insert($0.id).inserted }
    }

    private func isParentCadenceEnabled(for window: QuotaWindow, prefs: ProviderLimitPreferences) -> Bool {
        guard window.provider == .antigravity else { return true }
        switch window.cadence {
        case .fiveHour: return prefs.showFiveHour
        case .sevenDay: return prefs.showSevenDay
        case .other: return true
        }
    }

    /// Green only when every monitored account is connected.
    private func statusDotColor(statuses: [ProviderConnectionStatus], isEnabled: Bool) -> Color {
        guard isEnabled, !statuses.isEmpty else {
            return DesignTokens.Colors.statusNeutral
        }
        return statuses.allSatisfy(\.isHealthy)
            ? DesignTokens.Colors.statusHealthy
            : DesignTokens.Colors.statusWarning
    }

    // MARK: - Accounts

    private func accountsSection(for provider: ProviderID, isProviderEnabled: Bool) -> some View {
        let accounts = store.settings.accounts(for: provider)
        return Section {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                accountRow(account, position: index + 1, isProviderEnabled: isProviderEnabled, isReorderable: accounts.count > 1)
            }
            addAccountRow(for: provider)
        } header: {
            Text(L10n.string("settings.section.accounts"))
        } footer: {
            Text(L10n.string("settings.accounts.footer"))
                .font(.system(size: DesignTokens.Typography.captionSize))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
    }

    private func accountRow(
        _ account: ProviderAccount,
        position: Int,
        isProviderEnabled: Bool,
        isReorderable: Bool
    ) -> some View {
        let status = store.status(of: account.id)
        let isActive = isProviderEnabled && account.isEnabled
        let needsSignIn = account.credentialSource == .appManaged && (status == .loginRequired || status == .sessionExpired)
        let signingIn = accountLogin.isInProgress && accountLogin.target == account.id

        return HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            if isReorderable {
                reorderHandle(for: account, title: L10n.accountTitle(account, position: position))
            }

            Circle()
                .fill(statusDotColor(statuses: [status], isEnabled: isActive))
                .frame(width: DesignTokens.Layout.settingsStatusDotSize, height: DesignTokens.Layout.settingsStatusDotSize)
                .padding(.top, DesignTokens.Spacing.xs)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxxs) {
                TextField(
                    L10n.string("settings.account.nickname_placeholder"),
                    text: Binding(
                        get: { account.nickname ?? "" },
                        set: { store.setNickname($0, for: account.id) }
                    ),
                    prompt: Text(L10n.accountTitle(account, position: position))
                )
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.system(size: DesignTokens.Typography.bodySize, weight: .medium))

                Text(accountDetail(account, status: status, isActive: isActive))
                    .font(.system(size: DesignTokens.Typography.captionSize))
                    .foregroundStyle(
                        isActive && !status.isHealthy && status != .unknown
                            ? DesignTokens.Colors.statusWarning
                            : DesignTokens.Colors.textSecondary
                    )
                    .lineLimit(2)
                    .truncationMode(.middle)

                if store.isDuplicate(account.id) {
                    Label(L10n.string("settings.account.duplicate"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: DesignTokens.Typography.captionSize))
                        .foregroundStyle(DesignTokens.Colors.statusWarning)
                }
            }

            Spacer(minLength: DesignTokens.Spacing.xs)

            if needsSignIn && !signingIn {
                Button(L10n.string("settings.account.sign_in_again")) {
                    accountLogin.signIn(provider: account.provider, existing: account.id)
                }
                .controlSize(.small)
                .disabled(accountLogin.isInProgress)
            }

            Toggle("", isOn: Binding(
                get: { account.isEnabled },
                set: { store.setAccountEnabled($0, for: account.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!isProviderEnabled)

            if account.credentialSource == .appManaged {
                Menu {
                    Button(L10n.string("settings.account.sign_in_again")) {
                        accountLogin.signIn(provider: account.provider, existing: account.id)
                    }
                    .disabled(accountLogin.isInProgress)
                    Divider()
                    Button(L10n.string("settings.account.remove"), role: .destructive) {
                        pendingRemoval = account
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: DesignTokens.Layout.iconMediumSize))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.string("action.more"))
            }
        }
        .opacity(isActive ? 1.0 : DesignTokens.Opacity.disabledControl)
        .help(account.credentialSource == .systemCLI ? L10n.string("settings.account.system_cli_hint") : "")
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .fill(accountDropTarget == account.id ? DesignTokens.Colors.dropTargetBackground : DesignTokens.Colors.clear)
                .padding(-DesignTokens.Spacing.xxs)
        }
        .dropDestination(for: String.self) { items, _ in
            accountDropTarget = nil
            guard isReorderable,
                  let moved = items.first.flatMap(AccountID.init(rawValue:)),
                  moved.provider == account.provider
            else {
                return false
            }
            store.moveAccount(moved, onto: account.id)
            return true
        } isTargeted: { targeted in
            if targeted {
                accountDropTarget = account.id
            } else if accountDropTarget == account.id {
                accountDropTarget = nil
            }
        }
    }

    /// Drag it onto another account of the provider to take that account's place in the order.
    private func reorderHandle(for account: ProviderAccount, title: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: DesignTokens.Layout.iconSmallSize))
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .padding(.top, DesignTokens.Spacing.xxs)
            .contentShape(Rectangle())
            .draggable(account.id.rawValue) {
                Text(title)
                    .font(.system(size: DesignTokens.Typography.bodySize, weight: .medium))
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.vertical, DesignTokens.Spacing.xxs)
            }
            .help(L10n.string("settings.account.reorder_hint"))
            .accessibilityLabel(L10n.string("settings.account.reorder_hint"))
    }

    /// Email under a nickname, then the connection status.
    private func accountDetail(_ account: ProviderAccount, status: ProviderConnectionStatus, isActive: Bool) -> String {
        var parts: [String] = []
        if let email = account.email, !email.isEmpty, account.displayLabel != email {
            parts.append(email)
        }
        parts.append(isActive ? L10n.statusText(status, account: account.id) : L10n.string("settings.provider.disabled"))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func addAccountRow(for provider: ProviderID) -> some View {
        if accountLogin.isInProgress(for: provider) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView().controlSize(.small)
                Text(L10n.string(accountLogin.phase == .exchanging ? "settings.account.exchanging" : "settings.account.waiting"))
                    .font(.system(size: DesignTokens.Typography.captionSize))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer()
                if accountLogin.canReopenBrowser {
                    Button(L10n.string("settings.account.reopen_browser")) {
                        accountLogin.reopenBrowser()
                    }
                }
                Button(L10n.string("action.cancel")) {
                    accountLogin.cancel()
                }
            }
        } else {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if let failure = accountLogin.failure(for: provider) {
                    Text(failureText(failure, provider: provider))
                        .font(.system(size: DesignTokens.Typography.captionSize))
                        .foregroundStyle(DesignTokens.Colors.statusWarning)
                }
                Spacer()
                Button {
                    accountLogin.signIn(provider: provider)
                } label: {
                    Label(L10n.string("settings.account.add"), systemImage: "person.crop.circle.badge.plus")
                }
                .disabled(accountLogin.isInProgress)
            }
        }
    }

    private func removalTitle(_ account: ProviderAccount) -> String {
        let accounts = store.settings.accounts(for: account.provider)
        let position = (accounts.firstIndex { $0.id == account.id } ?? 0) + 1
        return L10n.accountTitle(account, position: position)
    }

    private func failureText(_ failure: AccountLoginCoordinator.Failure, provider: ProviderID) -> String {
        switch failure {
        case .portUnavailable:
            let ports = ClaudeOAuthClient.Config.callbackPorts.map(String.init).joined(separator: "/")
            return L10n.format("settings.account.error.port", ports)
        case .timedOut: return L10n.string("settings.account.error.timeout")
        case .denied: return L10n.string("settings.account.error.denied")
        case .failed: return L10n.string("settings.account.error.failed")
        case .notInstalled: return L10n.format("settings.account.error.not_installed", provider.displayName)
        case .duplicate: return L10n.string("settings.account.error.duplicate")
        }
    }
}
