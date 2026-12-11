import Foundation

/// Signs an app-managed Codex or Antigravity account in by running the CLI's own login with the CLI
/// pointed at the account's folder (`CODEX_HOME` / `HOME`). The CLI opens the browser and waits for its
/// localhost callback; the tokens land in that folder only, never in the user's own CLI login.
public struct CLIAccountLogin: Sendable {
    public static let loginTimeout: TimeInterval = 5 * 60

    private let subprocess: SubprocessRunning
    private let environment: [String: String]
    private let storage: ManagedAccountStorage

    public init(
        subprocess: SubprocessRunning = SystemSubprocessRunner.shared,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        storage: ManagedAccountStorage = .standard
    ) {
        self.subprocess = subprocess
        self.environment = environment
        self.storage = storage
    }

    public static func binaryName(for provider: ProviderID) -> String? {
        switch provider {
        case .claude: return nil
        case .codex: return "codex"
        case .antigravity: return "agy"
        }
    }

    /// Runs the login and returns the signed-in email when the CLI reports one. Cancelling the task stops
    /// the CLI. Throws `notInstalled` without the CLI, `SubprocessError.timedOut` when the browser step is
    /// never finished, and `loginRequired` when the CLI exits without a login.
    public func signIn(_ account: AccountID) async throws -> String? {
        precondition(!account.isPrimary && account.provider != .claude, "Only app-managed CLI accounts sign in here")
        guard let name = Self.binaryName(for: account.provider),
              let binary = subprocess.resolveBinary(name, environment: environment)
        else {
            throw QuotaProviderError.notInstalled
        }
        let home = try storage.prepareHome(for: account)

        let output = try await subprocess.run(
            binary: binary,
            arguments: ["login"],
            environment: childEnvironment(for: account, home: home),
            currentDirectoryURL: home,
            timeout: Self.loginTimeout
        )
        guard output.exitCode == 0 else {
            AppLogger.provider.warning(
                "\(account.provider.rawValue, privacy: .public) CLI login exited with \(output.exitCode, privacy: .public)"
            )
            throw QuotaProviderError.loginRequired
        }
        return try await signedInEmail(account, binary: binary, home: home)
    }

    private func signedInEmail(_ account: AccountID, binary: String, home: URL) async throws -> String? {
        switch account.provider {
        case .claude:
            return nil
        case .codex:
            let authURL = CodexAuthFile.url(in: home)
            guard CodexAuthFile.readCredentials(at: authURL) != nil else {
                throw QuotaProviderError.loginRequired
            }
            return CodexAuthFile.readEmail(at: authURL)
        case .antigravity:
            let status = try await subprocess.run(
                binary: binary,
                arguments: ["login", "--status"],
                environment: childEnvironment(for: account, home: home),
                currentDirectoryURL: home,
                timeout: 30
            )
            guard status.exitCode == 0 else {
                throw QuotaProviderError.loginRequired
            }
            return Self.parseAntigravityStatusEmail(status.stdoutString + "\n" + status.stderrString)
        }
    }

    /// `agy login --status` prints "Signed in as <email> (Google OAuth)."
    static func parseAntigravityStatusEmail(_ text: String) -> String? {
        guard let range = text.range(of: "Signed in as ") else { return nil }
        let rest = text[range.upperBound...]
        let email = rest.prefix { !$0.isWhitespace && $0 != "(" }
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,"))
        return email.contains("@") ? email : nil
    }

    private func childEnvironment(for account: AccountID, home: URL) -> [String: String] {
        switch account.provider {
        case .claude:
            return SystemSubprocessRunner.augmentedEnvironment(environment)
        case .codex:
            var env = SystemSubprocessRunner.augmentedEnvironment(environment)
            env["CODEX_HOME"] = home.path
            return env
        case .antigravity:
            // The same environment the usage fetch uses, so the login lands where the fetch reads it.
            return AntigravityQuotaProvider.childEnvironment(environment, managedHome: home)
        }
    }
}

/// Builds the provider adapter of one account.
public enum QuotaProviderFactory {
    public static func make(_ account: AccountID, storage: ManagedAccountStorage = .standard) -> any QuotaProvider {
        switch account.provider {
        case .claude:
            return ClaudeQuotaProvider(credentialStore: KeychainClaudeCredentialStore.forAccount(account.key))
        case .codex:
            return account.isPrimary
                ? CodexQuotaProvider()
                : CodexQuotaProvider(managedHome: storage.homeURL(for: account))
        case .antigravity:
            return account.isPrimary
                ? AntigravityQuotaProvider()
                : AntigravityQuotaProvider(managedHome: storage.homeURL(for: account))
        }
    }
}
