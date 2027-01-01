# Ornetic guide

A native macOS app for running several Claude Code accounts side by side, with Codex and Grok Build next to them. Each Claude account is a `CLAUDE_CONFIG_DIR` folder; each Codex account is a `CODEX_HOME` folder; each Grok Build account is a `GROK_HOME` folder.

**Set up Claude Code once, keep that setup consistent across your accounts, and open whichever account you need.**

The window is laid out like System Settings. The sidebar lists the parts of the shared setup (**MCP Servers**, **Skills**, **Agents**, **Commands**, **Claude Settings**, **Instructions**) and, under a gap, your Claude accounts, then under another gap your Codex accounts, ending with **Add Account**. Each one opens a page of grouped cards on the right. The search field at the top of the sidebar finds servers, skills, agents, commands and accounts.

A page for part of the setup starts with a card naming it, then has a switch for each account. An account's page has its name, login, folder, and a switch for each part of the shared setup. **Add Account** can start with the shared setup or with nothing shared.

Changes to managed configuration use the existing Claude CLI and file/link operations, with backups, a journal, and Undo. Configuration sharing does not imply a valid credential or working server connection.

The download requires an Apple silicon Mac with macOS 15 or later. Install Claude Code 2.1 or later for Claude accounts. Building from source also requires Xcode with a compatible Swift toolchain and a signing identity (see *Signing*). Codex is optional; when its command-line build is installed, it checks each server change Ornetic makes for Codex.

## Install

Get the Mac app from [GitHub Releases](https://github.com/revylfitness/ornetic/releases). Drag Ornetic into Applications. Updates are manual. For a local source build, run these commands from the repository root:

```sh
scripts/bundle.sh            # build/Ornetic.app (release build, signed)
scripts/install.sh           # ~/Applications/Ornetic.app and ~/.local/bin/pdctl
scripts/install.sh --shims   # also claude-<profile> commands in ~/.local/bin
```

Ornetic was previously named Profile Deck. The installer replaces the old app with `Ornetic.app` and updates the `pdctl` link. Accounts, settings, history and saved keys carry over: the bundle identifier, Keychain service, `~/Library/Application Support/ProfileDeck/` folder and `pdctl` command keep their existing names. The internal Swift targets and executable also retain their original names.

Other scripts:

| Script | What it does |
|---|---|
| `scripts/b.sh` | Quiet debug build that shows only errors and warnings |
| `scripts/test.sh` | Everything that must pass before a commit: unit tests (with a fake `claude`), the build-stamp check, the off-screen UI test, a `pdctl` smoke test, checks for leftover code, and the Codex safety checks (where Codex's login file is named, no log out, no `codex mcp list`, no reading command output in the Codex code) |
| `scripts/test.sh --integration` | Also runs the real `claude` CLI, against throwaway folders only |

### Build stamp

macOS draws an app with the controls of the SDK it says it was built with. A SwiftPM build says 15.0, the package's minimum, and then gets the older square look even on a newer macOS. `Package.swift` therefore stamps the executable as built with the 27.0 SDK while still running on macOS 15. The linker flag that does this is undocumented, so `scripts/sdk-check.zsh` checks the result: `test.sh` fails, and `bundle.sh` refuses to make an app, if the binary's stamp is older than 26.0.

The app has only been run on macOS 27.

### Signing

`bundle.sh` signs with `$PD_SIGN_IDENTITY`, or else the first "Apple Development" identity in your keychain. The identifier is fixed as `dev.local.profiledeck`.

The fixed signature keeps the app's own Keychain items readable without a prompt across rebuilds (spike S6). Ad-hoc signing would trigger a Keychain prompt after every build.

## The app

- **Window.** Fixed width, like System Settings: a 232pt sidebar and one column of cards. Back and Forward (⌘[ and ⌘]) sit in the toolbar. A page that opens with a card naming it shows no title in the toolbar; a server's page does. Refresh (⌘R) rescans the accounts; file watching also updates the window.
- **MCP Servers.** A status card appears only when something needs doing, with the one button that does it. Under it, a row for every shared server, then **Found in Your Accounts** for servers only some accounts have. A row opens the server's page: its address or command, login, keys, and a switch for each account. Turning a switch on or off changes only that account. If an account's copy was changed outside the app, the page says so and asks before replacing anything.
- **Skills, Agents, Commands.** Each page has a switch per account and lists what the shared folder holds. A switch shares the **whole folder**, not one entry. What an account already has there is kept until you choose to replace it. **Show in Finder** opens the shared folder for editing.
- **Claude Settings, Instructions.** The same switches for `settings.json` and `CLAUDE.md`. Settings shows key names, never values. Instructions shows the shared text.
- **Account pages.** Name with Save, login, Open Claude, folder, a switch for each part of the shared setup, and the connectors and plugin servers it has. Renaming keeps its folder. Removal asks before moving a folder to the Trash, is blocked while sessions are open, and isn't offered for the account that holds the shared files.
- **Add Account** (⌘N, or the last row of the sidebar). Name the account and choose whether to use the shared setup. It appears in the sidebar straight away; logging in is a separate step. You can also add an existing folder.
- **Add Server** (⇧⌘N). One box: paste what the server's docs give you and press Return. It reads `claude mcp add` and `grok mcp add` lines, JSON in the usual wrappers (`mcpServers`, `servers`, `context_servers`, `mcp`), Cursor and VS Code install links, a bare `https://` address, or a command line such as `npx -y some-mcp`. The sheet then shows the name, the whole address or command with secret-looking values masked, and which accounts get it. Keys found in the pasted text are named and, unless you untick **Keep in Keychain**, saved to the Keychain and replaced by a `${NAME}` reference; placeholders such as `YOUR_API_KEY` become fields to type the key into. A snippet holding several servers becomes a checklist added as one Undo step. **Edit…** opens the full form with everything carried over. The app never reads the clipboard itself; only ⌘V in the box does.
  Or type a name. A built-in list of about 40 well-known servers (GitHub, Linear, Notion, Sentry…) is matched on your Mac as you type; ↑↓ and Return choose one. Under the matches, **Search the MCP registry for “…”** asks `registry.modelcontextprotocol.io` about that one word, and only when you press it: never for pasted text, more than one word, or anything that looks like a key. The request carries no cookies and nothing about you. Registry rows show the full registry name and the host, and only servers with a plain `https` address are offered (never a package to run). A key a server can do without is marked Optional; left empty, its header isn't written and the server logs in through the browser.
- **Server editor.** **Edit…** on a server's page. The editor has the full form, JSON editing, account selection, secure key fields, and delete/rename review.
- **Undo and History.** Every change is backed up and journalled first. A change that touched several accounts shows a bar with Undo; Edit ▸ Undo / Redo and Settings ▸ History remain available. Creating, renaming and removing an account can't be undone this way.
- **Settings.** General includes the terminal app, Claude path, account shims, and hidden accounts. History lists changes and their backups.

Keyboard: ⌘1–9 open accounts 1–9, ⌘O opens the selected account, ⌘N adds an account, ⇧⌘N adds a server, ⌘F goes to the search field, ⌘[ and ⌘] go back and forward, ⌘R refreshes, ⌘Y opens History. The Dock menu lists your accounts.

### Plugins

Claude Code turns plugins on in `settings.json` (`enabledPlugins`) but installs them into each account folder separately. Accounts that share one `settings.json` therefore share one list of plugins, while each folder may be missing some of them or hold an older version. The **Plugins** page shows each shared settings file, the accounts using it, and, for every listed plugin, whether each account has it and at which version.

- **Install and Update.** A card says when something on the list is missing or out of date. Its button opens a review sheet listing each step: which plugin, which account, and the version it will put there. **Install** runs those steps with Claude's own `claude plugin install` / `update`, one folder at a time. Nothing runs before you press it.
- **Check for Updates** refreshes each account's copy of the marketplaces (`claude plugin marketplace update`). It doesn't install anything.
- **Keep plugins in sync** (one switch per account folder, on by default). Off leaves that folder alone: nothing is installed or updated there and it isn't counted as missing.
- **Install missing plugins automatically** and **Update plugins automatically** (both off by default). With them on, Ornetic does on its own what Install would do, but only when it can prove what the step installs and the step needs no change to the shared list. It never removes anything.
- **Account pages** list the plugins an account has, and a new account on the shared settings file gets a notice pointing to the Plugins page.
- **History** (Settings ▸ History) lists each run, step by step.

Things to know:

- **Plugin installs and updates can't be undone in Ornetic.** Uninstalling in Claude can turn a plugin off and clear its shared options for every account on that settings file; other folders may keep their copies.
- **For Claude, Ornetic only installs and updates.** It never uninstalls, never turns a plugin on or off, never adds or removes a marketplace, and never writes `settings.json` itself. When an install would turn on a dependency the list doesn't have yet, the review says so and asks first. A dependency turned off in the list blocks the install instead.
- **What it installs is proven first.** Each step names the exact version and commit from the account's copy of the marketplace. If what's installed afterwards doesn't match, or anything changed under it, Ornetic stops all plugin changes and History says what to check before you resume.
- **Plugin options are never read.** Ornetic notes only which required options are still empty (“needs region”). Their values aren't read, stored or shown.
- **One change at a time.** Plugin commands run under the same lock as every other change, from an empty working folder of Ornetic's own.
- **Open sessions** pick up plugin changes after a restart.

`pdctl plugins`, `pdctl plan plugins`, `pdctl apply`, `pdctl plugins check` and `pdctl plugins resume` do the same from the command line (see below).

### Follow a Claude plugin list in Codex

In **Plugins → Codex**, choose the account and the Claude list to follow. Accounts using the same physical folder share one row. A missing Git marketplace and a missing plugin require separate reviews. For example, add the Cursor marketplace first, then select only `pstack@cursor-plugins`. Adding the marketplace does not install its other plugins. A cached catalog copy, such as Stripe, does not prove it is enabled. **Install anyway** applies to the reviewed competing copy only.

**Update now** checks one marketplace. Its review names every installed plugin it affects, including Codex-only and disabled siblings, the old and incoming versions or file changes, hooks, MCP servers and ignored Claude agents. A disabled sibling stays off. No hook trust is granted. If a source, package, Codex build or account path cannot be verified, inspect it in that account's native Plugins screen.

Both Ornetic automatic switches are unavailable on ordinary Codex 0.172.0 accounts. Keep Codex sessions and plugin settings unchanged during a manual apply. Codex can refresh its own files when a session starts; Ornetic's receipt describes what it verified at that time. An incomplete update is not automatically retried.

```text
pdctl plugins --codex --json
pdctl plan plugins --codex --prepare --member MEMBER --add-marketplace cursor-plugins --save
pdctl apply cp-ID
pdctl plan plugins --codex --prepare --member MEMBER --install pstack@cursor-plugins --save
pdctl show cp-ID
pdctl apply cp-ID
```

Use the member ID from the first command and each new plan ID printed by `--save`. Repeat `--install` to review several missing IDs from already registered sources; a stopped batch skips its completed steps only while their verified files still match. Use `--update-marketplace NAME` for a named update. Reviews expire after 24 hours. Apply needs a foreground terminal or the review sheet. `pdctl reconcile --codex` reads interrupted effects without running Codex. `pdctl plugins resume --codex --member MEMBER --incident cp-ID` acknowledges only the displayed incident; it neither retries nor undoes anything.

For an example with no real account access, run `pdctl plugins --codex --demo`. The fixture and implementation details are in [Codex plugin qualification](codex-plugin-qualification.md).

### Follow a Claude plugin list in Grok Build

In **Plugins → Grok Build**, choose the account and the Claude list to follow. Accounts using the same physical folder share one row. Marketplaces and plugins require separate manual reviews. Plugins already active at user scope in `~/.claude/plugins/installed_plugins.json` and enabled in `~/.claude/settings.json` appear as **Covered** (`Already loaded from Claude.`), with **Install anyway…** available if you want a Grok Build-local copy.

**Update marketplace…** stages a chained review: Step 1 refreshes `marketplace-cache/<16-hex>` from a frozen offline Git mirror, and Steps 2..N run `grok plugin update <name>` for each installed, unambiguous plugin listed for that marketplace. Approving an install review passes `--trust` to Grok Build so declared hooks and MCP servers can run in future sessions; hook trust and server credentials are controlled by Grok Build. Each action runs under a strict per-action `sandbox-exec` profile via `OrneticPluginSupervisor` with network, Keychain, `docs/`, `logs/`, and `auth.json` denied.

```text
pdctl plugins --grok --json
pdctl plan plugins --grok --prepare --member MEMBER --add-marketplace NAME --save
pdctl apply gp-ID
pdctl plan plugins --grok --prepare --member MEMBER --install PLUGIN@MARKET --save
pdctl show gp-ID
pdctl apply gp-ID
pdctl plan plugins --grok --prepare --member MEMBER --update-marketplace NAME --save
pdctl reconcile --grok
pdctl plugins resume --grok --member MEMBER [--incident gp-ID]
```

For an example with no real account access, run `pdctl plugins --grok --demo`.

### Grok Build

- **Accounts.** `~/.grok` is added once, as **Grok Build**, the first time the app sees it: one "Add Grok Build" entry in History, without mutating existing `[compat.*]` settings. Additional Grok Build homes (`~/.grok_<name>`, `~/.grok-<name>`, or an added folder) work the same way. Brand-new accounts created in **Add Account** (`~/.grok_<name>`) are seeded with isolated `[compat.claude]`, `[compat.cursor]`, and `[compat.codex]` settings (all `false`) so they do not silently inherit another tool's files. **Log In** opens a checked Terminal session (`GROK_HOME` + `pdctl login-gate`); **Open Grok Build** starts `grok` in Terminal with `GROK_HOME` and Keychain secrets.
- **Servers.** A server's page has a switch for each Grok Build account. Ornetic edits only that server's `[mcp_servers.<name>]` table in `$GROK_HOME/config.toml` (supporting stdio, HTTP, SSE, native `${VAR}` / `${VAR:-default}`, and OAuth client ID/scopes). Before adding or changing a server, `grok mcp disable -- <name>` checks the candidate table in a scratch folder with output discarded. Undo compares canonical TOML structure so a later `grok plugin install` re-serializing `config.toml` does not block Undo of prior MCP edits.
- **Instructions, Skills and Agents.** `$GROK_HOME/AGENTS.md` links to the shared `CLAUDE.md`; `$GROK_HOME/skills/` links per-skill entries next to Grok Build's own skills (respecting `~/.agents/skills` and plugin skills); `$GROK_HOME/agents/` links per-agent top-level lowercase `*.md` files next to Grok Build's own agents (skipping built-ins `general-purpose`, `explore`, `plan` and plugin agents).
- **Keys & Shims.** Keychain secrets reach Grok Build when launched from Ornetic or via `grok-<name>` shims (`pdctl shims install --grok`).

### Codex

- **Accounts.** `~/.codex` is added once, as **Codex**, the first time the app sees it: one "Add Codex" entry in History, and nothing in the folder changes. Other Codex homes (`~/.codex_<name>`, `~/.codex-<name>`, or a folder you add) show up the same way. **Add Account** can make a new Codex account, with the shared servers, instructions and skills or with nothing shared; nothing else (model settings, plugins, projects) is copied from another Codex home. **Log In** opens Terminal and runs `codex login` there. **Open Codex** opens Terminal with that account's `CODEX_HOME`.
- **Servers.** A server's page has a switch for each Codex account too. Ornetic changes only that server's own `[mcp_servers.<name>]` table in `config.toml`; every other byte, the file's mode and its other settings stay as they were. Before an add or a change, Codex's own command-line build reads the new table in a scratch folder (its output is thrown away), and if Codex refuses it nothing is written. A server that can't be written the same way for Codex isn't offered there, and the ChatGPT app's own server (`node_repl`) is left alone.
- **Skills and Instructions.** Codex's `skills` folder can link to the shared skills folder, and its `AGENTS.md` to the shared `CLAUDE.md`, with the same backups and Undo as Claude's links. Agents, Commands and Claude Settings are Claude's only.
- **The ChatGPT app.** It uses `~/.codex` too, so a change there reaches it. It may need to re-read its settings (quit and reopen it) before it shows the change.
- **Keys.** A key kept in the Keychain reaches Codex when you open it from Ornetic or with a `codex-<name>` command (`pdctl shims install --codex`). The ChatGPT app and the plain `codex` command don't get it.

Things to know:

- **Backups hold keys.** The copies of `config.toml` and `.claude.json` kept before each change can contain keys written into those files. They stay in Ornetic's backups folder (only you can read it) until you delete them.
- **Codex gives servers fewer environment variables** than your shell has. A server that relies on a key exported in your shell profile may fail in Codex. Keep the key in the Keychain and open Codex from Ornetic or with a `codex-<name>` command.
- **Codex's skill installer** writes into its `skills` folder. When that folder links to the shared skills, a skill it installs lands in the shared folder, and your Claude accounts get it too.
- **Codex calls `$CODEX_HOME/skills` deprecated.** If a later Codex stops reading it, the shared skills disappear from Codex, and only from Codex.
- **Another app writing `config.toml` at the same moment** (`codex mcp add`, the ChatGPT app) can still drop a change Ornetic made a moment before. The next scan shows it as changed in another app.

## pdctl

The same binary, invoked as `pdctl` (via the symlink) or as `ProfileDeck pdctl …`:

```
status [--json] [--demo [name]]   The main screen as text (read-only); Codex accounts under their own heading
remove-server NAME [--yes]        Delete a server from the list and every account, Codex's included (preview without --yes)
scan [--json]                     List profiles, logins, servers and sessions
findings                          Things worth knowing about each profile
import [--save] [--exclude a,b]   Propose a catalog from current servers (dry run unless --save)
drift [--profile slug] [--json]   Compare each profile with the catalog
plan match [--profile slug]... [--save]
plans | show <plan-id>             Saved plans, servers' and plugins'
apply <plan-id> [--profile slug]... [--yes]
undo <plan-id> [--apply]          (plugin plans can't be undone)
reconcile                         Settle changes interrupted by a crash
links [--json]
plugins [--json] [--demo [name]]  Plugins in each group of accounts that share settings
plugins check [--profile slug]... Refresh marketplaces and look for plugin updates
plugins resume [--yes]            Resume plugin changes after they stopped
plan plugins [--profile slug]... [--update] [--save]
                                  Install missing plugins (and update, with --update)
secret set NAME [--profile slug]  Value read from stdin, saved in the Keychain
secret list | check NAME | rm NAME [--profile slug]
env <slug>                        Shell exports to run Claude Code as that profile
shims install|remove|status [--codex|--grok]
                                  claude-<slug>, codex-<slug> or grok-<slug> commands in ~/.local/bin
open <slug> [--cwd DIR]           Open Claude Code for a profile in Terminal
doctor                            Check claude, app data, journal, secrets and the S4 spike
```

Use a profile from any shell with `eval "$(pdctl env personal-home)"`, or with the `claude-personal-home` shim.

## Safety model

- **Safe by default.** A switch, saving a server, or the status button applies right away; anything that would replace or remove what an account has asks first. Undo reverts configuration changes. Nothing changed outside the app (a removed server, an edited definition) is removed or overwritten without your choice in Review. Deleting or renaming a server is the only red confirmation.
- **Through the CLI.** Servers are added with `claude mcp add-json` and removed with `claude mcp remove`. Ornetic never edits `.claude.json` by hand. Each new definition is checked in a scratch config folder before anything in the real profile is removed.
- **Backups.** One snapshot of every profile is taken before the first change ever made. A copy of each touched `.claude.json`, `config.toml` or linked file is kept before each plan. Backups can hold keys written into those files and are kept until you delete them.
- **Codex's `config.toml`.** Only server tables are edited, one server at a time. The new file must differ from the old in that one place, Codex must accept the new table, and it replaces the old file only if no other app changed it since it was read; then it is read back. Ornetic never opens Codex's `auth.json`, never logs anyone out, and never runs `codex mcp list`.
- **Write-ahead journal.** `journal.jsonl` records each step before it runs and again when it finishes. After a crash, `reconcile` reads the profile to see what actually happened.
- **Only what it manages.** A server that was never added or tracked by Ornetic is never removed automatically. A server edited outside the app is flagged, not overwritten.
- **Secrets.** Values live only in the Keychain (service `dev.local.profiledeck.secret`) and are filled in when a profile launches. They never go into plans, the journal, logs or snapshots. Inline tokens found in existing configs are masked everywhere the app writes. Change detection uses HMAC fingerprints keyed by a random Keychain-held key.
- **Claude Code's credentials are never read.** The app only checks whether a profile's login item exists (`Claude Code-credentials[-<8 hex>]`). The single exception is deleting a duplicate profile's login after a red confirmation, which can't be undone.
- **No `claude mcp list` / `get`.** Both start every server just to report health. Ornetic reads `.claude.json` directly instead.

### What undo covers

| Change | Undone by |
|---|---|
| Add server | Remove it |
| Remove server | Add the old definition back (from the plan's backup) |
| Replace server | Replace with the old definition |
| Remove a server from Codex or Grok Build | Put its exact text back after the server it used to follow (from the plan's backup) |
| Change a server in Codex or Grok Build | Put its old table text back |
| Track / untrack | Untrack / track |
| Link an item | Restore the original file or folder from backup |
| Unlink an item | Link it again |
| Plugin sync install, marketplace add, or update | No Undo; review the affected accounts and plugins before applying. |
| Move a profile to the Trash | Not undoable. Restore from the Trash. |
| Delete a profile's Keychain login | Not undoable. Log in again. |

In Codex, Undo refuses rather than guessing when the server's text changed since (for example, Codex rewrote the table).

## Implementation notes

- **Watcher.** It polls account files every 2 s and waits for a 1.5 s quiet period instead of using FSEvents.
- **Undo shortcut.** Undo of the last change is **⌥⌘Z**, so ⌘Z stays with text fields.
- **Review wording.** For a server edited outside the app the choices read **Use the shared version** / **Keep work's version**, because the button restores the shared definition rather than spreading the outside edit.
- **Not built:** per-account `--settings` overlays, the `launchctl` login item (waiting on spike S4), and whole-file restore from a backup in the UI (History's **Show Backup in Finder** opens the files).

## Docs

- [spikes.md](spikes.md): what was tested before building, and the results
- [schema.md](schema.md): every file Ornetic keeps

## Development

```sh
scripts/test.sh                                         # everything below, must pass before a commit
swift build && swift test                               # unit tests, fake claude only
PD_INTEGRATION=1 swift test                             # plus the real claude CLI in throwaway folders
.build/debug/ProfileDeck uitest [scenario…]             # presses every control off-screen against demo homes
.build/debug/ProfileDeck snapshot [dir] [scenario…]     # every page, sheet and the Settings window, light and dark
.build/debug/ProfileDeck pdctl status --demo realClone  # the screen as text
.build/debug/ProfileDeck pdctl codex-roundtrip <codex-home> [--support DIR]
```

`codex-roundtrip` is the live check of a Codex settings file and isn't in pdctl's usage list. It adds a turned-off `pd-check` server (`/usr/bin/true`), removes it, undoes the remove, undoes the add, each as a normal change with backups and History, then compares the file's sha256 and mode with how it started. It prints only fingerprints and modes, and stops if another app writes the file. `--support DIR` keeps the changes, backups and History in that folder instead of Ornetic's own.

Debug builds open on demo data (`PD_DEMO=<scenario>`, default `realClone`) unless `PD_LIVE=1` is set. The UI test and snapshots never move the mouse, take focus or activate the app.

The code:

- `Sources/ProfileKit`: everything except the UI (discovery, server list, plans, executor, secrets, launcher, plugins, Codex's settings file, accounts and links, `pdctl`, demo scenarios)
- `Sources/DeckPresenter`: what the screen says (status sentence, rows, Review choices, wording rules) and `pdctl status`
- `Sources/ProfileDeckUI`: the SwiftUI window (sidebar and pages), sheets, Settings, UI test and snapshotter
- `Sources/ProfileDeck`: the executable
- `Tests/ProfileKitTests`

## License

MIT. See [LICENSE](../LICENSE).

The native **Local API** development build has a [setup and recovery guide](local-api/README.md) and a [versioned compatibility ledger](local-api/compatibility.md). Production migration from EasyCLIProxyAPI is not qualified.
