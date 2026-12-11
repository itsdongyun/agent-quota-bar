import AppKit
import AgentQuotaCore
import Observation

/// Signs accounts in and removes them, for every provider. One sign-in runs at a time.
///
/// - Claude: the app's own OAuth flow (system browser → localhost callback → code exchange), saved to the
///   account's own file (`FileClaudeCredentialStore`). The Claude Code CLI's tokens are never read or rotated.
/// - Codex / Antigravity: the CLI's own `login`, run with the CLI pointed at a folder only this app uses
///   (`CLIAccountLogin`), so the CLI the user codes with keeps its login.
///
/// Removing an account deletes only the app's copy of the login. It never runs a CLI's `logout`: a
/// server-side revoke there could also sign the user's own CLI out of the same account.
@MainActor
@Observable
final class AccountLoginCoordinator {
    enum Failure: Equatable {
        case portUnavailable
        case timedOut
        case denied
        case failed
        case notInstalled
        case duplicate
    }

    enum Phase: Equatable {
        case idle
        case waitingForBrowser
        case exchanging
        case failed(Failure)
    }

    private(set) var phase: Phase = .idle
    /// The account being signed in, or whose sign-in last failed.
    private(set) var target: AccountID?

    private static let loginTimeout: Duration = .seconds(5 * 60)
    /// A CLI run that started before an account was removed can write its login folder again (`agy`
    /// refreshes its token in place). Deleting once more after the longest run removes that copy.
    private static let removalSweepDelay: Duration = .seconds(45)

    private let store: QuotaStore
    private let client: ClaudeOAuthClient
    private let cliLogin: CLIAccountLogin
    private let storage: ManagedAccountStorage
    /// Whether `target` was created by this sign-in, so it is cleaned up if the sign-in does not finish.
    private var targetIsNew = false
    private var server: OAuthCallbackServer?
    private var pkce: PKCECodes?
    private var redirectURI: String?
    private var authorizeURL: URL?
    private var timeoutTask: Task<Void, Never>?
    private var cliLoginTask: Task<Void, Never>?

    init(
        store: QuotaStore,
        client: ClaudeOAuthClient = ClaudeOAuthClient(),
        cliLogin: CLIAccountLogin = CLIAccountLogin(),
        storage: ManagedAccountStorage = .standard
    ) {
        self.store = store
        self.client = client
        self.cliLogin = cliLogin
        self.storage = storage
    }

    var isInProgress: Bool {
        phase == .waitingForBrowser || phase == .exchanging
    }

    func isInProgress(for provider: ProviderID) -> Bool {
        isInProgress && target?.provider == provider
    }

    /// The failure of the provider's last sign-in, if it is still shown.
    func failure(for provider: ProviderID) -> Failure? {
        guard case let .failed(failure) = phase, target?.provider == provider else { return nil }
        return failure
    }

    /// Whether the browser can be opened again: only the app's own Claude flow knows the sign-in URL.
    var canReopenBrowser: Bool {
        phase == .waitingForBrowser && authorizeURL != nil
    }

    /// Signs `existing` in again, or adds a new account of `provider` when `existing` is `nil`.
    func signIn(provider: ProviderID, existing: AccountID? = nil) {
        // The CLI login on this Mac is the user's own; the app never signs it in or out.
        if let existing, ProviderAccount(id: existing).credentialSource == .systemCLI { return }
        cancel()
        let account = existing ?? .newAccount(provider)
        target = account
        targetIsNew = existing == nil
        phase = .waitingForBrowser
        if provider == .claude {
            startClaudeSignIn(account)
        } else {
            startCLISignIn(account)
        }
    }

    func reopenBrowser() {
        guard phase == .waitingForBrowser, let authorizeURL else { return }
        NSWorkspace.shared.open(authorizeURL)
    }

    func cancel() {
        let wasInProgress = isInProgress
        stopListening()
        cliLoginTask?.cancel()
        cliLoginTask = nil
        pkce = nil
        redirectURI = nil
        authorizeURL = nil
        if wasInProgress, let target {
            discardUnfinished(target)
        }
        phase = .idle
        target = nil
    }

    /// Deletes the app's copy of the account's login and forgets the account. The CLI login on this Mac
    /// (`systemCLI`) is the user's own and is never removed; it can only be switched off.
    func remove(_ account: ProviderAccount) {
        guard account.credentialSource == .appManaged else { return }
        if target == account.id {
            cancel()
        }
        deleteLogin(account.id)
        store.removeAccount(account.id)
        AppLogger.app.info("\(account.id.logName, privacy: .public) account removed")

        if account.provider != .claude {
            let storage = storage
            let accountID = account.id
            Task {
                try? await Task.sleep(for: Self.removalSweepDelay)
                // Added again meanwhile under the same key is impossible: keys are random per sign-in.
                storage.removeHome(for: accountID)
            }
        }
    }

    // MARK: - Claude

    private func startClaudeSignIn(_ account: AccountID) {
        let pkce = PKCECodes()
        let server = OAuthCallbackServer(pages: OAuthCallbackServer.Pages(
            successHTML: Self.callbackPage(L10n.string("oauth.callback.success")),
            failureHTML: Self.callbackPage(L10n.string("oauth.callback.failure"))
        ))
        self.pkce = pkce
        self.server = server

        Task { [weak self] in
            let port = await server.start(ports: ClaudeOAuthClient.Config.callbackPorts) { [weak self] query in
                Task { @MainActor in self?.handleClaudeCallback(query, account: account) }
            }
            guard let self, self.server === server else { return } // cancelled meanwhile
            guard let port else {
                self.fail(.portUnavailable)
                return
            }
            let redirectURI = ClaudeOAuthClient.Config.redirectURI(port: port)
            let url = ClaudeOAuthClient.authorizeURL(pkce: pkce, redirectURI: redirectURI)
            self.redirectURI = redirectURI
            self.authorizeURL = url
            NSWorkspace.shared.open(url)
            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: Self.loginTimeout)
                guard !Task.isCancelled, let self, self.phase == .waitingForBrowser else { return }
                self.fail(.timedOut)
            }
        }
    }

    private func handleClaudeCallback(_ query: [String: String], account: AccountID) {
        guard phase == .waitingForBrowser, target == account, let pkce, let redirectURI else { return }
        stopListening()
        guard query["state"] == pkce.state else {
            AppLogger.app.error("Claude sign-in callback state mismatch; ignoring it")
            fail(.failed)
            return
        }
        if query["error"] != nil {
            fail(.denied)
            return
        }
        guard let code = query["code"], !code.isEmpty else {
            fail(.failed)
            return
        }

        phase = .exchanging
        Task { [weak self] in
            guard let self else { return }
            do {
                let tokens = try await self.client.exchangeCode(
                    code: code,
                    state: pkce.state,
                    codeVerifier: pkce.codeVerifier,
                    redirectURI: redirectURI
                )
                guard let refreshToken = tokens.refreshToken else {
                    AppLogger.app.error("Claude sign-in response carried no refresh token")
                    // Cancelled meanwhile: the failure belongs to a sign-in that is no longer shown.
                    guard self.target == account, self.phase == .exchanging else { return }
                    self.fail(.failed)
                    return
                }
                let email = (try? await self.client.fetchEmail(accessToken: tokens.accessToken)) ?? nil
                guard self.target == account, self.phase == .exchanging else { return } // cancelled meanwhile
                if self.targetIsNew, self.isAlreadyAdded(email, besides: account) {
                    self.fail(.duplicate)
                    return
                }
                try FileClaudeCredentialStore.forAccount(account.key).save(ClaudeCredentials(
                    refreshToken: refreshToken,
                    accessToken: tokens.accessToken,
                    expiresAt: tokens.expiresAt,
                    email: email
                ))
                self.pkce = nil
                self.finish(account, email: email)
            } catch {
                AppLogger.app.error("Claude sign-in failed: \(String(describing: error), privacy: .public)")
                // Cancelled meanwhile (maybe another sign-in started): do not fail or discard that one.
                guard self.target == account, self.phase == .exchanging else { return }
                self.fail(.failed)
            }
        }
    }

    // MARK: - Codex / Antigravity

    private func startCLISignIn(_ account: AccountID) {
        let cliLogin = cliLogin
        cliLoginTask = Task { [weak self] in
            do {
                let email = try await cliLogin.signIn(account)
                guard let self, self.target == account, !Task.isCancelled else { return }
                if self.targetIsNew, self.isAlreadyAdded(email, besides: account) {
                    self.fail(.duplicate)
                    return
                }
                self.cliLoginTask = nil
                self.finish(account, email: email)
            } catch is CancellationError {
                // `cancel()` already cleaned up.
            } catch {
                guard let self, self.target == account else { return }
                AppLogger.app.error(
                    "\(account.provider.rawValue, privacy: .public) CLI sign-in failed: \(String(describing: error), privacy: .public)"
                )
                self.cliLoginTask = nil
                switch error {
                case QuotaProviderError.notInstalled: self.fail(.notInstalled)
                case SubprocessError.timedOut: self.fail(.timedOut)
                default: self.fail(.failed)
                }
            }
        }
    }

    // MARK: - Private

    private func finish(_ account: AccountID, email: String?) {
        phase = .idle
        target = nil
        targetIsNew = false
        store.accountDidSignIn(account, email: email)
        AppLogger.app.info("\(account.logName, privacy: .public) sign-in succeeded")
    }

    /// Only a new account is refused; signing an existing one in again to another person is allowed and
    /// shown as a duplicate in Settings instead.
    private func isAlreadyAdded(_ email: String?, besides account: AccountID) -> Bool {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty else {
            return false
        }
        return store.settings.accounts(for: account.provider).contains {
            $0.id != account && $0.normalizedEmail == email
        }
    }

    private func fail(_ failure: Failure) {
        stopListening()
        if let target {
            discardUnfinished(target)
        }
        phase = .failed(failure)
    }

    /// A new account whose sign-in did not finish leaves nothing behind. An existing account keeps
    /// whatever login it had.
    private func discardUnfinished(_ account: AccountID) {
        guard targetIsNew else { return }
        targetIsNew = false
        deleteLogin(account)
    }

    private func deleteLogin(_ account: AccountID) {
        if account.provider == .claude {
            FileClaudeCredentialStore.forAccount(account.key).delete()
        } else if !account.isPrimary {
            storage.removeHome(for: account)
        }
    }

    private func stopListening() {
        timeoutTask?.cancel()
        timeoutTask = nil
        server?.stop()
        server = nil
    }

    private static func callbackPage(_ message: String) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Agent Quota Bar</title></head>
        <body><p>\(message)</p></body></html>
        """
    }
}
