# Sourced by test.sh and bundle.sh.
# sdk_ok <binary>: succeeds when every SDK stamp in the binary is 26.0 or later. macOS draws an app stamped for
# an older SDK with the old controls, so a build that lost its stamp must not pass the tests or be bundled.
sdk_ok() {
  local out s; local -a sdks
  out=$(xcrun vtool -show-build "$1" 2>&1) || { print -r -- "$out"; return 1 }
  sdks=(${(f)"$(print -r -- "$out" | awk '$1 == "sdk" { print $2 }')"})
  (( ${#sdks} )) || { print -r -- "no SDK stamp in $1"; return 1 }
  for s in $sdks; do
    [[ $s == <26->.* || $s == <26-> ]] || { print -r -- "$1 is stamped sdk $s; needs 26.0 or later"; return 1 }
  done
  print -r -- "sdk ${(j:, :)sdks}"
}
