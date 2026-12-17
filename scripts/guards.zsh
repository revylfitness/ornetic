# Source-text guards with a seeded test each. Sourced by scripts/test.sh, which runs them on the tree, and by
# scripts/guard-tests.zsh, which proves that each one fails once a forbidden line is added to a throwaway copy.
#
# A guard works on the folder it is run in. It prints what it found and returns 0 when clean, 1 when not.
# A guard that cannot read what it checks, or whose search itself errors, returns 1 as well.

# "login" is passed as an argument only in SystemActions.swift (Log In opens in Terminal from there).
# One counted exception: the Local API's quota reader may hold exactly one such line, and that line must be the
# status question it asks today (`"login", "--status"`), with no other "login" on it. Anything else there fails.
guard_login_argument() {
  local hit rc quota rest
  local quota_file='^Sources/GatewayRuntime/QuotaFetcher.swift:' allowed='args: ["login", "--status"]'
  hit=$(grep -rnE '"login"([^:]|$)' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -v '^Sources/ProfileDeckUI/Model/SystemActions.swift:')
  quota=$(print -r -- "$hit" | grep "$quota_file")
  rest=${quota/"$allowed"/}
  if [[ -n "$quota" && "$quota" != *$'\n'* && "$rest" != "$quota" && "$rest" != *'"login"'* ]]; then
    hit=$(print -r -- "$hit" | grep -v "$quota_file")
  fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Launcher.swift writes the scripts Terminal runs and the commands in ~/.local/bin. Nothing but fixed text and
# quoted values may reach them, so an account's name, a folder or an argument can never add a line or a command.
# The file builds every script with ShellText: fixed text is a StaticString (the compiler refuses anything else),
# and every other value goes through word() or words(), which quote it. This guard closes the ways around that:
#   - ShellText is, line for line, the text written below. Its text can only be changed inside those lines
#     (the setter is private), so a mutator that takes any text, or one that stops quoting, fails here
#   - outside ShellText: nothing is added to with +=, nothing is `mutating`, nothing is an `extension`,
#     ShellText is only ever made empty, and `s` is only ever a ShellText
#   - no string interpolation anywhere in the file
#   - an account's name only as word(identity.displayName)
#   - finished shell text is only ever returned, never added to
#   - a script's or a command's text is named, and a file is written, only on the lines listed below,
#     so the text reaches the file exactly as ShellText made it
#   - a line break or a multi-line string only inside fixed()
guard_launcher_quoting() {
  local file=Sources/ProfileKit/Launch/Launcher.swift line found=0
  local -i n=0 at=0 last=0
  local -a lines why shell_text known
  shell_text=(
    'struct ShellText {'
    '    private(set) var text = ""'
    '    /// Made empty, and only empty: no starting text can be passed in.'
    '    init() {}'
    '    mutating func fixed(_ literal: StaticString) { text += literal.description }'
    '    mutating func word(_ value: String) { text += value.shellQuoted }'
    '    /// Several quoted values with one space between them.'
    '    mutating func words(_ values: [String]) { text += values.map(\.shellQuoted).joined(separator: " ") }'
    '}'
  )
  known=(
    '    public static func script(for identity: Identity, cwd: URL?, env: PDEnvironment, extraArgs: [String] = [],'
    '        try FileOps.atomicWrite(Data(script(for: identity, cwd: cwd, env: env, extraArgs: extraArgs, selfDeleting: true).utf8), to: file, mode: 0o700)'
    '    public static func shimText(_ identity: Identity, env: PDEnvironment, appProgram: String = Launcher.appProgram) -> String {'
    '        return text == shimText(identity, env: env) ? .installed : .outdated'
    '                try Data(shimText(i, env: env).utf8).write(to: p, options: .atomic)'
  )
  [[ -f $file && -r $file ]] || { print -r -- "cannot read $file"; return 1 }
  lines=("${(@f)$(<$file)}")
  (( ${#lines} > 1 )) || { print -r -- "$file is empty"; return 1 }
  at=${lines[(ie)${shell_text[1]}]}
  last=$(( at + ${#shell_text} - 1 ))
  if (( at > ${#lines} )) || [[ "${(F)lines[at,last]}" != "${(F)shell_text}" ]]; then
    print -r -- "$file: ShellText is not, line for line, the text this check knows"
    found=1; at=0; last=0
  fi
  for line in "${lines[@]}"; do
    n+=1
    (( n >= at && n <= last )) && continue
    why=()
    [[ $line == *'\('* ]] && why+=("a value written into text")
    [[ ${line//word\(identity.displayName\)/} == *displayName* ]] && why+=("an account's name outside a quoted value")
    [[ $line == *'.text'* && $line != '        return s.text' ]] && why+=("finished shell text is used, not just returned")
    [[ ( $line == *'\n'* || $line == *'"""'* ) && $line != *'fixed('* ]] && why+=("shell text built outside fixed()")
    [[ $line == *'+='* || $line == *'mutating'* || $line == *'extension'* ]] && why+=("text changed outside ShellText")
    [[ ${line//ShellText\(\)/} == *'ShellText('* ]] && why+=("ShellText made with a starting text")
    [[ $line == *(var|let)' s'[' :=']* && $line != '        var s = ShellText()' ]] && why+=("s is something other than a ShellText")
    [[ $line == *'_ s: '* && $line != *'_ s: inout ShellText'* ]] && why+=("s is something other than a ShellText")
    if [[ $line == *'script(for:'* || $line == *'shimText('* || $line == *'Data('* || $line == *[wW]'rite('* ]] \
       && (( ! ${known[(Ie)$line]} )); then
      why+=("a script's text is named, or a file written, on a line this check does not know")
    fi
    if (( ${#why} )); then print -r -- "$file:$n: ${(j:; :)why}: $line"; found=1; fi
  done
  return $found
}
