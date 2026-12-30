# 0005: Multiple Accounts per Provider with App-Managed CLI Homes

## Context

The app monitored one account per provider. Claude already signed in inside the app (`0004`), but Codex and Antigravity read whatever account the CLI on this Mac was signed in to, so a second account could never be monitored at the same time. The goal is several accounts for every provider, without anything the app does ever changing the CLI login the user codes with.

## Decisions & Rationale

### 1. Accounts Are a Dimension Below Providers
- **Decision**: `AccountID` (provider + key) keys usage, connection status, smart refresh, backoff, scheduled fetches, and detected resets. `QuotaSettings.accounts` holds the ordered account list. Limit filters and reset announcements stay per provider. Each provider's existing account becomes its primary account (`key == "default"`), whose raw value is the bare provider name, so `snapshots.json`, settings, and the Claude Keychain item (`account = "default"`) from earlier versions load unchanged.
- **Why**: Polling cost, rate limits, and logins belong to an account, not a provider. Keeping the old keys for the primary account made migration a no-op.

### 2. Every Added Account Has a Login Only the App Uses (Extends `0003` §1 and `0004` §1)
- **Decision**:
  - Claude: one app-owned Keychain item per account (`kSecAttrAccount` = account key), signed in with the app's OAuth flow from `0004`.
  - Codex: the CLI's own `codex login` runs with `CODEX_HOME` set to `Application Support/<app>/accounts/codex/<key>`.
  - Antigravity: `agy login` and `agy -p /usage` run with `HOME` set to `.../accounts/antigravity/<key>`.
  - The primary Codex and Antigravity accounts stay the CLI's own login on this Mac (`AccountCredentialSource.systemCLI`). They are read only, as in `0003`, and can be switched off but not removed.
- **Why**: Both CLIs keep their login under that folder. This was verified: with an empty `CODEX_HOME` or `HOME`, `codex login status` and `agy login --status` report not signed in. So a folder per account separates the logins without touching `~/.codex` or `~/.gemini`. Reusing the CLI's own login avoids reimplementing two more OAuth flows.

### 3. The App Refreshes Tokens Only in Its Own Codex Homes
- **Decision**: A managed Codex account refreshes its token itself (`CodexOAuthClient`, the CLI's public client ID against `auth.openai.com/oauth/token`) and writes the result back into that account's `auth.json`. The user's own `~/.codex/auth.json` is never refreshed or written (`0003` §1 still holds there).
- **Why**: Nothing else runs `codex` in a managed home, so its token would otherwise expire. No other process shares that refresh token, so rotating it cannot sign anything else out, which was `0003`'s only objection to refreshing.
- **Caveat**: The refresh request body follows the Codex CLI's implementation and was not checked against a live response when this was written. A rejected refresh shows the account as needing sign-in again.

### 4. Removing an Account Deletes Only the App's Copy
- **Decision**: Removing an account deletes its Keychain item or folder and nothing else. The app never runs `codex logout` or `agy logout`. Since an `agy` run that was in flight can write its folder again, the folder is deleted a second time after the longest CLI run.
- **Why**: A CLI logout may revoke the token on the server, and Google revokes the whole grant for that client. If the same person is signed in to the CLI they code with, that would sign them out too.
- **Note for future changes**: Do not add a "sign out" that calls a CLI's logout command, and do not delete or rewrite the primary (`systemCLI`) account's files.

### 5. Display With Several Accounts
- **Decision**: The menu bar keeps one ring per provider and shows the account closest to its short-term limit. The popover shows one pace chart per provider, with a marker per account. Account names appear only when a provider has more than one account shown. Adding an account whose email is already listed is refused.
- **Why**: The menu bar has room for one ring per provider at most, and the account nearest its limit is the one that needs attention.
- **Exception (2026-12-30)**: A provider whose fetched usage has no short-term (5-hour or daily) window gets no ring, for example a Codex plan with only a weekly limit, or a provider whose 5-hour limit is switched off in settings while no other short-term limit is shown. An empty ring there says nothing. Which limits exist depends on the account's plan: a Codex model limit with a 5-hour or daily window is not covered by the 5-hour switch and keeps the ring. A limit at 0% is still a limit and keeps the ring. The ring does not fall back to weekly usage, because the rings would then mix two time scales with nothing to tell them apart. An empty ring is kept only while no limit is known: nothing has been fetched yet, or the response listed no limits. If no ring is left, the menu bar shows the app icon.
- **Note**: When the CLI login behind a primary account switches to another person (the email changes), the app does not compare the new usage with the old one. Otherwise the switch would look like an early reset.
