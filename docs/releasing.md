# Publishing a Mac release

Use a clean checkout on Apple silicon with Xcode 27.0, a Developer ID Application identity, and an Apple notarization credential for the same team. Keep release credentials out of the checkout. The public CI workflow runs the tests and checks packaging with an ad hoc signature. Only locally signed, notarized distribution builds are published.

1. Run `scripts/test.sh`. Use the native Codex qualification checks when changing the supported CLI, plugin writer, or supervisor.
2. Set `NOTARY_PROFILE` to a saved notarytool Keychain profile, or supply `NOTARY_KEY_FILE`, `NOTARY_KEY_ID`, and `NOTARY_ISSUER_ID`. If more than one Developer ID is installed, select the certificate by its full name with `PD_SIGN_IDENTITY`.
3. From a clean release commit run, for example, `scripts/release.sh 1.0.0 1`. Use a distinct, increasing integer for the bundle build number. The script signs the four helpers before sealing their hashes in the app, checks signatures, notarizes and staples the app, creates the ZIP and disk image, then notarizes and staples the disk image. It verifies both packages before producing `build/releases/1.0.0/`. A failed submission keeps its Apple receipt in the private build directory.
4. Tag the same commit, attach `Ornetic.dmg`, `Ornetic.zip` and `SHA256SUMS` to a draft GitHub release, verify the draft asset digests, then publish. Check the download and website while signed out. Ornetic has no automatic app updater.

The bundle identifier remains `dev.local.profiledeck` so existing installations keep their identity.
