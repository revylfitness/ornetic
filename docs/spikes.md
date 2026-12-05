# Spikes

Short experiments that settled a question before building on it. Every experiment ran in throwaway
`CLAUDE_CONFIG_DIR` folders or on throwaway Keychain items. No real profile was touched.

Environment: macOS 27.2, Swift 6.4, Claude Code 2.1.318 → 2.1.319.

| # | Question | Result | What the app does |
|---|---|---|---|
| S1 | Does `${VAR}` expand in every MCP field? | **Yes.** It works in `command`, `args`, `env`, `url` and `headers`, and so does `${VAR:-default}`. An unset variable in `headers` is sent literally. An unset variable in `url` gives "not a valid URL" plus a "Missing environment variables" warning. | Keychain variables are written as `${NAME}`. The env helper fills them in at launch. |
| S2 | Does `claude mcp add-json` overwrite an existing name? | **No.** It exits 1. | A replace is remove + add. Every new definition is checked in a scratch folder before anything is removed. |
| S3 | Does `.claude.json` cache claude.ai connector names? | **Yes, partly.** `claudeAiMcpEverConnected` lists connectors that were *ever* connected for the account (e.g. `"Gmail"`). It's history, not current state, and it can't be written. | Accounts & Connectors shows these names read-only, next to a per-account checklist kept by the app. |
| S4 | Does a `launchctl setenv` variable reach `claude` started by T3 Code after T3 restarts? | **Pending.** A new GUI session is required to verify propagation. | The login item isn't offered, and the default identity keeps inline secrets. After you restart T3 Code, run `pdctl doctor`. It records `pass` when a T3-started `claude` has `PD_SPIKE` and then enables the login-item toggle. |
| S5 | Is `security delete-generic-password` silent on an item `/usr/bin/security` created? | **Yes.** It took 14 ms, exited 0 and showed no dialog. A later `find-generic-password` returned 44 (not found). | Removing a duplicate profile's login deletes the Keychain item with `/usr/bin/security` (red confirmation, not undoable). |
| S6 | Does signing with the Apple Development identity keep the app's own Keychain items prompt-free across rebuilds and across the app and `pdctl` modes? | **Yes.** Build A (CDHash `6e50884a…`) saved `PD_S6_TEST`. Build B (CDHash `5a78e49b…`, a real code change, same identity and identifier `dev.local.profiledeck`) read it with no prompt, as `pdctl` (symlink name) and as `ProfileDeck pdctl` (argument), both under a 20 s timeout. The item was then removed (exit 44 afterwards). | `scripts/bundle.sh` signs with `PD_SIGN_IDENTITY` or the first Apple Development identity, with a fixed identifier. Ad-hoc signing is never used, because it changes the designated requirement on every build (F14). |

## How to re-run

- **S4:**
  1. Restart T3 Code.
  2. Start a Claude Code session in it.
  3. Run `pdctl doctor`.
  4. To end the spike: `launchctl unsetenv PD_SPIKE`.
- **S6** (needs the bundle):

  ```sh
  scripts/bundle.sh
  echo -n x | build/Ornetic.app/Contents/MacOS/ProfileDeck pdctl secret set PD_S6_TEST
  # change any code, then:
  scripts/bundle.sh
  timeout 20 build/Ornetic.app/Contents/MacOS/ProfileDeck pdctl secret check PD_S6_TEST   # "readable", no dialog
  build/Ornetic.app/Contents/MacOS/ProfileDeck pdctl secret rm PD_S6_TEST
  ```

  A comment-only change gives the same CDHash, so it doesn't test anything.
