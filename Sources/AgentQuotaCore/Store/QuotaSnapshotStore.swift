import Foundation

/// Persistence abstraction for the most recent successful quota snapshot per account.
public protocol QuotaSnapshotStoring: Sendable {
    func load() -> [AccountID: ProviderQuotaSnapshot]
    func save(_ snapshots: [AccountID: ProviderQuotaSnapshot])
}

/// The app's folder in Application Support.
public enum AppSupportDirectory {
    /// Info.plist key that overrides the Application Support folder name (set for dev bundles so they don't share state).
    public static let nameInfoKey = "AgentQuotaBarSupportDirectoryName"
    public static let defaultName = "AgentQuotaBar"

    public static var url: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let directoryName = Bundle.main.object(forInfoDictionaryKey: nameInfoKey) as? String ?? defaultName
        return appSupport.appendingPathComponent(directoryName, isDirectory: true)
    }
}

/// Persists the latest successful snapshots as JSON in Application Support so restarts retain last known data.
/// Keys are `AccountID.rawValue`, so a primary account keeps the bare provider key older versions wrote.
public final class FileQuotaSnapshotStore: QuotaSnapshotStoring, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? AppSupportDirectory.url.appendingPathComponent("snapshots.json")
    }

    public func load() -> [AccountID: ProviderQuotaSnapshot] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL) else { return [:] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let raw = try? decoder.decode([String: ProviderQuotaSnapshot].self, from: data) else {
                return [:]
            }
            var result: [AccountID: ProviderQuotaSnapshot] = [:]
            for (key, value) in raw {
                if let account = AccountID(rawValue: key) {
                    result[account] = value
                }
            }
            return result
        }
    }

    public func save(_ snapshots: [AccountID: ProviderQuotaSnapshot]) {
        lock.withLock {
            let raw = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.key.rawValue, $0.value) })
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(raw) else { return }
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
