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
