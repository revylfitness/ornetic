# Source-text guards with a seeded test each. Sourced by scripts/test.sh, which runs them on the tree, and by
# scripts/guard-tests.zsh, which proves that each one fails once a forbidden line is added to a throwaway copy.
#
# A guard works on the folder it is run in. It prints what it found and returns 0 when clean, 1 when not.
# A guard that cannot read what it checks, or whose search itself errors, returns 1 as well.

# "login" is passed as an argument only in SystemActions.swift (Log In opens in Terminal from there).
# One counted exception: the Local API's quota reader may hold exactly one such line. A second one there fails.
guard_login_argument() {
  local hit rc quota_file='^Sources/GatewayRuntime/QuotaFetcher.swift:'
  hit=$(grep -rnE '"login"([^:]|$)' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -v '^Sources/ProfileDeckUI/Model/SystemActions.swift:')
  if (( $(print -r -- "$hit" | grep -c "$quota_file") <= 1 )); then hit=$(print -r -- "$hit" | grep -v "$quota_file"); fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Launcher.swift writes the scripts Terminal runs and the commands in ~/.local/bin. Nothing but fixed text and
# quoted values may reach them, so an account's name, a folder or an argument can never add a line or a command.
# The file builds every script with ShellText: fixed text is a StaticString (the compiler refuses anything else),
# and every other value goes through word() or words(), which quote it. This guard closes the ways around that:
#   - no string interpolation anywhere in the file
#   - an account's name only as word(identity.displayName)
#   - finished shell text is only ever returned, never added to
#   - a line break or a multi-line string only inside fixed()
guard_launcher_quoting() {
  local file=Sources/ProfileKit/Launch/Launcher.swift line found=0
  local -i n=0
  local -a lines why
  [[ -f $file && -r $file ]] || { print -r -- "cannot read $file"; return 1 }
  lines=("${(@f)$(<$file)}")
  (( ${#lines} > 1 )) || { print -r -- "$file is empty"; return 1 }
  for line in "${lines[@]}"; do
    n+=1
    why=()
    [[ $line == *'\('* ]] && why+=("a value written into text")
    [[ ${line//word\(identity.displayName\)/} == *displayName* ]] && why+=("an account's name outside a quoted value")
    [[ $line == *'.text'* && $line != '        return s.text' ]] && why+=("finished shell text is used, not just returned")
    [[ ( $line == *'\n'* || $line == *'"""'* ) && $line != *'fixed('* ]] && why+=("shell text built outside fixed()")
    if (( ${#why} )); then print -r -- "$file:$n: ${(j:; :)why}: $line"; found=1; fi
  done
  return $found
}
