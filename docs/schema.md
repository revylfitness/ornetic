# Files Ornetic keeps

Everything lives in `~/Library/Application Support/ProfileDeck/`. Folders are mode 0700 and files 0600. JSON is written atomically: a temp file, then a rename. Every file has a `version` field (`v` in the plugin files), or none at all, and readers ignore keys they don't know.

Secret **values** are never stored in any of these files. They live only in Keychain items with the service `dev.local.profiledeck.secret`.

| File | What it holds |
|---|---|
| `registry.json` | Known profiles and their fixed slugs |
| `catalog.json` | MCP servers, sets, per-profile choices |
| `state/<slug>.json` | Which servers the app manages in a profile, and what they looked like right after being written |
| `plans/<id>.json` | Change plans (pending, applied, failed, …) |
| `journal.jsonl` | Write-ahead log of every operation |
| `backups/initial-<ts>/` | Snapshot of every profile, taken once before the first real write |
| `backups/<plan-id>/` | `.claude.json` copies (and link originals) taken before each plan |
| `links.json` | Shared-config source and default link items |
| `plugin-plans/<id>.json` | Reviewed plugin installs and updates, each written once |
| `plugin-journal.jsonl` | Every plugin step, check and resume, in order |
| `plugin-prefs.json` | The plugin switches |
| `plugin-prefs.lock` | Lock taken while `plugin-prefs.json` changes |
| `plugin-fingerprint.key` | Key for the settings hashes in plugin plans and the plugin journal |
| `codex-skills/<slug>.json` | Recorded shared skill links for a Codex account |
| `grok-skills/<slug>.json` | Recorded shared skill links for a Grok Build account |
| `grok-agents/<slug>.json` | Recorded shared per-agent `*.md` links for a Grok Build account |
| `grok-plugin-plans/<gp-id>/` | Sealed Grok Build plugin review (`plan.json`), frozen Git mirrors, and isolated staging |
| `grok-plugin-journal.jsonl` | Authenticated hash-chained log of Grok Build plugin sync operations |
| `grok-plugin-journal-head.json` | Atomic checkpoint for `grok-plugin-journal.jsonl` |
| `grok-plugin-prefs.json` | Grok Build plugin follow-group, skip, and opt-out preferences |
| `grok-plugin-fingerprint.key` | Dedicated 32-byte HMAC key for Grok Build plugin history and config digests |
| `plugin-cwd/` | Empty working folder for `claude plugin` commands |
| `plugin-sets.json` | Older builds only; not read or written now |
| `connectors.json` | Per-account connector checklist |
| `secret-fingerprints.json` | HMACs of saved variable values, to notice changes |
| `settings.json` | App preferences |
| `canon-cache.json` | Cache of `claude mcp add-json` canonical forms (no secret values: definitions are masked) |
| `tmp/` | One-shot launch scripts (each removes itself), scratch config folders |
| `overlays/` | Reserved for per-profile `--settings` overlays (not used in v1) |

## registry.json

```jsonc
{
  "version": 1,
  "entries": [
    { "path": null,                              // null = the default identity (CLAUDE_CONFIG_DIR unset)
      "slug": "default", "displayName": null, "colorIndex": 0, "hidden": false, "manual": false },
    { "path": "/Users/me/.claude_personal_home", "slug": "personal-home", "colorIndex": 5, "hidden": false, "manual": false }
  ]
}
```

- **Slug rule:**
  1. Take the folder name and drop `.claude_` (or the leading `.`).
  2. Lowercase it.
  3. Change `_` to `-` and keep only `[a-z0-9-]`.
  4. A clash gets `-2`.
- Special cases:
  - The default identity is `default`.
  - An explicit `~/.claude` is `claude-explicit`.
- A slug never changes after it's assigned. Every other file is keyed by slug.

## catalog.json

```jsonc
{
  "version": 1,
  "servers": {
    "a1b2c3d4": { "name": "github",
                  "def": { "type": "http", "url": "https://…", "headers": { "Authorization": "Bearer ${GITHUB_TOKEN}" } },
                  "notes": null }
  },
  "sets": { "e5f6a7b8": { "name": "Core", "serverIds": ["a1b2c3d4"] } },
  "profiles": {
    "personal-home": {
      "setIds": ["e5f6a7b8"],
      "add": [], "remove": [],
      "overrides": [ { "id": "…", "serverId": "a1b2c3d4", "pointer": "/env/REGION", "op": "set", "value": "eu" } ]
    }
  },
  "newProfileDefaults": { "setIds": ["e5f6a7b8"], "add": [], "remove": [], "overrides": [] }
}
```

- `def` is kept exactly as written, including fields the CLI would drop. The preview lists what will be dropped.
- **Resolution for a profile:**
  1. Start from (servers in its sets ∪ `add`) ∖ `remove`.
  2. Two servers with the same `name` make the profile *invalid*.
  3. Apply the overrides in order. A pointer is an RFC 6901 path. `/type`, `/command` and `/url` can't be overridden.
  4. Canonicalize with `claude mcp add-json` in a scratch folder.
- A profile with no entry in `profiles` isn't managed. The app never writes to it.

## state/&lt;slug&gt;.json

```jsonc
{ "version": 1,
  "entries": { "github": { "catalogId": "a1b2c3d4", "writtenHash": "<sha256 of the normalized definition read back>", "journalId": "…" } } }
```

Drift compares three things: what's in the profile, `writtenHash`, and the desired definition. The result is Same, Needs update, Edited outside the app, Removed outside the app, Needs adding, Same (not tracked), or Not tracked. A missing state file means nothing is managed yet, and nothing is ever removed automatically.

## plans/&lt;id&gt;.json

```jsonc
{ "id": "20261108-084429-caba", "title": "Make all profiles match", "createdAt": "…",
  "status": "pending",                       // pending | applied | partial | failed | discarded
  "warnings": ["…"], "undoes": null, "appliedAt": null,
  "ops": [ { "id": "…", "kind": "mcpAdd",    // mcpAdd mcpRemove mcpReplace track untrack link unlink restoreLink
                                              // pluginInstall pluginUninstall pluginEnable pluginDisable marketplaceAdd marketplaceRemove
             "identitySlug": "default", "name": "zoo-mcp", "catalogId": "…",
             "newDef": { … }, "oldDef": null, "sourcePath": null, "backupPath": null, "argument": null,
             "included": true, "note": null, "undoOfEntry": null } ] }
```

- Definitions in a saved plan are the desired form.
- Inline tokens are **masked** in the journal, not in plans. Plans are 0600 files like the profiles' own `.claude.json`.

## journal.jsonl

There is one JSON object per line, fsynced. Each op writes an `intent` line *before* it runs, then `done` or `failed`. An undo marks the original entry `undone`.

```jsonc
{ "id": "…", "ts": "…", "planId": "…", "opId": "…", "identitySlug": "default", "kind": "mcpReplace", "name": "github",
  "argsMasked": "{\"headers\":{\"Authorization\":\"Bear…\"}…}",
  "inverse": { /* PlanOp that undoes this one; old definitions are referenced by backupPath, not inlined */ },
  "status": "intent", "preSha256": "…", "postSha256": null, "error": null }
```

On launch, an `intent` with no outcome is reconciled by reading the profile (`pdctl reconcile`).

## backups/

```jsonc
// backups/initial-<ts>/manifest.json
{ "createdAt": "…", "reason": "Before the first change",
  "items": [ { "original": "/Users/me/.claude_2/settings.json", "copy": "2/settings.json", "sha256": "…", "symlinkTo": "/Users/me/.claude/settings.json" } ] }
```

## links.json

```jsonc
{ "sourcePath": "/Users/me/.claude", "enabledItems": ["settings.json", "CLAUDE.md", "skills", "agents", "commands"] }
```

## Plugins

Claude Code turns plugins on in a shared `settings.json` and installs them into each account folder. Accounts whose `settings.json` is the same file form one **group** and share one plugin list. Ornetic installs and updates only through `claude plugin install` / `update`; it never writes `settings.json`, `installed_plugins.json` or `known_marketplaces.json` itself.

Plugin option **values** (`pluginConfigs`) are never stored in any of these files, and the output of `claude plugin configure` is never kept. Settings appear only as a keyed hash (`SettingsView` below).

### plugin-plans/&lt;id&gt;.json

```jsonc
{ "v": 1, "id": "pp-3f0c…",                  // "pp-" and a lowercase UUID
  "createdAt": "2026-12-04T10:00:00Z",
  "origin": "manual",                        // manual (reviewed in the app or pdctl) | auto (automatic switches)
  "groupId": "…", "settingsPath": "/Users/me/.claude/settings.json",
  "steps": [ {
    "stepId": "…", "kind": "install",        // install | update
    "memberKey": "…", "folderReal": "/Users/me/.claude_2",
    "folderID": { "device": 16777232, "inode": 1234 }, "pluginsID": { "device": …, "inode": … },   // pluginsID null if no plugins folder yet
    "plugin": "lint@acme",
    "proof": { "root": "lint@acme", "nodes": [ … ] },   // each plugin it installs: kind (relative | pinned), target version or commit
    "settingsView": { "enabled": { "lint@acme": true }, "marketplaces": { "acme": "<hmac>" }, "configs": { "lint@acme": "<hmac>" }, "topKeys": [ … ] },
    "allowedDelta": [],                      // dependencies the review allowed to be turned on; always empty for auto
    "consentReaders": [] } ] }
```

- Written once (temp file, then `link()`), never changed or replaced. A plan's status comes only from `plugin-journal.jsonl`.
- Manual plans expire 24 hours after `createdAt`. A plan whose proof, folder identity or settings view no longer matches is stale, not run.
- `settingsView.enabled` is `enabledPlugins` as-is. `marketplaces` and `configs` hold HMAC-SHA256 of each value under `plugin-fingerprint.key`, never the value. `topKeys` is informational and never compared.
- Plugin plans can't be undone: `pdctl undo pp-…` refuses.

### plugin-journal.jsonl

One canonical JSON object per line, appended with `O_APPEND` and fsynced, under the app lock. Every line has `v: 1`, `type` and `at` (ISO 8601). A line with another `v`, or a `type` this build doesn't know, is skipped; a torn last line is ignored; any other unreadable line makes the history **damaged**, and plugin changes stop until a new history file is started.

| `type` | Written |
|---|---|
| `intent` | Before a step runs: plan and step IDs, member, folder identity, the plugin, the records before, the settings view, the proof's closure, `allowedDelta` |
| `started` | Once the `claude` process exists: its pid and start time, so a crash can tell a running step from a dead one |
| `result` | After the step: `status`, plus `reason`, `effects` (plugins added or changed, list entries changed), exit code, CLI outcome, old and new version |
| `setupCheck` | Required option **key names** still unset for a plugin in one folder (`unavailable` when it couldn't be read) |
| `checkIntent` / `check` | Around a marketplace refresh (Check for Updates): the marketplace, its revision before and after, `ok` / `failed` / `unexpected` |
| `cancel` | A reviewed plan was cancelled; its remaining steps won't run |
| `haltCleared` | Resume: the halting results it clears |

- `result.status` is `done`, `noChange`, `stale`, `failed`, `unexpected` or `unresolved`. The last two **halt** all plugin changes until a `haltCleared` line covers them.
- An `intent` with no `result` is settled later by reading the folder, never by running the step again: `done` if the folder shows the change, `failed` if nothing changed, `unresolved` otherwise.
- Command output is kept only as short codes (exit code, failure code, the CLI's outcome word), never as text.

### plugin-prefs.json

```jsonc
{ "v": 1, "autoInstall": false, "autoUpdate": false,
  "syncOff": ["…"] }                         // member keys whose "Keep plugins in sync" switch is off
```

- Missing means the defaults above. Present but not exactly this shape means **unreadable**: plugin changes and marketplace checks stay off until Reset (both automatic switches off, sync on for every folder).
- Changed only by read-modify-write while holding `plugin-prefs.lock`.

### plugin-prefs.lock

An empty file, locked (`flock`) around every change to `plugin-prefs.json`. It's never held while waiting for the app lock.

### plugin-fingerprint.key

32 random bytes, mode 0600, made the first time a settings view is needed (temp file, then `link()`, so two processes can't end up with different keys) and never rewritten. If it goes missing, saved plans can't be checked and their steps come out stale (review again), and an interrupted step settles as `unresolved`, which stops plugin changes until you resume.

### plugin-cwd/

Mode 0700. Every `claude plugin` command runs here, so no project folder's `.claude/` settings are picked up. Ornetic refuses to run a plugin command if anything is in it, and never empties it.

### plugin-sets.json

Written by older builds (plugin sets and which profile used which). This build doesn't read or write it.

## connectors.json

```jsonc
{ "connectors": ["Gmail", "Google Drive", "Slack", …], "done": { "default": ["Gmail"] } }
```

## secret-fingerprints.json

```jsonc
{ "version": 1,
  "entries": { "GITHUB_TOKEN": { "hmac": "<HMAC-SHA256(value)>", "changedAt": "…" },
               "personal-home/GITHUB_TOKEN": { … } } }
```

- The HMAC key is 32 random bytes kept in the app's own Keychain item (`_profiledeck_hmac_key`), so this file can't be used to guess values.
- `changedAt` is `0001-01-01` when the value was first seen by a scan, meaning "unknown".
- A running session that started before `changedAt` of a variable its profile uses is flagged "restart to pick up the new value".

## settings.json

```jsonc
{ "terminalApp": "Terminal", "claudePathOverride": null, "cachedClaudePath": "…", "cachedPATH": "…",
  "recentFolders": [], "firstRunDone": true, "loginItemEnabled": false,
  "s4Result": null,          // "pass" once a GUI-launched claude was seen with a launchctl variable
  "shimsInstalled": false }
```
