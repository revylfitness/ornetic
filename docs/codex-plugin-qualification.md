# Codex plugin sync: qualified behavior

Ornetic follows a selected Claude settings list for each physical Codex account. Reading status launches no Codex process. The only account writes are the three native commands in the Codex plugin adapter: add one public Git marketplace, install one missing ID, or upgrade one named marketplace. Follow, skip, review and incident records are private Ornetic data. Nothing removes a registration, changes a trust entry, or turns an existing registration back on.

## What gets compared

A review binds the account and its directories, Claude list and marketplace witnesses, other copies, Git source and ref, complete current and incoming plugin source maps, registrations, and the installed package results from an offline rehearsal. The comparison of the full typed config is keyed; the review and journal never contain its arbitrary keys and values. Every affected sibling is checked after an upgrade, including disabled and Codex-only plugins. A different package digest at the same version is shown as a content change.

Codex copies administrative Git files when the plugin source is the repository root. Reflog timestamps and Git index stat fields vary between independent clones. For that layout the verifier checks **all** installed administrative bytes against the actual checkout they were copied from, validates the checkout's origin and commit, and compares every package file, executable bit, directory and permitted link against the independent rehearsal. An unmatched administrative copy has a different digest. Merely excluding the installed Git directory would miss this case.

The foreground review shows incoming hook commands, MCP declarations and ignored agents/dependencies. Those strings are reconstructed from the sealed private stage when displayed. The immutable plan and append-only, authenticated journal retain digests and sanitized facts. Plans are consumable and expire in 24 hours. Separate Claude plans, journal, switches and Undo retain their existing formats.

## Confinement

The supported binary is the tested arm64 Codex CLI **0.172.0**, SHA-256 **f30a99714dc984876864239ef60563949b1e21421a7c9180422f51fd39186bc6**. A version string alone does not qualify a replacement. The adapter checks the supervisor's code signature (and the app identity for a bundled build). Apple Git and the macOS sandbox are required. Discovery can read the selected account's plugin inputs but cannot create helper files there. The fetcher gets no account capabilities or ambient Git credentials. Rehearsal, live Apply and all descendants of those offline commands have no network access. Frozen Git inputs are replayed over file transport with canonical URLs preserved in the member.

Install batches hold the global lock for one step at a time. Each fresh acknowledgment is checked against the sealed review and the last verified checkpoint. An edit from another Ornetic writer, a Codex-specific enablement change, a competing install or an externally refreshed source can invalidate the rest of a batch. The supervisor keeps the inherited lock open across caller loss and enforces its own deadline. Recovery reads evidence without running Codex or retrying a command.

## Reading a receipt

- **Applied and verified** describes a specific footprint at an observation time. Codex can change it again when a session starts.
- **Superseded** requires independent evidence that a different complete revision is permitted by that same source and ref. An unavailable independent witness leaves the marketplace held for verification. Being in the same repository is insufficient.
- **Partial/unexpected** and **unresolved** retain per-plugin observations and hold the member. A later clean command, an empty update response, or another writer's healthy refresh cannot erase a known incident.
- If an account folder disappears or is replaced, recovery keeps the incident under its original physical account ID. The Plugins page and CLI list it separately. Files in a replacement folder cannot prove what happened to the original.
- An authenticated checkpoint preserves the last journal event if its complete line is lost. A larger gap stops every Codex writer until the history can be verified.
- Acknowledgment applies to the selected member and the exact displayed incident IDs and evidence. It cannot repair a package, clear missing proof, or revive an old plan.

## Reproducing the checks

From this checkout run:

~~~sh
scripts/test.sh --plugin-integration --codex-plugin-integration
.build/debug/ProfileDeck pdctl plugins --codex --demo
.build/debug/ProfileDeck snapshot artifacts/codex-plugin-sync --codex-plugins
~~~

The native Codex checks use disposable account folders and local synthetic Git origins. They cover repository roots, relative package directories, typed local entries, full-SHA external subdirectories, an executable and an internal link, incoming hook/MCP disclosures, same-version changes and upstream movement after review. Other fixtures check read/write and loopback canaries, commit pins versus moving sources at startup, disabled siblings, a native partial upgrade, recovery before readback, parent/worker loss, timeout and the legacy lock. The six-row demo uses fictional account state.

One end-to-end fixture follows the same Claude list from two distinct Codex account folders. It reviews and adds each marketplace, verifies that the add installs nothing, then separately installs `emil@emil-design` and `pstack@cursor-plugins`. Pstack’s two ignored Claude agents appear in the review. The other Cursor entry stays uninstalled, and the other account’s files stay byte-identical while its neighbor is being changed. A separate fixture moves a relative package and advances an external pin; the review shows both the previous and incoming source.

On December 5, 2026, the combined check passed 843 Swift tests (826 in the main run and 17 in the Codex plugin run), 23,128 off-screen UI checks across 19 scenarios, and the native CLI and supervisor checks. The ad hoc signed debug bundle passed signature verification and rendered the six-entry CLI demo.

Unqualified paths remain available only through Codex itself: private or credentialed origins, arbitrary local marketplaces, unpinned external packages, ambiguous providers or unrecognized declarations, modified/unsafe checkouts, and unsupported CLI or helper builds. Production GitHub transport is not exercised by the offline acceptance suite. Neither automatic writer is available on ordinary shared homes. No signed-in account or installed application is required or changed by these checks.
