#!/bin/zsh
# The check of a built app: the link helper a Claude Code login needs is inside the app where the app looks for
# it, it is signed as that app's own helper, and the app finds it from inside the app and not from the build
# folder.
#
#   zsh scripts/packaging-test.zsh "build/Ornetic Debug.app"
#   zsh scripts/packaging-test.zsh build/Ornetic.app release
#
# The second word names the build the app was made from, "debug" or "release". Left out, it is "debug" for an
# app whose signed name ends in ".debug" and "release" for any other.
#
# It is not a step of scripts/test.sh, because it needs a signed app from scripts/bundle.sh. It opens no window
# and reads no data: the app's program is only asked where its helper is, which it answers before anything of
# the app starts. Prints one line per check, and exits 1 when any check failed or could not be made.
set -u
if (( $# < 1 || $# > 2 )) || [[ -z "$1" ]] || { (( $# == 2 )) && [[ "$2" != debug && "$2" != release ]]; }; then
  print -u2 'usage: zsh scripts/packaging-test.zsh <app> [debug|release]'; exit 1
fi
app=${1:a}
config=${2:-}
cd "${0:A:h}/.." || exit 1
program="$app/Contents/MacOS/ProfileDeck"
helper="$app/Contents/Library/Helpers/OrneticLinkRelay"
failed=()
good() { print -r -- "ok    $1" }
bad() { print -r -- "FAIL  $1"; failed+=("$1") }

# One value of what codesign says about a signed thing, as "Identifier" or "TeamIdentifier". Nothing when
# codesign could not read it.
signed_as() {
  local out
  out=$(codesign --display --verbose=2 "$2" 2>&1) || return 1
  print -r -- "$out" | awk -F= -v key="$1" '$1 == key { print substr($0, length(key) + 2); found = 1; exit } END { exit !found }'
}

# 1. Both are plain files this user may run, and neither is a link: the app accepts no other helper.
for f in "$program" "$helper"; do
  if [[ -L "$f" ]]; then bad "${f#$app/} is a link"
  elif [[ ! -f "$f" ]]; then bad "${f#$app/} is not there"
  elif [[ ! -x "$f" ]]; then bad "${f#$app/} cannot be run"
  else good "${f#$app/} is a plain file that can be run"
  fi
done

# 2. The helper and the app are signed, by the same team, and the helper under the app's own name for it.
if out=$(codesign --verify --strict "$helper" 2>&1); then good "the helper's signature holds"
else bad "the helper's signature does not hold: $out"; fi
if out=$(codesign --verify --strict --deep "$app" 2>&1); then good "the app's signature holds, with everything in it"
else bad "the app's signature does not hold: $out"; fi
app_id=$(signed_as Identifier "$app"); app_team=$(signed_as TeamIdentifier "$app")
helper_id=$(signed_as Identifier "$helper"); helper_team=$(signed_as TeamIdentifier "$helper")
if [[ -z "$app_id" || -z "$helper_id" ]]; then bad "the signed names could not be read"
elif [[ "$helper_id" != "$app_id.login-relay" ]]; then bad "the helper is signed as $helper_id, not $app_id.login-relay"
else good "the helper is signed as $helper_id"
fi
if [[ -z "$app_team" || -z "$helper_team" ]]; then bad "the signing team could not be read"
elif [[ "$app_team" == 'not set' || "$helper_team" == 'not set' ]]; then bad "no signing team (app: $app_team, helper: $helper_team)"
elif [[ "$helper_team" != "$app_team" ]]; then bad "the helper's team is $helper_team, the app's is $app_team"
else good "the helper and the app are signed by the same team"
fi

# 3. The helper inside the app runs: handed nothing, it sends nothing, says nothing and ends as if all went well.
if [[ -f "$helper" && -x "$helper" && ! -L "$helper" ]]; then
  out=$("$helper" 2>&1); rc=$?
  if (( rc != 0 )) || [[ -n "$out" ]]; then bad "the helper handed nothing ended with $rc and said: $out"
  else good "the helper runs from inside the app"
  fi
else
  bad "the helper could not be run"
fi

# 4. The app's own rule finds that helper from inside the app.
if [[ -f "$program" && -x "$program" && ! -L "$program" ]]; then
  out=$("$program" uitest link-helper 2>&1); rc=$?
  if (( rc != 0 )); then bad "the app found no helper (exit $rc): $out"
  elif [[ "$out" != "$helper" ]]; then bad "the app named another place: $out"
  else good "the app finds the helper inside itself"
  fi
else
  bad "the app's program could not be asked"
fi

# 5. The program in the build folder that the app was made from finds none, so the answer above came from
# where the app sits.
if [[ -z "$config" ]]; then
  if [[ -z "$app_id" ]]; then config=''
  elif [[ "$app_id" == *.debug ]]; then config=debug
  else config=release
  fi
fi
loose=".build/$config/ProfileDeck"
if [[ -z "$config" ]]; then bad "the build the app was made from is not known"
elif [[ ! -f "$loose" || ! -x "$loose" ]]; then bad "$loose is not there to compare with"
else
  out=$("${loose:a}" uitest link-helper 2>&1); rc=$?
  if (( rc != 1 )) || [[ -n "$out" ]]; then bad "$loose ended with $rc and said: $out"
  else good "$loose finds no helper"
  fi
fi

if (( ${#failed} )); then print -r -- "Packaging checks FAILED: ${#failed}"; exit 1; fi
print -r -- "Packaging checks passed."
