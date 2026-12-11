import Foundation

/// Identifies one monitored account of a provider. Every provider can hold several accounts.
///
/// The primary account (`key == "default"`) of each provider is the one the app had before multi-account
/// support: Claude's original app login, and the CLI login on this Mac for Codex and Antigravity. Its raw
/// value is the bare provider name, so snapshots saved by older versions load unchanged.
public struct AccountID: Hashable, Comparable, Codable, Sendable, Identifiable, CustomStringConvertible {
    public static let primaryKey = "default"

    public let provider: ProviderID
    public let key: String

    public init(provider: ProviderID, key: String) {
        self.provider = provider
        self.key = key
    }

    public static func primary(_ provider: ProviderID) -> AccountID {
        AccountID(provider: provider, key: primaryKey)
    }

    /// A new account with a random key, for an account the user adds.
    public static func newAccount(_ provider: ProviderID) -> AccountID {
        AccountID(provider: provider, key: UUID().uuidString.lowercased())
    }

    public var isPrimary: Bool { key == Self.primaryKey }

    public var rawValue: String {
        isPrimary ? provider.rawValue : "\(provider.rawValue):\(key)"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let provider = parts.first.flatMap(ProviderID.init(rawValue:)) else { return nil }
        if parts.count == 1 {
            self = .primary(provider)
        } else {
            guard !parts[1].isEmpty else { return nil }
            self.init(provider: provider, key: parts[1])
        }
    }

    public var id: String { rawValue }
    public var description: String { rawValue }

    /// Logged instead of `rawValue`: the key is random and means nothing in a log line.
    public var logName: String { isPrimary ? provider.rawValue : "\(provider.rawValue):added" }

    public static func < (lhs: AccountID, rhs: AccountID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let id = AccountID(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid account id")
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Where an account's login lives. It decides how the account signs in and what removing it does.
public enum AccountCredentialSource: Equatable, Sendable {
    /// The CLI's own login on this Mac (`~/.codex`, the user's home for `agy`). Read only: the app never
    /// refreshes, rewrites, or signs it out, so the CLI the user codes with is never affected.
    case systemCLI
    /// A login the app owns: a credentials file (Claude) or a CLI config folder only this app uses
    /// (Codex `CODEX_HOME`, Antigravity `HOME`). Removing the account deletes it locally; the CLI's logout
    /// command is never run, because a server-side revoke could also end the user's own CLI session.
    case appManaged
}

/// One account the user monitors, in display order within its provider.
public struct ProviderAccount: Codable, Equatable, Sendable, Identifiable {
    public let id: AccountID
    /// Name the user gave the account, such as "Work".
    public var nickname: String?
    /// Last known sign-in identity, shown when there is no nickname.
    public var email: String?
    public var isEnabled: Bool

    public init(id: AccountID, nickname: String? = nil, email: String? = nil, isEnabled: Bool = true) {
        self.id = id
        self.nickname = nickname
        self.email = email
        self.isEnabled = isEnabled
    }

    public var provider: ProviderID { id.provider }

    public var credentialSource: AccountCredentialSource {
        id.isPrimary && provider != .claude ? .systemCLI : .appManaged
    }

    /// Nickname, else email; `nil` when neither is known.
    public var displayLabel: String? {
        if let nickname = nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nickname.isEmpty {
            return nickname
        }
        if let email, !email.isEmpty {
            return email
        }
        return nil
    }

    /// Identity used to spot the same account added twice.
    public var normalizedEmail: String? {
        email.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
    }
}
