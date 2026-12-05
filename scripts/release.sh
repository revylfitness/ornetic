#!/bin/zsh
# Create, notarize and verify the files for a public GitHub release.
set -euo pipefail
cd "${0:A:h}/.."
if (( $# != 2 )); then print -u2 'Usage: scripts/release.sh VERSION BUILD'; exit 2; fi
release_version=$1 build_number=$2
[[ "$release_version" =~ '^[0-9]+[.][0-9]+[.][0-9]+$' && "$build_number" =~ '^[1-9][0-9]*$' ]] || { print -u2 'Expected numeric VERSION and BUILD'; exit 2; }
[[ -z "$(git status --porcelain --untracked-files=normal)" ]] || { print -u2 'Commit the release inputs first.'; exit 1; }
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  auth=(--keychain-profile "$NOTARY_PROFILE")
else
  : "${NOTARY_KEY_FILE:?Set NOTARY_PROFILE or supply an App Store Connect API key path, ID and issuer}"
  : "${NOTARY_KEY_ID:?Set the App Store Connect key ID}"
  : "${NOTARY_ISSUER_ID:?Set the App Store Connect issuer ID}"
  auth=(--key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
fi
export PD_SIGN_IDENTITY=${PD_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '$2 ~ /^Developer ID Application:/ && !found {print $2; found=1}')}
[[ "$PD_SIGN_IDENTITY" == 'Developer ID Application: '* ]] || { print -u2 'Developer ID Application identity required.'; exit 1; }
out="$PWD/build/releases/$release_version"
[[ ! -e "$out" ]] || { print -u2 "Release output already exists: $out"; exit 1; }
mkdir -p build/releases
work=$(mktemp -d "$PWD/build/releases/.pack.XXXXXXXX")
print -- "Packaging in $work"
# On failure, keep the private work folder, submission IDs and Apple diagnostics for investigation.
notarize() {
  local artifact=$1 receipt=$2 job
  xcrun notarytool submit "$artifact" "${auth[@]}" --output-format json > "$work/$receipt.json"
  job=$(plutil -extract id raw -o - "$work/$receipt.json")
  print -- "Submitted ${artifact:t} ($job)"
  if ! xcrun notarytool wait "$job" "${auth[@]}" --timeout 45m --output-format json > "$work/$receipt-result.json" ||
     [[ $(plutil -extract status raw -o - "$work/$receipt-result.json") != Accepted ]]; then
    xcrun notarytool log "$job" "${auth[@]}" "$work/$receipt-log.json" || true
    print -u2 -- "Notarization did not report Accepted; see $work/$receipt-result.json"; return 1
  fi
}
scripts/bundle.sh --distribution "$release_version" "$build_number"
app="$work/image/Ornetic.app"
mkdir -p "$work/image" "$work/assets"
ditto build/Ornetic.app "$app"
for binary in "$app/Contents/MacOS/ProfileDeck" "$app"/Contents/Library/Helpers/*; do
  lipo "$binary" -verify_arch arm64
  codesign --verify --strict "$binary"
  sig=$(codesign -dvvv "$binary" 2>&1)
  [[ "$sig" == *"Authority=$PD_SIGN_IDENTITY"* && "$sig" == *"Timestamp="* && "$sig" == *"(runtime)"* ]] || { print -u2 "Invalid release signature: ${binary:t}"; exit 1; }
done
ditto -c -k --keepParent "$app" "$work/to-notarize.zip"
notarize "$work/to-notarize.zip" app
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl -a -vv --type execute "$app"
ditto -c -k --keepParent "$app" "$work/assets/Ornetic.zip"
ln -s /Applications "$work/image/Applications"
dmg="$work/assets/Ornetic.dmg"
hdiutil create -quiet -volname Ornetic -srcfolder "$work/image" -fs HFS+ -format UDZO -imagekey zlib-level=9 "$dmg"
codesign --force --timestamp --sign "$PD_SIGN_IDENTITY" "$dmg"
notarize "$dmg" dmg
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
hdiutil verify -quiet "$dmg"
spctl -a -vv --type open --context context:primary-signature "$dmg"
ditto -x -k "$work/assets/Ornetic.zip" "$work/unzip"
codesign --verify --strict --deep "$work/unzip/Ornetic.app"
xcrun stapler validate "$work/unzip/Ornetic.app"
(cd "$work/assets" && shasum -a 256 Ornetic.dmg Ornetic.zip > SHA256SUMS)
mv "$work/assets" "$out"
print -- "Verified release: $out"
