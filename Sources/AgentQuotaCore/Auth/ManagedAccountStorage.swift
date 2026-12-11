import Foundation

/// Config folders of the CLI accounts the app manages, one per account under Application Support.
/// Only this app points a CLI at them (`CODEX_HOME` for Codex, `HOME` for `agy`), so the CLI the user codes
/// with never sees or shares these logins.
public struct ManagedAccountStorage: Sendable {
    public static let standard = ManagedAccountStorage(rootURL: AppSupportDirectory.url.appendingPathComponent("accounts", isDirectory: true))

    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func homeURL(for account: AccountID) -> URL {
        rootURL
            .appendingPathComponent(account.provider.rawValue, isDirectory: true)
            .appendingPathComponent(account.key, isDirectory: true)
    }

    /// Creates the account's folder, readable by the current user only since it holds tokens.
    @discardableResult
    public func prepareHome(for account: AccountID) throws -> URL {
        let url = homeURL(for: account)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    /// Deletes the account's login. This is the whole sign-out: the CLI's logout command is never run,
    /// since a server-side token revoke could also end the user's own CLI session for the same account.
    public func removeHome(for account: AccountID) {
        precondition(!account.isPrimary, "The primary CLI account is the user's own login and is never deleted")
        try? FileManager.default.removeItem(at: homeURL(for: account))
    }
}
