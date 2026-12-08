# Real macOS login rehearsal

**Status: not yet qualified.** On macOS 26.6.2 the first signed kit (`c239ac7ef3f3`) failed during setup: launchd passed the supervisor a bundle-relative program name and it exited before serving requests. The supervisor now resolves its actual executable path through macOS. The fixture suite exercises that launch form, but only the six console observations below qualify a candidate. Do not perform this rehearsal in the operator’s current session.

The ZIP from `python3 scripts/gateway/package_login_kit.py` contains the signed candidate and this observation procedure. Copy the ZIP and its adjacent `.sha256` file into one folder on the disposable Mac. Verify it with `shasum -a 256 -c Ornetic-login-*.sha256`, then extract it with Archive Utility. Leave the observer, its helper and `candidate.json` together. In Terminal in the disposable user's desktop, check that `python3 --version` works. Run `python3 login_rehearsal.py PHASE --port 18417` from the extracted directory for each observation; no source checkout is required.

Use an empty Apple silicon macOS 15+ console login. Copy the included Ornetic.app into `~/Applications`, open the installed copy and choose **Local API → Set Up…**. If Ornetic reports that its background service needs approval, use its **Login Items…** button, allow Ornetic in this test login, then return to finish setup. Leave Easy, T3, both CLI profiles, model keys and provider accounts out of this test. In **Service Settings**, choose a free port such as 18417 and save it **before** starting the service. Turn off the separate preference that opens the Ornetic app itself at login.

After each action below, quit the Ornetic app and run the observer with the phase from the first column. If running from source instead of the kit, use `python3 scripts/gateway/login_rehearsal.py PHASE --port 18417`. The script records observations; it never changes login items, stops services, locks Keychain, signs out or sends a model or management request. For the sign-in phases it checks the physical socket **before** asking the supervisor for status, so an XPC query cannot earn credit for starting the worker. The observer checks the signing team, all gateway helper signatures and the sealed build manifest, and the kit also checks the expected binary and manifest hashes.

| Phase | Action and expected observation |
|---|---|
| `running` | Turn on **Start Local API at login**, start the service, and quit Ornetic. The signed worker continues to own the spare port. |
| `signed-in` | Sign out of the disposable account and back in. Without opening Ornetic, wait for the listener. Both the console login and worker generation must be new. |
| `policy-off` | Turn off **Start Local API at login**, then quit Ornetic. The same worker generation must still be running. |
| `signed-in-off` | Sign out and back in again. The worker must be stopped before the status check and the saved policy must still be off. |
| `locked` | Lock **only the disposable user’s login keychain** in Keychain Access. macOS must report it locked, the signed supervisor must report a locked vault, and the port must stay vacant. |
| `unlocked` | Unlock that login keychain. macOS must report it unlocked, and the supervisor must read the same configuration on the same port without starting the service. |

The owner-only receipt file is `~/Library/Application Support/Ornetic Session Rehearsal/login-evidence.json` in that test user’s home. It records the binary hash, worker and console generations, policy, socket observations and the login keychain's lock bit as reported by macOS. The observer checks that bit before and after requesting supervisor status; it never reads keychain items. The receipt contains no credentials or account identities. The script refuses an occupied foreign port, a different build, a repeated login masquerading as a new one, or a home with existing CLI/Easy/T3 data. An incomplete sequence is not a pass.

To check the completed file on either Mac, run `python3 login_rehearsal.py --verify-receipt /path/to/login-evidence.json` from the extracted kit. This checks all six observations against the candidate, the three distinct console sessions and the same protected store before and after unlocking. The file records local observations; it is not a hardware attestation.

This is only the login gate. A successful run does not authorize a handoff or prove that the installed Easy instance can drain, restore, and keep the selected T3 environment working. Those conditions are tracked separately in the [compatibility ledger](compatibility.md).
