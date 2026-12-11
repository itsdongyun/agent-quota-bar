# 0006: Claude Login in a File, Not the Keychain

## Context

`0004` §1 stored the app's Claude login in an app-owned Keychain item, one per account after `0005` §2. The app is ad-hoc signed, so each build has a new signature and the Keychain treats it as a different app. Every launch of a new build asked for the login password once per Claude account. "Always Allow" lasted only until the next build. `0004` listed this as a caveat. In daily use it was the main annoyance.

## Decisions & Rationale

### 1. Claude Logins Are Files Under Application Support (Supersedes `0004` §1 and `0005` §2 for Storage)
- **Decision**: `FileClaudeCredentialStore` keeps each Claude account's login in `accounts/claude/<key>/credentials.json` under the app's Application Support folder. The folder is `0700` and the file `0600`. Removing an account deletes the folder. The OAuth flow, refresh, and in-memory cache from `0004` are unchanged.
- **Why**:
  - No Keychain prompt on any launch or rebuild, with or without a signing identity.
  - The token has only the read-only `user:profile` scope. A leak exposes profile and usage, not model access.
  - The Codex and Antigravity logins the app manages are already files under the same `accounts` folder. Their tokens are far broader: Codex can use the plan, and `agy` appears to request `cloud-platform`. So the Claude file adds little risk.
- **Trade-off accepted**: Any process running as the user can read the file without a prompt. The Keychain would have stopped that. FileVault still protects the disk at rest. Other users on the Mac cannot read it.
- **Rejected**:
  - Encrypting the file in the app: the key needs a home. In a file or the binary it is obfuscation only. In the Keychain the prompt returns.
  - A stable signing identity with one Keychain item: it keeps the protection but needs a certificate for every build. Revisit if the app is distributed to others.

### 2. One-Time Move From the Keychain
- **Decision**: When an account has no file, `LegacyKeychainClaudeCredentials.take()` reads the old Keychain item (service `com.agentquotabar.app.claude-oauth`, account = account key). It writes the login to the file and deletes the item. If the read is refused or there is no item, the account shows `loginRequired`, and the user signs in again.
- **Why**: Existing users keep their login. The migration may show one last prompt per account.
- **Note for future changes**:
  - Do not move the Claude login back to the Keychain while the app is ad-hoc signed.
  - The migration code can be removed once no install still has the old item. Until then, keep the service name unchanged.
  - `QuotaProviderError.keychainDenied` is no longer produced for Claude.
