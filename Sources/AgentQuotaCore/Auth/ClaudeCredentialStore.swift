import Foundation
import Security

/// The app's own Claude login. Never shared with the Claude Code CLI.
public struct ClaudeCredentials: Codable, Sendable, Equatable {
    public var refreshToken: String
    public var accessToken: String?
    public var expiresAt: Date?
    public var email: String?

    public init(refreshToken: String, accessToken: String?, expiresAt: Date?, email: String?) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.email = email
    }
}

/// Storage for the app's Claude login.
public protocol ClaudeCredentialStoring: Sendable {
    func load() throws -> ClaudeCredentials?
    func save(_ credentials: ClaudeCredentials) throws
    func delete()
}

/// Keeps each Claude account's login in a JSON file readable by the current user only
/// (`accounts/claude/<key>/credentials.json` under Application Support) and caches it in memory.
///
/// A file, not the Keychain: the app is ad-hoc signed, so every build looked like a new app to the Keychain
/// and asked for the password again at each launch. The token only has the read-only `user:profile` scope,
/// and the Codex and Antigravity logins the app manages are files too.
public final class FileClaudeCredentialStore: ClaudeCredentialStoring, @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: FileClaudeCredentialStore] = [:]

    /// The one store of an account. The provider and the sign-in flow must share it: a token the provider
    /// rotates is cached here before the file write, and a second instance would not see it.
    public static func forAccount(_ key: String) -> FileClaudeCredentialStore {
        registryLock.withLock {
            if let existing = registry[key] { return existing }
            let store = FileClaudeCredentialStore(
                directoryURL: ManagedAccountStorage.standard.homeURL(for: AccountID(provider: .claude, key: key)),
                legacyKeychain: LegacyKeychainClaudeCredentials(account: key)
            )
            registry[key] = store
            return store
        }
    }

    /// The primary account's store, the single login of versions before multi-account support.
    public static var shared: FileClaudeCredentialStore { forAccount(AccountID.primaryKey) }

    private let directoryURL: URL
    private let legacyKeychain: LegacyKeychainClaudeCredentials?
    private let lock = NSLock()
    private var cache: ClaudeCredentials??

    public init(directoryURL: URL, legacyKeychain: LegacyKeychainClaudeCredentials? = nil) {
        self.directoryURL = directoryURL
        self.legacyKeychain = legacyKeychain
    }

    private var fileURL: URL { directoryURL.appendingPathComponent("credentials.json") }

    public func load() throws -> ClaudeCredentials? {
        lock.withLock {
            if let cache { return cache }
            let loaded: ClaudeCredentials?
            if let data = try? Data(contentsOf: fileURL) {
                loaded = try? JSONDecoder().decode(ClaudeCredentials.self, from: data)
            } else if let migrated = legacyKeychain?.take() {
                // Versions up to 0005 kept the login in the Keychain: move it here once.
                try? write(migrated)
                loaded = migrated
            } else {
                loaded = nil
            }
            cache = .some(loaded)
            return loaded
        }
    }

    public func save(_ credentials: ClaudeCredentials) throws {
        try lock.withLock {
            // Cache first: a rotated refresh token must survive this session even if the file write fails.
            cache = .some(credentials)
            do {
                try write(credentials)
            } catch {
                AppLogger.provider.error("Claude login file write failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    public func delete() {
        lock.withLock {
            cache = .some(nil)
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    private func write(_ credentials: ClaudeCredentials) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(credentials).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// The Keychain item older versions kept a Claude login in. Read only to move it to a file, then deleted.
public struct LegacyKeychainClaudeCredentials: Sendable {
    public static let service = "com.agentquotabar.app.claude-oauth"

    let account: String

    public init(account: String) {
        self.account = account
    }

    /// The stored login, removed from the Keychain once read. `nil` when there is none or access is refused;
    /// a refused login is signed in again.
    func take() -> ClaudeCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        var readQuery = query
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &result)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                AppLogger.provider.warning("Legacy Claude Keychain read failed (OSStatus \(status, privacy: .public))")
            }
            return nil
        }
        guard let credentials = (result as? Data).flatMap({ try? JSONDecoder().decode(ClaudeCredentials.self, from: $0) }) else {
            return nil
        }
        SecItemDelete(query as CFDictionary)
        return credentials
    }
}

/// Process-local store for tests and previews.
public final class InMemoryClaudeCredentialStore: ClaudeCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ClaudeCredentials?

    public init(_ credentials: ClaudeCredentials? = nil) {
        self.credentials = credentials
    }

    public func load() throws -> ClaudeCredentials? { lock.withLock { credentials } }
    public func save(_ credentials: ClaudeCredentials) throws { lock.withLock { self.credentials = credentials } }
    public func delete() { lock.withLock { credentials = nil } }
}
