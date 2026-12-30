import XCTest
@testable import AgentQuotaCore

private struct FixedSnapshotProvider: QuotaProvider {
    let providerID: ProviderID
    let snapshot: ProviderQuotaSnapshot

    func checkConnectionStatus() async -> ProviderConnectionStatus { .connected }
    func fetchUsage() async throws -> ProviderQuotaSnapshot { snapshot }
}

private func fiveHourSnapshot(_ provider: ProviderID, used: Double, email: String? = nil) -> ProviderQuotaSnapshot {
    ProviderQuotaSnapshot(provider: provider, accountLabel: email, windows: [
        QuotaWindow(id: "\(provider.rawValue).5h", provider: provider, category: .fiveHour, cadence: .fiveHour,
                    label: "5h", usedPercent: used, resetsAt: Date().addingTimeInterval(3600)),
    ])
}

/// An unsigned JWT carrying the given claims; the app only reads claims, it never verifies tokens.
private func makeJWT(_ claims: [String: Any]) -> String {
    func encode(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return "\(encode(["alg": "none"])).\(encode(claims)).sig"
}

final class AccountModelTests: XCTestCase {
    func testPrimaryAccountKeepsTheBareProviderKeyOfOlderSnapshots() {
        XCTAssertEqual(AccountID.primary(.codex).rawValue, "codex")
        XCTAssertEqual(AccountID(rawValue: "codex"), .primary(.codex))

        let added = AccountID(provider: .claude, key: "abc")
        XCTAssertEqual(added.rawValue, "claude:abc")
        XCTAssertEqual(AccountID(rawValue: "claude:abc"), added)
        XCTAssertNil(AccountID(rawValue: "claude:"))
        XCTAssertNil(AccountID(rawValue: "unknown:abc"))
    }

    func testSnapshotFileFromBeforeMultiAccountLoadsIntoPrimaryAccounts() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("snapshots-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let legacy = """
        {"codex": {"provider": "codex", "windows": [], "fetchedAt": "2026-01-01T00:00:00Z"}}
        """
        try Data(legacy.utf8).write(to: url)

        let store = FileQuotaSnapshotStore(fileURL: url)
        XCTAssertNotNil(store.load()[.primary(.codex)])

        let added = AccountID(provider: .codex, key: "k1")
        store.save([.primary(.codex): ProviderQuotaSnapshot(provider: .codex, windows: []),
                    added: ProviderQuotaSnapshot(provider: .codex, windows: [])])
        XCTAssertEqual(Set(store.load().keys), [.primary(.codex), added])
    }

    func testSettingsFromBeforeMultiAccountGetOnePrimaryAccountPerProvider() throws {
        let legacy = #"{"providerPreferences": ["codex", {"isEnabled": false, "showFiveHour": true, "showSevenDay": true, "showModelSpecific": true, "disabledWindowIDs": []}], "refreshInterval": 300}"#
        let settings = try JSONDecoder().decode(QuotaSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.accounts.map(\.id), ProviderID.allCases.map { .primary($0) })
        XCTAssertFalse(settings.preferences(for: .codex).isEnabled)

        let roundTripped = try JSONDecoder().decode(QuotaSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTripped, settings)
    }

    func testOnlyCodexAndAntigravityPrimaryAccountsAreTheUsersOwnCLILogin() {
        XCTAssertEqual(ProviderAccount(id: .primary(.codex)).credentialSource, .systemCLI)
        XCTAssertEqual(ProviderAccount(id: .primary(.antigravity)).credentialSource, .systemCLI)
        XCTAssertEqual(ProviderAccount(id: .primary(.claude)).credentialSource, .appManaged)
        XCTAssertEqual(ProviderAccount(id: .newAccount(.codex)).credentialSource, .appManaged)
    }

    func testAntigravityStatusEmailParsing() {
        XCTAssertEqual(
            CLIAccountLogin.parseAntigravityStatusEmail("Signed in as someone@example.com (Google OAuth).\n"),
            "someone@example.com"
        )
        XCTAssertNil(CLIAccountLogin.parseAntigravityStatusEmail("Error: not signed in"))
    }

    func testManagedAntigravityAccountRunsWithItsOwnHome() {
        let home = URL(fileURLWithPath: "/tmp/account-home")
        let env = AntigravityQuotaProvider.childEnvironment(["HOME": "/Users/me", "PATH": "/usr/bin"], managedHome: home)
        XCTAssertEqual(env["HOME"], "/tmp/account-home")
        XCTAssertEqual(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"], "true")
        let primary = AntigravityQuotaProvider.childEnvironment(["HOME": "/Users/me"], managedHome: nil)
        XCTAssertEqual(primary["HOME"], "/Users/me")
        XCTAssertNil(primary["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"])
    }

    func testManagedAntigravityStatusAsksAgyWhetherTheFolderStillHoldsALogin() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }

        func status(exitCode: Int32) async -> ProviderConnectionStatus {
            let subprocess = MockSubprocessRunner(resolvedPaths: ["agy": "/bin/agy"]) { _, arguments in
                XCTAssertEqual(arguments, ["login", "--status"])
                return SubprocessOutput(exitCode: exitCode, stdout: Data(), stderr: Data())
            }
            return await AntigravityQuotaProvider(subprocess: subprocess, environment: [:], managedHome: home)
                .checkConnectionStatus()
        }
        let connected = await status(exitCode: 0)
        let signedOut = await status(exitCode: 1)
        XCTAssertEqual(connected, .connected)
        XCTAssertEqual(signedOut, .loginRequired)

        let unreadable = MockSubprocessRunner(resolvedPaths: ["agy": "/bin/agy"]) { _, _ in
            throw SubprocessError.timedOut(30)
        }
        let timedOut = await AntigravityQuotaProvider(subprocess: unreadable, environment: [:], managedHome: home)
            .checkConnectionStatus()
        XCTAssertEqual(timedOut, .connected)
    }
}

@MainActor
final class MultiAccountStoreTests: XCTestCase {
    private let work = AccountID(provider: .claude, key: "work")

    private func makeStore(_ providers: [AccountID: ProviderQuotaSnapshot], accounts: [ProviderAccount]) -> QuotaStore {
        QuotaStore(
            makeProvider: { id in
                providers[id].map { FixedSnapshotProvider(providerID: id.provider, snapshot: $0) }
            },
            announcementService: ResetAnnouncementService(
                transport: MockHTTPTransport(response: HTTPResponseData(data: Data(), statusCode: 500))
            ),
            settingsStore: InMemorySettingsStore(stored: QuotaSettings(accounts: accounts)),
            snapshotStore: InMemorySnapshotStore()
        )
    }

    func testEveryAccountIsFetchedAndSummarizedSeparately() async {
        let store = makeStore(
            [.claude: fiveHourSnapshot(.claude, used: 20, email: "me@example.com"),
             work: fiveHourSnapshot(.claude, used: 70, email: "me@work.example")],
            accounts: [ProviderAccount(id: .claude), ProviderAccount(id: work, nickname: "Work")]
        )
        await store.refreshAll()

        let summaries = store.usageSummaries()
        XCTAssertEqual(summaries.map(\.account), [.claude, work])
        XCTAssertEqual(summaries.map(\.accountLabel), ["me@example.com", "Work"])
        XCTAssertEqual(summaries.map { $0.short?.usedPercent }, [20, 70])
        XCTAssertEqual(store.settings.account(.claude)?.email, "me@example.com")

        // Each account keeps its position for its color; the menu bar ring lists the most used first.
        XCTAssertEqual(UsageSummaryMath.accountIndices(summaries), [.claude: 0, work: 1])
        let rings = UsageSummaryMath.shortUsageByProvider(summaries)
        XCTAssertEqual(rings.map(\.provider), [.claude])
        XCTAssertEqual(rings.first?.usages.map(\.account), [work, .claude])
        XCTAssertEqual(rings.first?.usages.map(\.index), [1, 0])
        XCTAssertEqual(rings.first?.usages.map(\.usedPercent), [70, 20])
    }

    /// The provider's menu bar ring for a parsed usage response: `nil` when it has no ring, no values when
    /// the ring is empty.
    private func ringPercents(
        _ snapshot: ProviderQuotaSnapshot?,
        showFiveHour: Bool = true
    ) -> [Double]? {
        let account = AccountID.primary(snapshot?.provider ?? .codex)
        let store = QuotaStore(
            makeProvider: { _ in nil },
            settingsStore: InMemorySettingsStore(stored: QuotaSettings(
                providerPreferences: [account.provider: ProviderLimitPreferences(showFiveHour: showFiveHour)],
                accounts: [ProviderAccount(id: account)]
            )),
            snapshotStore: InMemorySnapshotStore(stored: snapshot.map { [account: $0] } ?? [:])
        )
        return UsageSummaryMath.shortUsageByProvider(store.usageSummaries()).first?.usages.map(\.usedPercent)
    }

    private func codexSnapshot(_ json: String) throws -> ProviderQuotaSnapshot {
        try CodexQuotaProvider.parseUsageResponse(HTTPResponseData(data: Data(json.utf8), statusCode: 200))
    }

    func testProviderWithoutAShortLimitHasNoRing() throws {
        let weeklyOnly = try codexSnapshot(
            #"{"rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":604800}}}"#
        )
        XCTAssertNil(ringPercents(weeklyOnly))
        XCTAssertNil(ringPercents(fiveHourSnapshot(.codex, used: 20), showFiveHour: false))
    }

    func testShortLimitAtZeroPercentKeepsItsRing() throws {
        let codex = try codexSnapshot(
            #"{"rate_limit":{"primary_window":{"used_percent":0,"limit_window_seconds":18000}}}"#
        )
        XCTAssertEqual(ringPercents(codex), [0])
        let claude = try ClaudeQuotaProvider.parseUsageResponse(HTTPResponseData(
            data: Data(#"{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":0,"resets_at":null}}"#.utf8),
            statusCode: 200
        ))
        XCTAssertEqual(ringPercents(claude), [0])
    }

    func testRingStaysEmptyWhileNoLimitIsKnown() throws {
        XCTAssertEqual(ringPercents(nil), [])
        XCTAssertEqual(ringPercents(try codexSnapshot("{}")), [])
    }

    func testCodexModelLimitKeepsTheRingWhenTheFiveHourLimitIsOff() throws {
        let snapshot = try codexSnapshot(#"""
        {"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}},
         "additional_rate_limits":[{"limit_name":"Codex-Spark",
           "rate_limit":{"primary_window":{"used_percent":7,"limit_window_seconds":18000}}}]}
        """#)
        XCTAssertEqual(ringPercents(snapshot, showFiveHour: false), [7])
    }

    func testSwitchedOffAccountIsNotFetchedOrShown() async {
        let store = makeStore(
            [.claude: fiveHourSnapshot(.claude, used: 20), work: fiveHourSnapshot(.claude, used: 70)],
            accounts: [ProviderAccount(id: .claude), ProviderAccount(id: work, isEnabled: false)]
        )
        await store.refreshAll()
        XCTAssertNil(store.snapshots[work])
        XCTAssertEqual(store.usageSummaries().map(\.account), [.claude])
    }

    func testSignedInAccountIsAddedAfterItsProvidersOtherAccounts() async throws {
        let store = makeStore(
            [work: fiveHourSnapshot(.claude, used: 5)],
            accounts: QuotaSettings.defaultAccounts
        )
        store.accountDidSignIn(work, email: "me@work.example")
        XCTAssertEqual(store.settings.accounts.map(\.id), [.claude, work, .codex, .antigravity])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.status(of: work), .connected)
    }

    func testMovingAnAccountReordersOnlyItsProvidersAccounts() {
        let third = AccountID(provider: .claude, key: "third")
        let store = makeStore([:], accounts: [
            ProviderAccount(id: .claude), ProviderAccount(id: .codex), ProviderAccount(id: work), ProviderAccount(id: third),
        ])
        store.moveAccount(.claude, onto: third)
        XCTAssertEqual(store.settings.accounts.map(\.id), [work, .codex, third, .claude])
        store.moveAccount(.claude, onto: work)
        XCTAssertEqual(store.settings.accounts.map(\.id), [.claude, .codex, work, third])
        store.moveAccount(.claude, onto: .codex)
        XCTAssertEqual(store.settings.accounts.map(\.id), [.claude, .codex, work, third])
    }

    func testSigningInAgainWithoutAnEmailClearsThePreviousOne() {
        let store = makeStore([:], accounts: [ProviderAccount(id: .claude), ProviderAccount(id: work, email: "old@example.com")])
        store.accountDidSignIn(work, email: nil)
        XCTAssertNil(store.settings.account(work)?.email)
        store.accountDidSignIn(work, email: "new@example.com")
        XCTAssertEqual(store.settings.account(work)?.email, "new@example.com")
    }

    func testSameEmailTwiceIsFlaggedOnTheLaterAccount() {
        let store = makeStore([:], accounts: [
            ProviderAccount(id: .claude, email: "Me@Example.com"),
            ProviderAccount(id: work, email: "me@example.com"),
        ])
        XCTAssertFalse(store.isDuplicate(.claude))
        XCTAssertTrue(store.isDuplicate(work))
    }

    func testCLILoginSwitchingPersonIsNotReportedAsAnEarlyReset() async {
        let previous = ProviderQuotaSnapshot(provider: .codex, accountLabel: "a@example.com", windows: [
            QuotaWindow(id: "codex.5h", provider: .codex, category: .fiveHour, cadence: .fiveHour,
                        label: "5h", usedPercent: 80, resetsAt: Date().addingTimeInterval(3 * 3600)),
        ])
        let store = QuotaStore(
            makeProvider: { _ in FixedSnapshotProvider(providerID: .codex, snapshot: fiveHourSnapshot(.codex, used: 3, email: "b@example.com")) },
            announcementService: ResetAnnouncementService(
                transport: MockHTTPTransport(response: HTTPResponseData(data: Data(), statusCode: 500))
            ),
            settingsStore: InMemorySettingsStore(stored: QuotaSettings(accounts: [ProviderAccount(id: .codex)])),
            snapshotStore: InMemorySnapshotStore(stored: [.codex: previous])
        )
        await store.refreshAll()
        XCTAssertNil(store.detectedResets[.codex])
        XCTAssertEqual(store.settings.account(.codex)?.email, "b@example.com")
    }

    func testSnapshotsOfRemovedAccountsAreNotLoaded() {
        let store = QuotaStore(
            makeProvider: { _ in nil },
            settingsStore: InMemorySettingsStore(stored: QuotaSettings(accounts: [ProviderAccount(id: .claude)])),
            snapshotStore: InMemorySnapshotStore(stored: [
                .claude: fiveHourSnapshot(.claude, used: 1),
                work: fiveHourSnapshot(.claude, used: 2),
            ])
        )
        XCTAssertEqual(Array(store.snapshots.keys), [.claude])
    }
}

final class ManagedCodexAccountTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func writeAuth(accessToken: String, refreshToken: String) throws {
        let auth: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "access_token": accessToken,
                "refresh_token": refreshToken,
                "account_id": "acct-1",
                "id_token": makeJWT(["email": "added@example.com"]),
            ],
        ]
        try JSONSerialization.data(withJSONObject: auth).write(to: CodexAuthFile.url(in: home))
    }

    private static let usageBody = Data(#"{"plan_type":"plus","email":"added@example.com","rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":4102444800}}}"#.utf8)

    func testExpiredTokenIsRefreshedAndSavedInTheAccountsOwnFile() async throws {
        let expired = makeJWT(["exp": Date().addingTimeInterval(-60).timeIntervalSince1970])
        let fresh = makeJWT(["exp": Date().addingTimeInterval(3600).timeIntervalSince1970])
        try writeAuth(accessToken: expired, refreshToken: "rt-old")

        let transport = MockHTTPTransport(handlers: [
            { request in
                XCTAssertEqual(request.url, CodexOAuthClient.tokenURL)
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                XCTAssertEqual(body?["refresh_token"] as? String, "rt-old")
                XCTAssertEqual(body?["grant_type"] as? String, "refresh_token")
                let response: [String: Any] = ["access_token": fresh, "refresh_token": "rt-new"]
                return HTTPResponseData(data: try JSONSerialization.data(withJSONObject: response), statusCode: 200)
            },
            { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fresh)")
                return HTTPResponseData(data: Self.usageBody, statusCode: 200)
            },
        ])
        let provider = CodexQuotaProvider(transport: transport, managedHome: home)
        let snapshot = try await provider.fetchUsage()
        XCTAssertEqual(snapshot.windows.first?.usedPercent, 12)

        let saved = CodexAuthFile.readCredentials(at: CodexAuthFile.url(in: home))
        XCTAssertEqual(saved?.accessToken, fresh)
        XCTAssertEqual(saved?.refreshToken, "rt-new")
        XCTAssertEqual(saved?.accountID, "acct-1")
        XCTAssertEqual(CodexAuthFile.readEmail(at: CodexAuthFile.url(in: home)), "added@example.com")
    }

    func testRejectedRefreshTokenMeansSignInAgain() async throws {
        let expired = makeJWT(["exp": Date().addingTimeInterval(-60).timeIntervalSince1970])
        try writeAuth(accessToken: expired, refreshToken: "rt-dead")
        let transport = MockHTTPTransport(response: HTTPResponseData(
            data: Data(#"{"error":"invalid_grant"}"#.utf8),
            statusCode: 401
        ))
        let provider = CodexQuotaProvider(transport: transport, managedHome: home)
        do {
            _ = try await provider.fetchUsage()
            XCTFail("Expected loginRequired")
        } catch {
            XCTAssertEqual(error as? QuotaProviderError, .loginRequired)
        }
    }

    func testManagedAccountWithoutLoginNeedsSignIn() async {
        let provider = CodexQuotaProvider(transport: MockHTTPTransport(response: HTTPResponseData(data: Data(), statusCode: 500)), managedHome: home)
        let status = await provider.checkConnectionStatus()
        XCTAssertEqual(status, .loginRequired)
    }
}
