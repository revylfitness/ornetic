# Experimental Local API

The gateway is optional. Production migration from EasyCLIProxyAPI is not qualified. See [compatibility](compatibility.md), [preflight](preflight.md) and [what would be required to retire Easy](retiring-easy.md).

For a non-disruptive look, open the signed build from `build/Ornetic.app`. In **Local API → Review EasyCLIProxyAPI Import → Inspect This Mac**, Ornetic reads the Easy configuration and shows the listener owner, active connections, account counts and key relationships. **Test on a Spare Port** then runs the bundled worker against temporary accounts and a local provider stub. It does not copy a real provider credential, register a login item, change a saved hub/profile or send a paid request. Unknown active settings and an unproved ownership handoff keep the switch unavailable. Keep Easy installed and serving.

**Review settings** expands the individual source fields that cannot yet be carried over. Inactive features with recognized neutral settings do not produce a warning; unknown nested fields still block a switch. The preview names only known schema fields, never an untrusted setting name or value. The importer carries the v8 server ID, global and account-specific cooldown settings, and all three global retry settings into the staged copy.

With cooldowns disabled globally and no enabled account opting back in, `routing.retry.request-retry` supports **0–3 additional rounds**. For example, with three eligible Claude accounts, no per-round cap, and three extra rounds, an ordinary HTTP 429 can cause up to 12 upstream attempts for one request. Success stops the sequence immediately. `max-retry-credentials` limits distinct accounts per round; zero means all eligible accounts. `max-retry-interval` is preserved, and zero still permits immediate retries. A positive round count combined with active cooling, a per-account retry rule, or a round count outside the supported range still needs review. The [compatibility ledger](compatibility.md) describes exactly which responses were compared.

A v8 import preserves the request size limit and downstream compression. A positive byte limit applies before and after gzip/zstd decoding; zero means no configured limit. Ornetic can serve the verified cached management page offline and honors the saved usage queue retention. Reading either management queue consumes its entries. Durable activity is separate. For existing Easy reports, the private client IDs in these new notifications differ from the original key identities.

To inspect **history without draining the queue**, run the signed app executable with `pdctl gateway inspect-history`. It reports event and token totals and unresolved inbox counts from a single read-only SQLite transaction. This is an inspection; it does not stage an archive or mark a handoff complete.

**T3 Code Hub** opens directly or through **Connect an App → T3 Code**. The usage side mirrors **T3 Settings → Providers → Usage providers → Add hub**: base URL, management key and optional label. A retained verifier cannot be copied as a key. The model side shows each profile’s actual directory, saved endpoint, model, protocol and reasoning effort when available. T3 needs both a usage hub and a CLI model route to use both capabilities. A remote T3 environment needs the private HTTPS URL reachable from its server, including any deployment prefix. A saved URL, a successful quota reading and a completed model turn are separate events.

On a new installation, explicit **Set Up** registers the per-user supervisor; the app’s own **Open at login** preference is separate. The worker binds IPv4 loopback only. When Easy is installed, new setup chooses a different port. Creating a new app key, revealing a retained plaintext key, and adding a new management key are explicit actions. Viewing a sheet issues no key. OAuth browser sign-in accepts a registered public client ID for the chosen provider: after authorization paste the full redirected address. The supervisor checks its state, expiry and exact redirect before exchange. A lost refresh response quarantines the grant; do not retry the old token. Native sign-in does not open the CLI’s login store.

**Service Settings → Manage Other Instances** is a separate tool for an existing v8 CPA server. Use its exact HTTPS base or an explicit local loopback URL and its own key. Configuration writes require the selected server identity, the persisted matching server ID and the strong ETag from the last read. A conflict keeps the draft. Remote failure never changes the local instance.

By default there is no prompt or response logging. If request activity is enabled, the worker saves encrypted outcome, routing and provider-reported token counts in its private database. A shared key cannot identify which app sent a request. Unknown token counts remain unknown. The UI reads a recent window; older entries remain in the database. The Local API vault is separate from Shared Setup backups.

**Local recovery.** `pdctl gateway inspect` inspects Easy without sending traffic. `pdctl gateway status` reads the signed supervisor. If a future verified handoff has already armed a local recovery manifest, `pdctl gateway restore` enters the same reconciliation path as the watchdog. It checks the original binary, exact instance, recorded startup policy and non-billable authenticated readiness before reporting restoration. If the normal app was lost after setup, the separately retained signed command is:

```sh
"$HOME/Library/Application Support/ProfileDeck/Gateway/rescue/OrneticGatewayRescue" --restore
```

A foreign port owner, locked Keychain, unexpected source edit, missing manifest or unresolved provider rotation needs attention. Keep both apps and the protected data; never evict the other process, delete a journal, or re-import an old grant to force a retry. Stopping an ordinary Ornetic worker is independent of restoring an incumbent.

**Build and repeat the isolated checks** on macOS with the matching Xcode SDK and an Apple Development signing identity:

```sh
swift build -j 8
scripts/test.sh
scripts/bundle.sh
python3 scripts/gateway/verify.py \
  --reference "/path/to/the/pinned/8.1.6/cli-proxy-api" \
  --core-source "/path/to/the/pinned/8.1.6/source" \
  --easy-source "/path/to/EasyCLIProxyAPI-0.3.120" \
  --panel "/path/to/v1.29.5/management.html" \
  --t3 "/path/to/the/pinned/t3code/checkout"
```

To repeat just the retry comparison after `swift build`, run:

```sh
python3 scripts/gateway/retry_rehearsal.py --reference "/path/to/the/pinned/8.1.6/cli-proxy-api"
```

This check hashes a temporary copy of the reference executable, imports fictional accounts into a temporary Ornetic vault, and gives both gateways the same loopback provider. It does not need T3 or a provider login.

The pricing comparison compiles the checked 0.3.120 Rust lookup and uses the same saved prices and bundled catalog on both engines. The WebSocket comparison uses the pinned T3 checkout’s locked ws package. Run `pdctl gateway inspect-history --by-key` for counts and a local cost estimate; identities are never printed. An estimate is not an invoice.

The wire rehearsal uses the independent `zstd` command to generate fixtures and check decoded bytes. The signed app uses its pinned library and macOS zlib. The panel path defaults to `static/management.html` next to the reference executable. For the T3 replay, install the checkout’s locked pnpm dependencies first. Use a T3-supported Node on PATH. The harness places a temporary test beside the exact adapter and removes it; tests never change the installed T3 application. It verifies the reference executable hash and both CLI versions, blocks non-fixture network access for the client/reference subprocesses, and starts Swift workers only in temporary stores on spare loopback ports. The build manifest identifies source and signed helpers; `verify.py` writes per-check receipts. The upstream reference executables, its OAuth identities and development fixture builder are not in the shipping app.

The same-generation rehearsal starts T3’s real usage-source service against a fictional incumbent, waits for its automatic startup read to finish, and then points the unchanged fixture address at the provisional signed worker. One refresh must yield the four fresh readings under the original source ID. The installed CLIs then each produce one terminal reply in isolated homes. The worker separately records the provider-returned model, protocol, account index, requested effort and generation before the driver can confirm or commit. The credential recovery rehearsal compiles a test overlay against the pinned Go source and reads the Swift-exported fictional credential/receipt with networking denied. Go module dependencies are needed for compilation; the reference reader is not part of Ornetic.

There is a separate [real login and Keychain rehearsal](macos-login.md). It remains open until the six observations from a disposable Mac verify against the signed candidate.

The installer verifies the app and nested identities, stages a same-volume exchange, retains the previous signed app and a protected data copy, and restores the previous bundle if the candidate fails its read-only post-install checks. It refuses to upgrade a loaded production supervisor or an existing live handoff. The install rehearsal uses a scratch Applications directory, never the user’s installed Ornetic. It is not a real macOS logout, Keychain unlock, launchd registration or pilot-to-release migration.
