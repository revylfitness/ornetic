#!/bin/zsh
# Proves the guards in scripts/guards.zsh. Each one must pass on a clean copy of Sources, and fail once one
# forbidden line is added (or the file it reads is gone). Everything happens in a throwaway copy under /private/tmp;
# the real tree is only read.
set -uo pipefail
cd "${0:A:h}/.."
source scripts/guards.zsh

root=$(mktemp -d /private/tmp/ornetic-guards-XXXXXX) || { print -u2 -- "could not make a throwaway folder"; exit 1 }
trap 'rm -rf -- "$root"' EXIT
cp -Rc Sources "$root/Sources" || { print -u2 -- "could not copy Sources"; exit 1 }

bad=()
typeset -A caught

# The guard passes on the copy as it stands.
clean() {
  local guard=$1 out
  out=$(cd "$root" && $guard 2>&1) || bad+=("$guard fails on a clean copy: $out")
}

# One line is added to a file in the copy; the guard must fail. The file is then put back as it was.
seeded() {
  local guard=$1 label=$2 file=$3 line=$4
  local -i existed=0
  [[ -e "$root/$file" ]] && existed=1
  mkdir -p "$root/${file:h}"
  print -r -- "$line" >> "$root/$file"
  if (cd "$root" && $guard) > /dev/null 2>&1; then bad+=("$guard did not catch: $label"); else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
  if (( existed )); then cp -c "$file" "$root/$file" || bad+=("could not restore $file"); else rm -f -- "$root/$file"; fi
}

# The thing the guard reads is moved away; the guard must fail. It is then moved back.
missing() {
  local guard=$1 target=$2
  mv "$root/$target" "$root/$target.away" || { bad+=("could not move $target"); return }
  if (cd "$root" && $guard) > /dev/null 2>&1; then bad+=("$guard passes when $target is missing"); else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
  mv "$root/$target.away" "$root/$target" || bad+=("could not restore $target")
}

# One piece of a file in the copy is replaced by another; the guard must fail. The file is then put back as it was.
# A piece that is not there counts as a failure too: the seeded case would prove nothing.
changed() {
  local guard=$1 label=$2 file=$3 from=$4 to=$5 text new
  text=$(<"$root/$file") || { bad+=("could not read $file"); return }
  new=${text/"$from"/$to}
  if [[ "$new" == "$text" ]]; then bad+=("$guard: nothing to change for: $label"); return; fi
  print -r -- "$new" > "$root/$file"
  if (cd "$root" && $guard) > /dev/null 2>&1; then bad+=("$guard did not catch: $label"); else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
  cp -c "$file" "$root/$file" || bad+=("could not restore $file")
}

g=guard_login_argument
clean $g
seeded $g "a second line in the quota reader" Sources/GatewayRuntime/QuotaFetcher.swift 'let again = ["login"]'
seeded $g "a line in the launcher" Sources/ProfileKit/Launch/Launcher.swift 'let args = ["auth", "login"]'
seeded $g "a line in a new Local API file" Sources/GatewayCore/Seeded.swift 'let args = ["login"]'
seeded $g "a line in a new account file" Sources/ProfileDeckUI/AccountLogin/Seeded.swift 'let args = ["login", "--device-auth"]'
# The one line allowed in the quota reader is the status question, and nothing else.
quota=Sources/GatewayRuntime/QuotaFetcher.swift
changed $g "the quota reader's line passing login on its own" $quota 'args: ["login", "--status"]' 'args: ["login"]'
changed $g "the quota reader's line with a second login on it" $quota 'args: ["login", "--status"]' 'args: ["login", "--status"] + ["login"]'
changed $g "the quota reader's line asking something else" $quota 'args: ["login", "--status"]' 'args: ["login", "--device-auth"]'
missing $g Sources
clean $g

g=guard_launcher_quoting
launcher=Sources/ProfileKit/Launch/Launcher.swift
clean $g
seeded $g "the old comment line with the account's name" $launcher '        var old = "# Opened by Ornetic for \(identity.displayName)"'
seeded $g "a slug written into text" $launcher '        let call = "pdctl env \(identity.slug)"'
seeded $g "an account's name joined to text" $launcher '        let marker = "# profile-deck shim for " + identity.displayName'
seeded $g "an account's name passed to something other than word()" $launcher '        note(identity.displayName)'
seeded $g "finished shell text with a value added" $launcher '        return s.text + identity.slug'
seeded $g "a script line built by joining text" $launcher '        let line = "cd " + cwd.path + " || exit 1\n"'
seeded $g "a multi-line string" $launcher '        let body = """'
# ShellText itself: a way to add text that is not quoted.
changed $g "word() no longer quotes" $launcher 'text += value.shellQuoted' 'text += value'
changed $g "words() no longer quotes" $launcher 'values.map(\.shellQuoted).joined' 'values.joined'
changed $g "fixed() takes any text" $launcher 'fixed(_ literal: StaticString) { text += literal.description }' 'fixed(_ literal: String) { text += literal }'
changed $g "a second fixed() that takes any text" $launcher '    init() {}' $'    init() {}\n    mutating func fixed(_ free: String) { text += free }'
changed $g "ShellText made with a starting text" $launcher '    init() {}' '    init(_ start: String = "") { text = start }'
seeded $g "a mutator added outside ShellText" $launcher '    mutating func raw(_ value: String) { text += value }'
seeded $g "ShellText extended" $launcher 'extension ShellText { func raw(_ value: String) -> String { text.appending(value) } }'
seeded $g "ShellText made from a value" $launcher '        var t = ShellText(text: cwd.path)'
seeded $g "another type standing in for ShellText" $launcher '        var s = RawText()'
# Finished text: nothing is added between ShellText and the file.
changed $g "a value added to the command file's text" $launcher 'Data(script(for: identity, cwd: cwd, env: env, extraArgs: extraArgs, selfDeleting: true).utf8)' 'Data((script(for: identity, cwd: cwd, env: env, extraArgs: extraArgs, selfDeleting: true) + identity.slug).utf8)'
changed $g "a value added to a command's text" $launcher 'Data(shimText(i, env: env).utf8)' 'Data((shimText(i, env: env) + i.slug).utf8)'
seeded $g "a script's text kept to be changed" $launcher '        var body = script(for: identity, cwd: cwd, env: env)'
seeded $g "a file written from other text" $launcher '        try FileOps.atomicWrite(Data(("cd " + cwd.path).utf8), to: file, mode: 0o700)'
seeded $g "other text written straight to a file" $launcher '        try body.write(to: file, atomically: true, encoding: .utf8)'
missing $g $launcher
clean $g

for g in guard_login_argument guard_launcher_quoting; do
  print -r -- "$g: passes when clean, caught ${caught[$g]:-0} seeded cases"
done
if (( ${#bad} )); then print -rl -- "${bad[@]}"; exit 1; fi
