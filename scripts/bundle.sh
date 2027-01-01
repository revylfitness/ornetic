#!/bin/zsh
# Builds "build/Ornetic.app" (release) and signs it with a stable identity so the app's own
# Keychain items don't prompt again after every rebuild.
#
#   --debug           builds "build/Ornetic Debug.app" instead: the debug build, with its own bundle id, for
#                     live checks. It shows a menu bar icon only with PD_MENUBAR=1 and never adds a login item.
#   PD_SIGN_IDENTITY  signing identity (default: the first "Apple Development" identity)
set -euo pipefail
cd "${0:A:h}/.."
source scripts/sdk-check.zsh

# --distribution VERSION BUILD uses a Developer ID, a trusted timestamp and the
# hardened runtime. Development and CI bundles keep their separate signing mode.
config=release id=dev.local.profiledeck name="Ornetic" short_version=1.0
timestamp=--timestamp=none
dist=0
version=$(git describe --tags --always 2>/dev/null || echo dev)
case "${1:-}" in
  --distribution)
    (( $# == 3 )) || { print -u2 'Usage: bundle.sh --distribution VERSION BUILD'; exit 2; }
    short_version=$2 version=$3 dist=1 timestamp=--timestamp
    [[ "$short_version" =~ '^[0-9]+[.][0-9]+[.][0-9]+$' && "$version" =~ '^[1-9][0-9]*$' ]] || { print -u2 'Expected numeric release and build versions'; exit 2; }
    kind='Developer ID Application';;
  --debug) config=debug id=dev.local.profiledeck.debug name="Ornetic Debug" kind='Apple Development';;
  "") kind='Apple Development';;
  *) print -u2 "Unknown mode: $1"; exit 2;;
esac
identity=${PD_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' -v kind="$kind:" 'index($2,kind)==1 && !found {print $2; found=1}')}
[[ -n "$identity" ]] || { print -u2 "No $kind identity; set PD_SIGN_IDENTITY."; exit 1; }
if (( dist )) && [[ "$identity" != 'Developer ID Application: '* ]]; then
  print -u2 'Public release requires a Developer ID Application signing identity.'; exit 1
fi

flags=(-c "$config" --force-resolved-versions -j "${PD_BUILD_JOBS:-8}")
if (( dist )); then
  flags+=(-Xswiftc -file-prefix-map -Xswiftc "$PWD=." -Xswiftc -debug-prefix-map -Xswiftc "$PWD=." -Xcc "-ffile-prefix-map=$PWD=.")
fi
mkdir -p .build
swift build "${flags[@]}" > ".build/bundle-$config.log" 2>&1 || { tail -18 ".build/bundle-$config.log"; exit 1; }
bin=$(swift build -c "$config" --show-bin-path)/ProfileDeck
sdk_ok "$bin" || { echo "Not bundling: wrong SDK stamp." >&2; exit 1 }

[[ -f Resources/AppIcon.icns ]] || scripts/make-icon.sh

mkdir -p build
staging=$(mktemp -d "build/.ornetic-bundle.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/$name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/ProfileDeck"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${id}</string>
  <key>CFBundleName</key><string>${name}</string>
  <key>CFBundleDisplayName</key><string>${name}</string>
  <key>CFBundleExecutable</key><string>ProfileDeck</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${short_version}</string>
  <key>CFBundleVersion</key><string>${version}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Ornetic opens Terminal to start Claude Code, Codex or Grok Build in an account.</string>
</dict>
</plist>
PLIST

helpers="$app/Contents/Library/Helpers"
mkdir -p "$helpers"
cp "${bin:h}/OrneticPluginSupervisor" "$helpers/OrneticPluginSupervisor"
if (( dist )); then strip -S -x "$app/Contents/MacOS/ProfileDeck" "$helpers/OrneticPluginSupervisor"; fi
codesign --force --options runtime "$timestamp" --identifier "$id.plugin-supervisor" --sign "$identity" "$helpers/OrneticPluginSupervisor"
codesign --verify --strict "$helpers/OrneticPluginSupervisor"
cp "${bin:h}/OrneticLinkRelay" "$helpers/OrneticLinkRelay"
if (( dist )); then strip -S -x "$helpers/OrneticLinkRelay"; fi
codesign --force --options runtime "$timestamp" --identifier "$id.login-relay" --sign "$identity" "$helpers/OrneticLinkRelay"
codesign --verify --strict "$helpers/OrneticLinkRelay"
for product in OrneticGateway OrneticGatewaySupervisor OrneticGatewayRehearsal; do
  suffix=worker
  [[ "$product" == OrneticGatewaySupervisor ]] && suffix=supervisor
  [[ "$product" == OrneticGatewayRehearsal ]] && suffix=rehearsal
  cp "${bin:h}/$product" "$helpers/$product"
  if (( dist )); then strip -S -x "$helpers/$product"; fi
  codesign --force --options runtime "$timestamp" --identifier "$id.gateway.$suffix" --sign "$identity" "$helpers/$product"
  codesign --verify --strict "$helpers/$product"
done
if [[ "$config" == release ]]; then
  mkdir -p "$app/Contents/Library/LaunchAgents"
  cp Resources/dev.local.profiledeck.gateway.plist "$app/Contents/Library/LaunchAgents/"
fi
mkdir -p "$app/Contents/Resources/Licenses"
cp docs/local-api/LICENSE-* "$app/Contents/Resources/Licenses/"
python3 scripts/gateway/package_notices.py "$app/Contents/Resources/Licenses"
cp LICENSE THIRD_PARTY_NOTICES.md "$app/Contents/Resources/Licenses/"
mkdir -p "$app/Contents/Resources/Licenses/OpenBSD"
cp Sources/CVaporBcrypt/{bcrypt,blf}.{c,h} "$app/Contents/Resources/Licenses/OpenBSD/"
for bundle in "${bin:h}"/swift-nio*.bundle(N); do
  ditto "$bundle" "$app/Contents/Resources/${bundle:t}"
done
python3 scripts/gateway/build_manifest.py "$app"
codesign --force --options runtime "$timestamp" --identifier "$id" --sign "$identity" "$app"
codesign --verify --strict "$app"
codesign --verify --strict --deep "$app"
dest="build/$name.app"
if [[ -e "$dest" ]]; then
  prior=$(mktemp -d "build/previous-$config.XXXXXXXX")
  mv "$dest" "$prior/"
  if ! mv "$app" "$dest"; then mv "$prior/$name.app" "$dest"; exit 1; fi
else
  mv "$app" "$dest"
fi
app="$dest"
echo "Built $app"
codesign -dv "$app" 2>&1 | grep -E "^(Identifier|Authority|TeamIdentifier)=" | head -3
