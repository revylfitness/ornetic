#!/bin/zsh
# Everything that must pass before a commit. Exits non-zero if any check fails.
#   scripts/test.sh                 unit tests, build stamp, off-screen UI test, pdctl smoke tests, old-code, leftover and Codex safety checks,
#                                   and the source guards with their seeded tests
#   scripts/test.sh --integration   also runs the real claude CLI against throwaway folders
#   scripts/test.sh --plugin-integration
#                                   also runs plugin sync against the real claude, with HOME, every account folder,
#                                   the app data folder and every working folder inside one throwaway root
#   scripts/test.sh --codex-plugin-integration
#                                   also qualifies the signed helper and native Codex operations in disposable homes
#   scripts/test.sh --grok-plugin-integration
#                                   also runs the offline Grok Build plugin CLI contract in disposable homes
# Nothing here touches your real accounts, mouse or focus.
set -uo pipefail
cd "${0:A:h}/.."
for flag in "$@"; do
  case "$flag" in
    --integration) export PD_INTEGRATION=1 ;;
    --plugin-integration) export PD_PLUGIN_INTEGRATION=1 ;;
    --codex-plugin-integration) export PD_CODEX_PLUGIN_INTEGRATION=1 ;;
    --grok-plugin-integration) export PD_GROK_PLUGIN_INTEGRATION=1 ;;
    *) print -u2 -- "Unknown check: $flag"; exit 2 ;;
  esac
done
mkdir -p .build
failed=()
step() { print -P "%B== $1%b" }
strip() { sed 's/\x1b\[[0-9;]*m//g' }
source scripts/sdk-check.zsh
source scripts/guards.zsh

swift_checks() {
  local label=$1 logfile=$2
  shift 2
  step "$label"
  swift test "$@" 2>&1 | strip > "$logfile"
  local result_code=$?
  grep -E "error:|recorded an issue|Test run with|failed after" "$logfile"
  (( result_code == 0 )) || failed+=("$label (exit $result_code)")
}
if [[ "${PD_CODEX_PLUGIN_INTEGRATION:-0}" == "1" ]]; then
  # Native rehearsals start several Git/Codex processes. Keep them out of the same Swift test
  # process as the legacy lock and process-group timing checks; each test still runs once.
  swift_checks "swift test" .build/test.log --skip CodexPlugin
  swift_checks "Codex plugin Swift integration" .build/codex-plugin-tests.log --filter CodexPlugin
else
  swift_checks "swift test" .build/test.log
fi

step "build"
if ! swift build -q > .build/verify-build.log 2>&1; then tail -18 .build/verify-build.log; failed+=("build"); fi
bin=.build/debug/ProfileDeck

step "build stamp"
sdk_ok $bin || failed+=("build stamp")

step "uitest (off-screen)"
$bin uitest
rc=$?
(( rc == 0 )) || failed+=("uitest (exit $rc)")

step "pdctl status --demo"
out=$($bin pdctl status --demo 2>&1); rc=$?
print -r -- "$out"
if (( rc != 0 )) || [[ -z "$out" ]]; then failed+=("pdctl status (exit $rc)"); fi

step "pdctl plugins --demo"
out=$($bin pdctl plugins --demo 2>&1); rc=$?
print -r -- "$out"
if (( rc != 0 )) || [[ -z "$out" ]]; then failed+=("pdctl plugins (exit $rc)"); fi

step "pdctl plugins --codex --demo"
out=$($bin pdctl plugins --codex --demo 2>&1); rc=$?
print -r -- "$out"
if (( rc != 0 )) || [[ "$out" != *"pstack@cursor-plugins"* || "$out" != *"status unknown"* ]]; then failed+=("Codex plugin demo"); fi

step "pdctl plugins --grok --demo"
out=$($bin pdctl plugins --grok --demo 2>&1); rc=$?
print -r -- "$out"
if (( rc != 0 )) || [[ "$out" != *"expo@claude-plugins-official"* || "$out" != *"Already loaded from Claude."* ]]; then failed+=("Grok plugin demo"); fi

step "pdctl login-gate with nothing to check"
# The check a Terminal login runs first is reached in the real program, and refuses when it is handed nothing.
out=$($bin pdctl login-gate 2>&1); rc=$?
print -r -- "$out"
if (( rc == 0 )) || [[ "$out" != "Ornetic: this login could not be checked. Nothing was started. Press Log In again in Ornetic." ]]; then failed+=("pdctl login-gate (exit $rc)"); fi

step "link relay with nothing to pass on"
# The program a login's tool opens its link with is built, and handed nothing it sends nothing, says nothing
# and still ends as if all went well.
out=$(.build/debug/OrneticLinkRelay 2>&1); rc=$?
[[ -n "$out" ]] && print -r -- "$out"
if (( rc != 0 )) || [[ -n "$out" ]]; then failed+=("link relay (exit $rc)"); fi

step "no link helper outside an app"
# The program in the build folder sits in no app, so it has no link helper and says so by ending with 1 and
# no words. scripts/packaging-test.zsh asks a built app the same thing and expects the helper inside it.
out=$($bin uitest link-helper 2>&1); rc=$?
[[ -n "$out" ]] && print -r -- "$out"
if (( rc != 1 )) || [[ -n "$out" ]]; then failed+=("link helper outside an app (exit $rc)"); fi

step "old sidebar code is gone"
old=$(grep -rlwE "DriftView|CatalogView|SetsView|LinksView|PluginsView|SecretsView|FindingsView|PlanPreviewSheet|AccountSheet|ToastState|undoLast" Sources/ProfileDeck Sources/ProfileDeckUI 2>/dev/null)
if [[ -n "$old" ]]; then print -r -- "$old"; failed+=("old code still present"); fi

step "no trial leftovers"
# Switches and helpers from the layout trial that must never ship.
left=$(grep -rnE 'PD_DUMP|PD_DIV|PD_SOFT|DBG|quiet\(' Sources 2>/dev/null)
if [[ -n "$left" ]]; then print -r -- "$left"; failed+=("trial leftovers"); fi

step "Codex safety"
# Codex's login file is named in one place, Claude's only in the list of files never linked; Ornetic never
# logs anyone out, never lists Codex's servers, passes "login" only to open Log In in Terminal, and the Codex
# code never runs anything that prints (its one check runs with output thrown away). Each check is a guard in
# scripts/guards.zsh, which fails as well when its own search could not be run; the "login" argument has one
# counted exception there.
codex_bad=()
hit=$(guard_codex_login_file) || codex_bad+=("auth.json outside LoginFile.swift: $hit")
hit=$(guard_claude_login_file) || codex_bad+=(".credentials.json outside Links.swift: $hit")
hit=$(guard_no_log_out) || codex_bad+=("log out: $hit")
hit=$(guard_no_mcp_list) || codex_bad+=("mcp list: $hit")
hit=$(guard_login_argument) || codex_bad+=("login argument outside SystemActions.swift: $hit")
hit=$(guard_codex_no_output) || codex_bad+=("output read in Codex code: $hit")
hit=$(guard_grok_no_output) || codex_bad+=("output read in Grok code: $hit")
if (( ${#codex_bad} )); then print -rl -- "${codex_bad[@]}"; failed+=("Codex safety"); fi

step "launch scripts hold only quoted values"
# Scripts for Terminal and the commands in ~/.local/bin take nothing but fixed text and quoted values.
out=$(guard_launcher_quoting) || { print -r -- "$out"; failed+=("launch script quoting"); }

step "the login link and code are never logged"
# No file of the in-app login writes to a log, the terminal or a crash report, itself or through a function
# or a value that another file builds around such a write.
out=$(guard_login_no_logging) || { print -r -- "$out"; failed+=("login logging"); }

step "login pieces stay in their own files"
# The lock file's name stands only in the file that takes the lock, the variable that tells a tool how to
# open a link only in the file that builds a login's environment, and the call that starts a login's tool
# only in the login's runner. No file of the login, and none of the program that passes its link on, names
# the clipboard. These searches read the files under Sources and follow no link, so nothing there is one.
# The system's private login window is named only in the one file that opens it, and no file names a web
# view, so a login page is never shown in a window that Ornetic could read from.
# The function that gives the link's address is named only where the link is kept and in the file that opens
# the browser window; the one that gives the code's characters only where the code is kept and in the login
# window, which draws them.
out=$(guard_login_lock_name) || { print -r -- "$out"; failed+=("login lock name"); }
out=$(guard_login_browser_name) || { print -r -- "$out"; failed+=("login link variable"); }
out=$(guard_login_stream_call) || { print -r -- "$out"; failed+=("login start call"); }
out=$(guard_login_no_clipboard) || { print -r -- "$out"; failed+=("login clipboard"); }
out=$(guard_sources_no_links) || { print -r -- "$out"; failed+=("links under Sources"); }
out=$(guard_login_session_file) || { print -r -- "$out"; failed+=("login session file"); }
out=$(guard_no_web_view) || { print -r -- "$out"; failed+=("web view"); }
out=$(guard_login_hand_over) || { print -r -- "$out"; failed+=("login link and code hand-over"); }

step "guards catch a seeded line"
# Each guard in scripts/guards.zsh must fail on a throwaway copy of Sources with one forbidden line added.
zsh scripts/guard-tests.zsh || failed+=("guard tests")

step "menu bar in one place"
# The status item is made in one file, which the app delegate reaches only when MenuBarGate allows it.
hit=$(grep -rl 'NSStatusBar' Sources)
[[ "$hit" == "Sources/ProfileDeckUI/MenuBar/MenuBarController.swift" ]] || { print -r -- "NSStatusBar in: ${hit:-nowhere}"; failed+=("NSStatusBar outside MenuBarController.swift"); }
# Notifications are touched in one file, which the app reaches only when NoticeGate allows it.
hit=$(grep -rlE 'UNUserNotificationCenter|import UserNotifications' Sources)
[[ "$hit" == "Sources/ProfileDeckUI/MenuBar/SystemNotifier.swift" ]] || { print -r -- "notifications in: ${hit:-nowhere}"; failed+=("notifications outside SystemNotifier.swift"); }
# Login items are touched in one file, which the app reaches only when LoginGate allows it.
hit=$(grep -rlE 'SMAppService|import ServiceManagement' Sources)
[[ "$hit" == "Sources/ProfileDeckUI/App/LoginItem.swift" ]] || { print -r -- "login items in: ${hit:-nowhere}"; failed+=("login items outside LoginItem.swift"); }

if [[ "${PD_CODEX_PLUGIN_INTEGRATION:-0}" == "1" ]]; then
  step "Codex plugin contract (offline, disposable accounts)"
  /usr/bin/python3 scripts/codex-plugin-supervisor-contract.py .build/debug/OrneticPluginSupervisor || failed+=("Codex plugin supervisor")
  /usr/bin/python3 scripts/codex-plugin-contract.py || failed+=("Codex plugin contract")
fi

if [[ "${PD_GROK_PLUGIN_INTEGRATION:-0}" == "1" ]]; then
  step "Grok Build plugin contract (offline, disposable accounts)"
  /usr/bin/python3 scripts/grok-plugin-contract.py || failed+=("Grok Build plugin contract")
fi

if (( ${#failed} )); then
  print -P "%F{red}FAILED:%f ${(j:, :)failed}"
  exit 1
fi
print -P "%F{green}All checks passed.%f"
