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
    '    public static func loginScript(_ launch: LoginLaunch, env: PDEnvironment, appProgram: String = Launcher.appProgram) -> String? {'
    '        guard let loginText = loginScript(launch, env: env, appProgram: appProgram) else { throw loginNotPrepared }'
    '        try FileOps.atomicWrite(Data(loginText.utf8), to: file, mode: 0o700)'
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
    if [[ $line == *'script(for:'* || $line == *'shimText('* || $line == *'loginScript('* || $line == *'loginText'* \
          || $line == *'Data('* || $line == *[wW]'rite('* ]] \
       && (( ! ${known[(Ie)$line]} )); then
      why+=("a script's text is named, or a file written, on a line this check does not know")
    fi
    if (( ${#why} )); then print -r -- "$file:$n: ${(j:; :)why}: $line"; found=1; fi
  done
  return $found
}

# The login link and the one-time code are never logged.
# In scope: every file under Sources whose name, or the name of a folder above it, holds "AccountLogin" in any
# letter case, and everything in Sources/OrneticLinkRelay. Two rules:
#   1. No word that writes to a log, to the terminal or to a crash report stands anywhere in such a file.
#      A comment counts, so nothing has to be parsed: `Swift.print(x)`, `let say = print` and `fatalError(x)`
#      all carry the word. The words: the printing and logging calls of Swift, Foundation and C, the logger
#      types, NSException, the calls that stop the program with a message, the two output streams under each
#      of their names, `fileDescriptor`, the /dev paths that lead to the terminal, and `try!`, which stops the
#      program with the error in its message. `write(` on its own is forbidden too, and so is `write` behind
#      Darwin, Glibc, Foundation or Swift, or behind any name when its first argument has no label and a
#      second follows: `data.write(to: url)` is allowed, `write(fd, …)`, `Darwin.write` and
#      `AppKit.write(fd, …)` are not.
#   2. No such file calls a function, or uses a value or a type, that another Swift file builds around such a
#      write. `func note(_ s: String) { print(s) }` elsewhere makes `note(` and `note {` forbidden here.
#      `let log = Logger(…)` elsewhere makes `log.` and `log(` forbidden here, along with every function
#      elsewhere that uses `log`. A static function is forbidden only in a login file that names its type.
#      A type whose `init`, `subscript` or `callAsFunction` writes may not be named here at all.
# Two smaller rules hold in scope as well:
#   - Every line with the word `import` is an import of one of the modules listed in the function. That keeps
#     out os, OSLog, any logging package and any C module; this check reads no C file.
#   - The link relay holds no `throw`, `throws` or `rethrows`, and no `try` other than `try?`: an error that
#     leaves the relay could carry the link with it.
#
# A write, in the other files (their `//` comments are skipped): a call of one of the functions of rule 1; a
# logger type or NSException, wherever it is named; FileHandle.standardError and .standardOutput; `stderr` or
# `stdout` handed over as a whole argument; the names of their descriptors, their /dev paths, and `write(` or
# `fileDescriptor:` with 1 or 2; `try!`; and a stop (`fatalError`, `precondition`, `assert` and the like)
# unless it closes on its line and its message is missing or is one plain string, with no value in it.
# The files of a program (a folder with a main.swift) are left out, unless a login file sits in that program:
# nothing can import a program.
#
# Rule 2 goes by name, in two passes. The first collects the values that stand for a write: typed as a logger,
# or set to a logging function, to a closure that writes or to anything else that writes. The second follows
# the braces of each file and gives every write, and every use of such a value, to all that is open around it:
# each function, the type (for an `init`, a `subscript`, or a write outside any function) and the value being
# declared. Where it cannot follow a file, or a write belongs to nothing it can name, the guard fails and
# names the place. A name it reports that is no logging at all is settled by renaming the code in scope.
#
# What this check cannot see; the audit traces these by hand:
#   - more than one step: a function that calls a wrapper is not itself a wrapper, and a value that only the
#     second pass finds is not looked for inside other functions;
#   - a second name for a type that writes (`typealias Voice = Teller`), and a value of such a type declared
#     in another file; only a second name for a logger type itself is followed;
#   - a function handed over by its name (`items.forEach(note)`);
#   - a logger, or a closure that writes, handed on as an argument: the function that takes one is found by
#     the logger type on its signature line, a bare `keep(log)` is not;
#   - a static member reached without the name of its type (`.shout(x)`), and a write in a `set` or `didSet`
#     that an assignment sets off;
#   - `write(fd, …)` in another file when the descriptor is not written as 1 or 2 on that line, and a /dev
#     path put together from pieces;
#   - /* block comments */ in the other files, which are read as code (there are none today);
#   - the link or the code carried out in an error, in process arguments, in a queue or thread name, in a
#     file, in an environment variable or in the defaults;
#   - anything under Tests, and C files, which only the import list keeps out.
guard_login_no_logging() {
  local all links list rc hit line dir values derived use
  local -a scope relay programs others found names
  links=$(find Sources -type l 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (find exit $rc): $links"; return 1; fi
  if [[ -n $links ]]; then
    print -rl -- "a link under Sources, which this check cannot read through:" "$links"; return 1
  fi
  all=$(find Sources -type f 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (find exit $rc): $all"; return 1; fi
  list=$(grep -iE -- '/[^/]*accountlogin[^/]*(/|$)|^sources/orneticlinkrelay/' <<< "$all" 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $list"; return 1; fi
  scope=(${(f)list})
  if (( ! ${#scope} )); then print -r -- "no in-app login file found under Sources"; return 1; fi
  for line in $scope; do
    if [[ ${line:l} == sources/orneticlinkrelay/* ]]; then relay+=($line); fi
  done
  # A program is a folder with a main.swift. Nothing can import one, so only its own files can call it.
  for line in ${(f)all}; do
    if [[ ${line:t} == main.swift && ${line:h:h} == Sources ]]; then programs+=(${line:h}); fi
  done
  for line in $scope; do dir=${line#*/}; programs=(${programs:#Sources/${dir%%/*}}); done
  for line in ${(f)all}; do
    [[ ${line:l} == *.swift ]] || continue
    (( ${scope[(Ie)$line]} )) && continue
    dir=${line#*/}
    (( ${programs[(Ie)Sources/${dir%%/*}]} )) && continue
    others+=($line)
  done
  if (( ! ${#others} )); then print -r -- "no other Swift file found under Sources"; return 1; fi

  # No backslash in these patterns: grep and awk both read them. $t lets a name stand in backticks.
  local b='(^|[^[:alnum:]_])' e='([^[:alnum:]_]|$)' t='`?'
  local calls='print|debugPrint|dump|NSLog|NSLogv|CFLog|CFLogv|_*os_log[[:alnum:]_]*|_*os_signpost[[:alnum:]_]*|syslog|vsyslog|asl_[[:alnum:]_]+|CFShow|CFShowStr|fputs|fputc|fputws|fputwc|putc|putw|putwc|putchar|putwchar|putc_unlocked|putchar_unlocked|fprintf|vfprintf|printf|vprintf|dprintf|vdprintf|puts|perror|psignal|psiginfo|herror|vwarn|vwarnx|vwarnc|verr|verrx|verrc'
  local makers='Logger|OSLog|OSSignposter'
  local stops='fatalError|assertionFailure|preconditionFailure'
  local dev='/dev/(stderr|stdout|tty|console|fd)'

  # Rule 1.
  local words="$calls|$makers|$stops|precondition|assert|fwrite|writev|pwritev|pwrite|NSException|standardError|standardOutput|stderr|stdout|__stderrp|__stdoutp|STDERR_FILENO|STDOUT_FILENO|fileDescriptor"
  local strict="$b($words)$e|try!|(^|[^[:alnum:]_.])write${t}[[:space:]]*[(]|[.][[:space:]]*write${t}[[:space:]]*[(][^,:]*,|$b(Darwin|Glibc|Foundation|Swift)[[:space:]]*[.][[:space:]]*write$e|$dev"
  hit=$(grep -nE -- "$strict" "${scope[@]}" /dev/null 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  if (( rc == 0 )); then found+=("a word that writes to a log, the terminal or a crash report:" "$hit"); fi
  local mods='Foundation|Darwin|Dispatch|AppKit|SwiftUI|Combine|Security|CryptoKit|AuthenticationServices|ProfileKit|DeckPresenter|ProfileDeckUI'
  local import="^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+((struct|class|enum|protocol|typealias|func|let|var)[[:space:]]+)?($mods)([.][[:alnum:]_]+)*[[:space:]]*\$"
  hit=$(awk -v word="${b}import$e" -v ok="$import" '
    $0 ~ word && $0 !~ ok { print FILENAME ":" FNR ":" $0 }' "${scope[@]}" 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (awk exit $rc): $hit"; return 1; fi
  if [[ -n $hit ]]; then found+=("an import other than the modules the login may use:" "$hit"); fi
  if (( ${#relay} )); then
    hit=$(grep -nE -- "$b(throw|throws|rethrows)$e|${b}try([^[:alnum:]_?]|\$)" "${relay[@]}" /dev/null 2>&1); rc=$?
    if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
    if (( rc == 0 )); then found+=("a throw, or a try other than try?, in the link relay:" "$hit"); fi
  fi

  # Rule 2. A write, as it looks in the other files. A stop is judged apart, in the second pass.
  local handed='[(,][[:space:]]*(stderr|stdout)[[:space:]]*[,)]'
  local fd='((Int32|CInt)[[:space:]]*[(][[:space:]]*[12][[:space:]]*[)]|[12])'
  local write="$b($calls)${t}[[:space:]]*[(]|$b($makers|NSException)$e|FileHandle[[:space:]]*[.][[:space:]]*standard(Error|Output)|(return[[:space:]]|[=(,:{[])[[:space:]]*[.]standard(Error|Output)$e|$b(STDERR_FILENO|STDOUT_FILENO|__stderrp|__stdoutp)$e|$dev|${b}write${t}[[:space:]]*[(][[:space:]]*${fd}[[:space:]]*,|fileDescriptor:[[:space:]]*${fd}$e"
  # How a name is used: a value by a call, a member or the end of its line; a function by a call.
  local as_value="[[:space:]]*([?!]*[[:space:]]*[(.]|\$)" as_call='[[:space:]]*[?!]?[[:space:]]*[({]'

  # First pass: the values that stand for a write. Typed as a logger, or set to a logging function by its
  # name, to a closure that writes, or to anything else that writes.
  local bind="^(:[^=]*)?=[[:space:]]*(([[:alnum:]_]+[.])?($calls|$stops|precondition|assert)[[:space:]]*(\$|[,;)]|as[[:space:]])|[.]standard(Error|Output)$e|[{][^}]*($write)|[^;{}]*($write))|^:[^=,;{)]*$b($makers)$e"
  values=$(awk -v bind="$bind" '
    FNR == 1 { held = "" }
    held == "" && $0 !~ /(let|var|typealias)[ \t]/ { next }
    { line = $0; sub(/(^|[ \t])\/\/.*$/, "", line); gsub(/`/, "", line); gsub(/[={]/, "& ", line)
      if (held != "") { line = held " " line; held = "" }
      if (line ~ /=[ \t]*$/) { held = line; next }
      if (line !~ /(^|[^A-Za-z0-9_])(let|var|typealias)[ \t]/) next
      rest = line
      while (match(rest, /((^|[^A-Za-z0-9_])(let|var|typealias)[ \t]+|,[ \t]*)[A-Za-z_][A-Za-z0-9_]*[ \t]*[:=]/)) {
        n = substr(rest, RSTART, RLENGTH - 1); rest = substr(rest, RSTART + RLENGTH - 1)
        sub(/[ \t]+$/, "", n); sub(/^.*[^A-Za-z0-9_]/, "", n)
        if (rest ~ bind && !(n in seen)) { seen[n] = 1; print "value " n " " FILENAME ":" FNR }
      } }' "${others[@]}" 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (awk exit $rc): $values"; return 1; fi
  for line in ${(f)values}; do line=${line#* }; names+=("${line%% *}"); done
  use="$write|$handed|try!"
  if (( ${#names} )); then use="$use|$b(${(j:|:)names})${t}${as_value}"; fi

  # Second pass: what each write sits in. It follows the braces of every other file, with comments and the
  # text of strings set aside, and keeps the declarations that are open on the line of a write.
  derived=$(awk -v use="$use" '
    function hashes(n) { return substr("################################", 1, n) }
    function spaces(n) { while (length(SP) < n) SP = SP SP "        "; return substr(SP, 1, n) }
    function out(k, n) { if (!((k, n) in done)) { done[k, n] = 1; print k " " n " " file ":" at } }
    function lost(why) { print "opaque - " file ":" at ": " why }
    # The length of the string that opens s, h hash signs and its quote first; 0 when it does not close.
    function strlen_(s, h,    i, n, c, d, k, m) {
      i = h + 2; n = length(s)
      while (i <= n) {
        if (!match(substr(s, i), /["\\]/)) return 0
        i += RSTART - 1; c = substr(s, i, 1)
        if (c == "\"") { if (h == 0 || substr(s, i + 1, h) == hashes(h)) return i + h; i++; continue }
        if (h > 0 && substr(s, i + 1, h) != hashes(h)) { i++; continue }
        i += 1 + h
        if (substr(s, i, 1) != "(") { i++; continue }
        d = 1; i++
        while (d > 0) {
          if (!match(substr(s, i), /[()"#]/)) return 0
          i += RSTART - 1; c = substr(s, i, 1)
          if (c == "(") { d++; i++; continue }
          if (c == ")") { d--; i++; continue }
          k = 0
          if (c == "#") { match(substr(s, i), /^#+/); k = RLENGTH; if (substr(s, i + k, 1) != "\"") { i += k; continue } }
          m = strlen_(substr(s, i), k); if (!m) return 0
          i += m
        }
      }
      return 0
    }
    # Inside a block of text in three quotes: the place after its closing mark on this line, or 0.
    function mlend(s,    i) {
      i = 1
      while (match(substr(s, i), /"""|\\/)) {
        i += RSTART - 1
        if (substr(s, i, 1) == "\\") { i += (MLH == 0 || substr(s, i + 1, MLH) == hashes(MLH)) ? 2 + MLH : 1; continue }
        if (MLH == 0 || substr(s, i + 3, MLH) == hashes(MLH)) return i + 3 + MLH
        i++
      }
      return 0
    }
    # Splits a line into C, the code with its comment gone, and B, the same with the text of strings blank.
    function scan(s,    p, c, h, n) {
      C = ""; B = ""
      if (ML) {
        n = mlend(s); if (!n) { C = s; B = spaces(length(s)); return }
        C = substr(s, 1, n - 1); B = spaces(n - 1); s = substr(s, n); ML = 0
      } else if (s ~ /^[ \t]*\/\//) return
      while (match(s, /["\/#]/)) {
        p = RSTART; c = substr(s, p, 1); h = 0
        if (c == "/") {
          if (substr(s, p + 1, 1) == "/") { s = substr(s, 1, p - 1); break }
          C = C substr(s, 1, p); B = B substr(s, 1, p); s = substr(s, p + 1); continue
        }
        if (c == "#") {
          match(substr(s, p), /^#+/); h = RLENGTH
          if (substr(s, p + h, 1) != "\"") { C = C substr(s, 1, p + h - 1); B = B substr(s, 1, p + h - 1); s = substr(s, p + h); continue }
        }
        C = C substr(s, 1, p - 1); B = B substr(s, 1, p - 1); s = substr(s, p)
        if (substr(s, h + 1, 3) == "\"\"\"") { ML = 1; MLH = h; C = C s; B = B spaces(length(s)); s = ""; break }
        n = strlen_(s, h)
        if (!n) { lost("cannot follow a string on this line"); C = C s; B = B spaces(length(s)); s = ""; break }
        C = C substr(s, 1, n); B = B spaces(n); s = substr(s, n + 1)
      }
      C = C s; B = B s
    }
    # A stop counts as a write unless it closes on its line and its message is missing or one plain literal.
    function stops(   s, off, p, w, pc, i, k, ch, d, arg, from, want, msg, closed) {
      s = C; off = 0
      while (match(s, /fatalError|assertionFailure|preconditionFailure|precondition|assert/)) {
        p = off + RSTART; w = substr(s, RSTART, RLENGTH); off = p + RLENGTH - 1; s = substr(C, off + 1)
        if (s ~ /^[A-Za-z0-9_]/) continue
        pc = (p > 1) ? substr(C, p - 1, 1) : ""
        if (pc ~ /[A-Za-z0-9_]/) continue
        if (pc == "." && substr(C, 1, p - 2) !~ /(^|[^A-Za-z0-9_.])Swift[ \t]*$/) continue
        if (!match(s, /^`?[ \t]*[(]/)) continue
        i = off + RLENGTH
        if (substr(B, i, 1) != "(") { wp[++nw] = p; continue }
        d = 0; arg = 1; from = i + 1; msg = ""; closed = 0; want = (w == "precondition" || w == "assert") ? 2 : 1
        for (k = i; k <= length(B); k++) {
          ch = substr(B, k, 1)
          if (ch == "(" || ch == "[" || ch == "{") d++
          else if (ch == ")" || ch == "]" || ch == "}") { if (--d == 0) { if (arg == want) msg = substr(C, from, k - from); closed = 1; break } }
          else if (ch == "," && d == 1) { if (arg == want) msg = substr(C, from, k - from); arg++; from = k + 1 }
        }
        if (closed && (msg ~ /^[ \t]*$/ || msg ~ /^[ \t]*"[^"\\]*"[ \t]*$/)) continue
        wp[++nw] = p
      }
    }
    function push(k, n, st,    i, own) {
      while (sp > 0 && pend[sp] && lev[sp] >= depth) sp--
      own = ""
      for (i = sp; i > 0; i--) if (kind[i] == "type") { own = nm[i]; break }
      sp++; kind[sp] = k; nm[sp] = n; stat[sp] = st; owner[sp] = own; lev[sp] = depth; pend[sp] = 1; par[sp] = 0
    }
    # Names everything open around a write.
    function attribute(   i, any, ty) {
      any = 0; ty = ""
      for (i = 1; i <= sp; i++) {
        if (kind[i] == "type") { ty = nm[i]; continue }
        any = 1
        if (kind[i] == "func") { if (stat[i]) out("static", owner[i] "." nm[i]); else out("function", nm[i]) }
        else if (kind[i] == "bind" && nm[i] != "") out("value", nm[i])
        else if (owner[i] != "") out("type", owner[i])
        else lost("a write that belongs to nothing this check can name")
      }
      if (!any) { if (ty != "") out("type", ty); else lost("a write that belongs to nothing this check can name") }
    }
    function fin() {
      if (depth != 0 || ML) lost("cannot follow this file" "\047" "s braces")
    }
    function word(s,    n) {
      if (!match(s, /^[ \t]+`?[A-Za-z_][A-Za-z0-9_.`]*/)) return ""
      n = substr(s, RSTART, RLENGTH); gsub(/[ \t`]/, "", n); return n
    }
    FNR == 1 { if (NR > 1) fin(); depth = 0; sp = 0; ML = 0 }
    { file = FILENAME; at = FNR
      scan($0)
      if (C ~ /^[ \t]*$/) next
      nw = 0
      if (C ~ use && C !~ /^[ \t]*(@[A-Za-z_]+[ \t]+)*([a-z]+[ \t]+)?import[ \t]+([a-z]+[ \t]+)?[A-Za-z0-9_.]+[ \t]*$/) {
        s = C; off = 0
        while (match(s, use)) {
          wp[++nw] = off + RSTART; adv = RSTART + RLENGTH - 2; if (adv < RSTART) adv = RSTART
          off += adv; s = substr(s, adv + 1)
        }
      }
      if (C ~ /fatalError|assertionFailure|preconditionFailure|precondition|assert/) stops()
      for (i = 2; i <= nw; i++) for (j = i; j > 1 && wp[j - 1] > wp[j]; j--) { x = wp[j]; wp[j] = wp[j - 1]; wp[j - 1] = x }
      wi = 1; mod = 0
      if (B ~ /[{}]/ || (sp > 0 && pend[sp]) || B ~ /(^|[^A-Za-z0-9_.`])(struct|class|enum|actor|extension|protocol|func|init|deinit|subscript|let|var|typealias|static)([^A-Za-z0-9_]|$)/) {
        s = B; off = 0
        while (match(s, /[{}()]|struct|class|enum|actor|extension|protocol|func|deinit|init|subscript|let|var|typealias|static/)) {
          q = off + RSTART; tok = substr(s, RSTART, RLENGTH); off = q + RLENGTH - 1; s = substr(B, off + 1)
          if (wi <= nw && wp[wi] < q) { attribute(); while (wi <= nw && wp[wi] < q) wi++ }
          if (tok == "{") {
            depth++
            if (sp > 0 && pend[sp] && lev[sp] == depth - 1 && par[sp] == 0) { pend[sp] = 0; blk[depth] = (kind[sp] == "type") ? "type" : "body" }
            else blk[depth] = "other"
          } else if (tok == "}") {
            while (sp > 0 && pend[sp] && lev[sp] >= depth) sp--
            if (sp > 0 && !pend[sp] && lev[sp] == depth - 1) { if (kind[sp] == "bind") pend[sp] = 1; else sp-- }
            if (--depth < 0) { lost("cannot follow this file" "\047" "s braces"); depth = 0 }
          } else if (tok == "(") { if (sp > 0 && pend[sp] && lev[sp] == depth) par[sp]++
          } else if (tok == ")") { if (sp > 0 && pend[sp] && lev[sp] == depth && par[sp] > 0) par[sp]--
          } else {
            if (q > 1 && substr(B, q - 1, 1) ~ /[A-Za-z0-9_.`]/) continue
            if (s ~ /^[A-Za-z0-9_]/) continue
            if (sp > 0 && pend[sp] && lev[sp] == depth && par[sp] > 0) continue
            intype = (depth > 0 && blk[depth] == "type")
            if (tok == "static" || (tok == "class" && s ~ /^[ \t]+(func|var|let|subscript)[^A-Za-z0-9_]/)) { mod = 1; continue }
            if (tok == "func") {
              n = word(s)
              if (n != "") push((n == "callAsFunction") ? "anon" : "func", n, mod && intype)
              else if (s ~ /^[ \t]*[-+*\/%<>=!&|^~?.]/) push("anon", "", 0)
            } else if (tok == "init") { if (intype && s ~ /^[?!]?[ \t]*[(<]/) push("anon", "", 0)
            } else if (tok == "subscript") { if (intype && s ~ /^[ \t]*[(<]/) push("anon", "", 0)
            } else if (tok == "deinit") { if (intype) push("anon", "", 0)
            } else if (tok == "let" || tok == "var" || tok == "typealias") {
              if (depth == 0 || intype) { n = word(s); sub(/[.].*$/, "", n); push("bind", n, 0) }
            } else { n = word(s); sub(/^.*[.]/, "", n); if (n != "") push("type", n, 0) }
            mod = 0
          }
        }
      }
      if (wi <= nw) attribute()
    }
    END { if (NR > 0) fin() }' "${others[@]}" 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (awk exit $rc): $derived"; return 1; fi
  for line in ${(f)derived}; do
    if [[ $line == opaque\ * ]]; then found+=("a place this check cannot follow: ${line#opaque - }"); fi
  done

  # Then every name the two passes found is looked for in scope.
  derived=$values$'\n'$derived
  hit=$(awk -v b="$b" -v e="$e" -v t="$t" -v call="$as_call" -v val="$as_value" '
    BEGIN {
      while ((getline line < "-") > 0) {
        if (split(line, w, " ") < 3 || w[1] == "opaque" || (w[1], w[2]) in known) continue
        known[w[1], w[2]] = 1
        n++; kind[n] = w[1]; name[n] = w[2]; origin[n] = substr(line, length(w[1]) + length(w[2]) + 3)
        short = w[2]; type[n] = ""
        if (w[1] == "static") { type[n] = w[2]; sub(/[.].*$/, "", type[n]); sub(/^.*[.]/, "", short); kind[n] = "function" }
        if (w[1] == "value") re[n] = b short t val
        else if (w[1] == "type") re[n] = b short e
        else re[n] = b short t call
        any = any (n > 1 ? "|" : "") short
      }
    }
    function file(   i, j, k, has) {
      for (i = 1; i <= n; i++) {
        if (type[i] != "") {
          has = 0
          for (j = 1; j <= lines && !has; j++) if (L[j] ~ (b type[i] e)) has = 1
          if (!has) continue
        }
        for (k = 1; k <= cands; k++) { j = cand[k]; if (L[j] ~ re[i]) hits[i] = hits[i] "\n" from ":" j ":" L[j] }
      }
      lines = 0; cands = 0
    }
    FNR == 1 { if (NR > 1) file(); from = FILENAME }
    { L[++lines] = $0; if (n && $0 ~ any) cand[++cands] = lines }
    END {
      if (NR > 0) file()
      for (i = 1; i <= n; i++) if (hits[i] != "")
        print "the " kind[i] " \"" name[i] "\", which " origin[i] " builds around such a write:" hits[i]
    }' "${scope[@]}" <<< "$derived" 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (awk exit $rc): $hit"; return 1; fi
  if [[ -n $hit ]]; then found+=("$hit"); fi
  if (( ${#found} )); then print -rl -- "${found[@]}"; return 1; fi
  return 0
}

# The lock that keeps logins one at a time is one file, and only AccountLoginLock.swift may name it. Any other
# file that named it could open, lock or delete it without the checks made there. The search takes the name as
# fixed text anywhere under Sources, comments included, so nothing has to be parsed.
guard_login_lock_name() {
  local hit rc
  hit=$(grep -rnF -- 'login.lock' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -v '^Sources/ProfileKit/Plans/AccountLoginLock[.]swift:'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The variable that tells a command-line tool how to open a link is set in one place: the environment a login
# is started with, built in AccountLoginEnvironment.swift. Set anywhere else, it could hand the login link to a
# program Ornetic did not choose. The search takes the quoted name as fixed text anywhere under Sources.
guard_login_browser_name() {
  local hit rc
  hit=$(grep -rnF -- '"BROWSER"' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -v '^Sources/ProfileKit/CLI/AccountLoginEnvironment[.]swift:'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# A login's command-line tool is started and stopped in one place: Subprocess.stream, which only the login's
# runner in AccountLoginRunner.swift may call. Any other caller could start a program paused, read what it
# prints or leave it running without the checks the runner makes first. The search takes the call as fixed
# text anywhere under Sources, comments included; the file that holds the function may name it too.
guard_login_stream_call() {
  local hit rc
  hit=$(grep -rnF -- 'Subprocess.stream(' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -v -e '^Sources/ProfileKit/Core/Subprocess[.]swift:' -e '^Sources/ProfileDeckUI/AccountLogin/AccountLoginRunner[.]swift:'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The login link never goes to the clipboard, so no file of the in-app login may name the clipboard at all:
# the word "pasteboard" (NSPasteboard and every name built on it) or the commands pbcopy and pbpaste, in any
# letter case, comments included. In scope are the files the logging guard reads: every file under Sources
# whose name, or the name of a folder above it, holds "AccountLogin" in any letter case, and everything in
# Sources/OrneticLinkRelay. Other files keep their use of the clipboard. The first search lists every file
# that holds such a word and the second keeps the ones in scope, by their paths alone; those are listed.
guard_login_no_clipboard() {
  local hit rc
  hit=$(grep -rliE -- 'pasteboard|pbcopy|pbpaste' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -iE -- '/[^/]*accountlogin[^/]*(/|$)|^sources/orneticlinkrelay/'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Nothing under Sources is a symbolic link. The guards above read the files under Sources and do not follow
# links, so a file or a folder that is only linked in would be built without any of them reading it. The
# search lists every link, whatever it points to and whether or not that is there; each one is printed.
guard_sources_no_links() {
  local hit rc
  hit=$(find Sources -type l 2>&1); rc=$?
  if (( rc )); then print -r -- "search failed (find exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The system's private login window is opened in one place: SystemAuthSession.swift. No other file under
# Sources may name the framework that brings it (AuthenticationServices) or the session itself (every name
# that holds WebAuthentication, the system's ASWebAuthenticationSession and SwiftUI's shorter one among
# them), in any letter case, comments included. So the address a login is shown on reaches the system's
# window through one file that can be read whole. The first search lists every file that holds such a name
# and the second drops the one file allowed to, by its whole path; those left are listed.
guard_login_session_file() {
  local hit rc
  hit=$(grep -rliE -- 'AuthenticationServices|WebAuthentication' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -vxF -- 'Sources/ProfileDeckUI/AccountLogin/SystemAuthSession.swift'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Ornetic shows no web page inside a window of its own. A login page is shown by the system's private login
# window or by the browser, never by a web view that Ornetic could read from or run a script in. So nothing
# under Sources may name the framework that brings web views or a type of it: a word that starts with WebKit
# or with WKWeb (WKWebView, WKWebViewConfiguration and WKWebsiteDataStore among them, with or without an
# underscore before it), or the word WebView by itself, which is SwiftUI's own. Comments are searched too.
# Letter case counts, and a letter or a number before the word makes it another word: "AppleWebKit" in a
# browser's description of itself and a variable named webView are not web views.
guard_no_web_view() {
  local hit rc
  hit=$(grep -rnE -- '(^|[^[:alnum:]])(WebKit|WKWeb)|(^|[^[:alnum:]_])WebView([^[:alnum:]_]|$)' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Codex keeps its login in one file, and only LoginFile.swift may name that file: it asks whether the file is
# there and never reads it. The first search lists every file under Sources that holds the name, comments
# included, and the second drops the one file allowed to, by its whole path; those left are listed.
guard_codex_login_file() {
  local hit rc
  hit=$(grep -rln -- 'auth\.json' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -vxF -- 'Sources/ProfileKit/Codex/LoginFile.swift'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The file Claude Code keeps a login in is named only in Links.swift, in the list of files that are never
# linked from one account to another. The first search lists every file under Sources that holds the name,
# comments included, and the second drops the one file allowed to, by its whole path; those left are listed.
guard_claude_login_file() {
  local hit rc
  hit=$(grep -rln -- '\.credentials\.json' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -vxF -- 'Sources/ProfileKit/Links/Links.swift'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Ornetic never ends anyone's login, so the words for it stand nowhere under Sources: as one word or as two,
# in any letter case, in code, in text and in comments, and inside a longer name as well. Every line that
# holds them is listed.
guard_no_log_out() {
  local hit rc
  hit=$(grep -rniE -- 'logout|log ?out\b' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Ornetic never asks a tool to list its servers: the arguments "mcp" and "list" stand side by side nowhere
# under Sources. Every line that holds them is listed.
guard_no_mcp_list() {
  local hit rc
  hit=$(grep -rnE -- '"mcp",[[:space:]]*"list"' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The Codex code in ProfileKit runs nothing whose output it could read: no file in Sources/ProfileKit/Codex
# names the call that runs a program and keeps what it printed, either output of a program, or a process of
# its own. Its one check runs with the output thrown away. Every line that holds such a name is listed.
guard_codex_no_output() {
  local hit rc
  hit=$(grep -rnE -- 'Subprocess\.run\(|\.stdout|\.stderr|Process\(\)' Sources/ProfileKit/Codex 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# Same invariant for Sources/ProfileKit/Grok: the Grok MCP pre-check discards all output via Subprocess.runStatusOnly.
guard_grok_no_output() {
  local hit rc
  hit=$(grep -rnE -- 'Subprocess\.run\(|\.stdout|\.stderr|Process\(\)' Sources/ProfileKit/Grok 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -z "$hit" ]] && return 0
  print -r -- "$hit"
  return 1
}

# The login link and the one-time code each leave their own type through one function: handOver() gives the
# link's address and shown() gives the code's characters. Each function may be named only in the file that
# holds it and in the one file that uses it: the link's in AccountLoginLinkPolicy.swift and, to open the
# browser window, in AccountLoginCoordinator.swift; the code's in AccountLoginPrompt.swift and, to draw it,
# in AccountLoginWindow.swift. The logging guard reads all four, so the characters come out only where
# nothing may be written to a log, and no other file can take them to one. The searches go by name through
# every file under Sources, comments included: the word handOver, and the word shown where it is called,
# which is after a dot with a "(" behind it, or with the "(" right against it. ("Accounts are shown (two
# kinds)" in a comment is neither.)
# The files that hold a name are listed, and the allowed ones are dropped by their whole paths. The guard
# also fails when either function is no longer declared the way it is today, because it would then be
# watching a name that nothing uses.
# What this check cannot see: shown taken by its name without being called (`let give = code.shown`),
# another way out added to either type under another name, and what the two files that may use a function
# do with the value they get; the logging guard reads those.
guard_login_hand_over() {
  local hit rc found=''
  hit=$(grep -cF -- 'public func handOver() -> URL?' Sources/DeckPresenter/AccountLoginLinkPolicy.swift 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  if (( rc == 1 )); then print -r -- "handOver() is no longer declared in AccountLoginLinkPolicy.swift"; return 1; fi
  hit=$(grep -cF -- 'public func shown() -> String' Sources/DeckPresenter/AccountLoginPrompt.swift 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  if (( rc == 1 )); then print -r -- "shown() is no longer declared in AccountLoginPrompt.swift"; return 1; fi
  hit=$(grep -rlE -- '(^|[^[:alnum:]_])handOver([^[:alnum:]_]|$)' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -vxF -e 'Sources/DeckPresenter/AccountLoginLinkPolicy.swift' -e 'Sources/ProfileDeckUI/AccountLogin/AccountLoginCoordinator.swift'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  [[ -n "$hit" ]] && found="the link's handOver is named in:"$'\n'"$hit"
  hit=$(grep -rlE -- '[.]shown[[:space:]]*[(]|(^|[^[:alnum:]_])shown[(]' Sources 2>&1); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  hit=$(print -r -- "$hit" | grep -vxF -e 'Sources/DeckPresenter/AccountLoginPrompt.swift' -e 'Sources/ProfileDeckUI/AccountLogin/AccountLoginWindow.swift'); rc=$?
  if (( rc > 1 )); then print -r -- "search failed (grep exit $rc): $hit"; return 1; fi
  if [[ -n "$hit" ]]; then
    [[ -n "$found" ]] && found+=$'\n'
    found+="the code's shown() is called in:"$'\n'"$hit"
  fi
  [[ -z "$found" ]] && return 0
  print -r -- "$found"
  return 1
}
