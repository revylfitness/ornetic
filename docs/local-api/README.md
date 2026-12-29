# Local API

Ornetic includes an optional native loopback proxy (`127.0.0.1`) designed as a focused drop-in replacement for EasyCLIProxyAPI for:

- **T3 Code usage hub:** `/v0/management/auth-files`, `/v0/management/auth-files/models`, `/v0/management/api-call` (Claude and Codex usage/credits), `/v0/management/reset-quota`, and `/v8/management/*` equivalents.
- **Claude Code routing:** `/v1/messages`, `/v1/messages/count_tokens`, and `/v1/models` with round-robin/first-available/weighted account selection, automatic 429 retry failover, OAuth bearer forwarding (`oauth-2025-04-20`), and automatic token refresh.
- **Codex CLI routing:** `/v1/responses` (HTTP SSE and WebSocket, including multi-turn tool calls), `/v1/responses/compact`, and `/v1/models` with OAuth forwarding and automatic token refresh.

## Importing from EasyCLIProxyAPI

In Ornetic, open **Local API → Review EasyCLIProxyAPI Import → Inspect This Mac**, then click **Import into Ornetic** (or run `ProfileDeck pdctl gateway import`).

- Import is read-only on `~/Library/Application Support/com.cpa.gui/` and copies your accounts, client API keys, management key verifier, and routing settings into Ornetic's Keychain-sealed vault.
- **Quit EasyCLIProxyAPI before starting Ornetic on port 8317** so two processes do not race on rotating OAuth refresh tokens. Easy's files remain untouched on disk if you ever want to switch back.

## CLI commands

```sh
ProfileDeck pdctl gateway status [--json]
ProfileDeck pdctl gateway inspect
ProfileDeck pdctl gateway import [--port N]
ProfileDeck pdctl gateway start
ProfileDeck pdctl gateway stop
```

## Building and testing

```sh
swift build -j 8
scripts/test.sh
scripts/bundle.sh
```

## Automatic sign-in refresh

The Local API has its own Claude and Codex sign-ins. Signing in from a CLI updates that CLI’s profile. To reconnect a gateway account, open **Local API → Providers & Accounts** and choose **Sign In…** on the existing row.

While the gateway is running, it checks for an account due for renewal every 15 seconds. It renews one account per check, starting up to three minutes before expiry. Foreground requests can also trigger a renewal. A shared claim prevents concurrent exchanges for the same account across the worker and supervisor.

- **Connection setup failed or the token endpoint returned HTTP 429.** Ornetic keeps the credential and retries automatically. The delay starts at 30 seconds and doubles up to 15 minutes. A longer valid provider delay takes precedence. The retry time survives a restart.
- **The issuer rejected the credential or the outcome is unknown.** Sign in again on that row. A lost reply can mean the issuer already replaced the token. Restarting the app does not make the previous token safe to reuse.
- **A quota check returned HTTP 429.** The usage display was rate-limited. This alone does not require a new sign-in.

If renewal fails before a model request is sent, the gateway tries another eligible account within the existing routing and pinning rules. With request activity enabled, filter **Request Activity** by `oauth.refresh` to see the account, time and failure category. These entries exclude provider response bodies and credentials and do not count toward model usage.
