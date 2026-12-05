#!/bin/zsh
# Installs Ornetic to ~/Applications and links the `pdctl` command into ~/.local/bin.
# If Ornetic is running, it's asked to quit first (it finishes any change it's writing), and afterwards it's
# started again in the menu bar without taking focus. If it hasn't quit within 30 s, nothing is installed.
#   --shims   also install claude-<profile> commands for every profile
set -euo pipefail
cd "${0:A:h}/.."

[[ -d "build/Ornetic.app" ]] || scripts/bundle.sh

id=dev.local.profiledeck
dest="$HOME/Applications/Ornetic.app"
legacy="$HOME/Applications/Profile Deck.app"
mkdir -p "$HOME/Applications" "$HOME/.local/bin"

# Keep the existing identifier and executable name so Keychain access, login items and pdctl survive the rename.
codesign --verify --strict "build/Ornetic.app"
for app in "$dest" "$legacy"; do
  if [[ -e "$app" || -L "$app" ]]; then
    installed_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)
    if [[ -L "$app" || "$installed_id" != "$id" ]]; then
      echo "Won't replace $app: it isn't an installed copy of this app." >&2; exit 1
    fi
  fi
done

# Only the app itself is registered with macOS under this id: `pdctl` runs never count.
running() { [[ -n "$(lsappinfo find bundleid=$id 2>/dev/null)" ]] }

# An active service may be handling requests with the UI closed. Do not replace its executable.
if launchctl print "gui/$(id -u)/dev.local.profiledeck.gateway" >/dev/null 2>&1; then
  echo "The gateway supervisor is loaded. Keep the current build until a verified idle service upgrade can run." >&2; exit 1
fi
was_running=0
if running; then
  was_running=1
  echo "Quitting Ornetic…"
  osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true
  for _ in {1..60}; do running || break; sleep 0.5; done
  if running; then
    echo "Quit Ornetic first." >&2; exit 1
  fi
fi

python3 scripts/gateway/install_bundle.py "build/Ornetic.app" "$dest" "$HOME/Library/Application Support/ProfileDeck/Gateway" "$HOME/Library/Application Support/ProfileDeck/Runtime Backups"

link="$HOME/.local/bin/pdctl"
if [[ -e "$link" && ! -L "$link" ]]; then
  echo "$link exists and isn't a link; leaving it alone." >&2
else
  ln -sf "$dest/Contents/MacOS/ProfileDeck" "$link"
  echo "Linked $link"
fi

# Remove the previous name only after the new copy is installed and the command points to it.
if [[ -d "$legacy" ]]; then
  legacy_backup=$(mktemp -d "$HOME/Library/Application Support/ProfileDeck/Runtime Backups/legacy.XXXXXXXX")
  mv "$legacy" "$legacy_backup/"
  echo "Renamed Profile Deck to Ornetic."
fi

if [[ "${1:-}" == "--shims" ]]; then "$link" shims install; fi

case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo "Note: add ~/.local/bin to your PATH to use pdctl and claude-<profile>." ;; esac
echo "Installed $dest"

if (( was_running )); then
  open -g "$dest" --args --in-menu-bar
  echo "Started Ornetic again in the menu bar."
fi
