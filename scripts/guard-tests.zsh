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
typeset -A caught passed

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

# Text is added to one or more files in the copy (file, text, file, text, …).
plant() {
  local file text
  for file text in "$@"; do mkdir -p "$root/${file:h}"; print -r -- "$text" >> "$root/$file"; done
}

# Every file given to plant() is put back as it was; one that was new is removed.
unplant() {
  local file text
  for file text in "$@"; do
    if [[ -e "$file" ]]; then cp -c "$file" "$root/$file" || bad+=("could not restore $file"); else rm -f -- "$root/$file"; fi
  done
}

# Text is added to one or more files; the guard must fail. For a guard that reads more than one file at a time.
planted() {
  local guard=$1 label=$2
  shift 2
  plant "$@"
  if (cd "$root" && $guard) > /dev/null 2>&1; then bad+=("$guard did not catch: $label"); else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
  unplant "$@"
}

# Text is added to one or more files; the guard must still pass, because the text is not what it is for.
harmless() {
  local guard=$1 label=$2 out
  shift 2
  plant "$@"
  if out=$(cd "$root" && $guard 2>&1); then passed[$guard]=$(( ${passed[$guard]:-0} + 1 )); else bad+=("$guard fails on harmless text ($label): $out"); fi
  unplant "$@"
}


# The guard is run in one folder of the copy; it must fail, and what it prints must hold the given words. For a
# case that could fail for more than one reason: the words tell which reason it was.
within() {
  local guard=$1 label=$2 want=$3 dir=$4 out
  if out=$(cd "$root/$dir" && $guard 2>&1); then bad+=("$guard did not catch: $label")
  elif [[ "$out" != *"$want"* ]]; then bad+=("$guard caught it for another reason ($label): $out")
  else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
}

# Text is added to one or more files; the guard must fail, and what it prints must hold the given words.
says() {
  local guard=$1 label=$2 want=$3
  shift 3
  plant "$@"
  within $guard "$label" "$want" .
  unplant "$@"
}

# Stands in for find, grep or awk while failing() runs. The call whose turn is counted down in the copy fails.
flaky() {
  local tool=$1 left
  shift
  if [[ -e "$root/fail-$tool" ]]; then
    left=$(( $(<"$root/fail-$tool") - 1 ))
    print -r -- $left > "$root/fail-$tool"
    if (( left == 0 )); then print -r -- "made to fail"; return 2; fi
  fi
  command $tool "$@"
}

# One call of find, grep or awk is made to fail: the nth one the guard makes. The guard must fail and say that the
# search failed. Text is added first, as for planted().
failing() {
  local guard=$1 tool=$2 nth=$3 out
  shift 3
  plant "$@"
  print -r -- $nth > "$root/fail-$tool"
  if out=$(cd "$root" && {
      find() { flaky find "$@" }; grep() { flaky grep "$@" }; awk() { flaky awk "$@" }
      $guard 2>&1 }); then bad+=("$guard passes when $tool fails (call $nth)")
  elif [[ "$out" != *"search failed ($tool exit 2): made to fail"* ]]; then bad+=("$guard does not say that $tool failed (call $nth): $out")
  else caught[$guard]=$(( ${caught[$guard]:-0} + 1 )); fi
  rm -f -- "$root/fail-$tool"
  unplant "$@"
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
changed $g "a value added to the login file's text" $launcher 'Data(loginText.utf8)' 'Data((loginText + launch.ref.slug).utf8)'
changed $g "a value added where the login script is fetched" $launcher 'guard let loginText = loginScript(launch, env: env, appProgram: appProgram) else' 'guard let loginText = loginScript(launch, env: env, appProgram: appProgram).map({ $0 + launch.name }) else'
seeded $g "a login script's text kept to be changed" $launcher '        var body = loginScript(launch, env: env)'
seeded $g "a login script's text used again" $launcher '        let longer = loginText.appending(launch.name)'
missing $g $launcher
clean $g

g=guard_login_no_logging
prompt=Sources/DeckPresenter/AccountLoginPrompt.swift
policy=Sources/DeckPresenter/AccountLoginLinkPolicy.swift
other=Sources/ProfileKit/Core/Seeded.swift
third=Sources/DeckPresenter/SeededLog.swift
relay=Sources/OrneticLinkRelay/Relay.swift
lab=Sources/GatewayLab/Seeded.swift
word="a word that writes to a log"
import="an import other than the modules"
clean $g

# Rule 1 reads the login files alone, so its cases run on a copy with one login file and one other file: the
# guard is quicker there. Each line holds one forbidden thing and nothing else the guard could catch.
small() { local root=$root/small; "$@" }
mkdir -p "$root/small/${prompt:h}" "$root/small/Sources/ProfileKit/Core" \
  && cp -c $prompt "$root/small/$prompt" \
  && cp -c Sources/ProfileKit/Core/Support.swift "$root/small/Sources/ProfileKit/Core/Support.swift" \
  || bad+=("could not make the small copy")
small clean $g
for name in print debugPrint dump NSLog NSLogv CFLog CFLogv os_log os_log_error _os_log_impl os_signpost \
    _os_signpost_emit_with_name_impl syslog vsyslog asl_send asl_log CFShow CFShowStr fputs fputc fputws fputwc \
    putc putw putwc putchar putwchar putc_unlocked putchar_unlocked fprintf vfprintf printf vprintf dprintf vdprintf \
    puts perror psignal psiginfo herror vwarn vwarnx vwarnc verr verrx verrc; do
  small says $g "a call of $name in a login file" "$word" $prompt "        $name(shown)"
done
for name in Logger OSLog OSSignposter fatalError assertionFailure preconditionFailure precondition assert fwrite \
    writev pwritev pwrite NSException standardError standardOutput stderr stdout __stderrp __stdoutp STDERR_FILENO \
    STDOUT_FILENO fileDescriptor; do
  small says $g "the word $name in a login file" "$word" $prompt "        _ = $name"
done
for name in stderr stdout tty console fd/2; do
  small says $g "the path /dev/$name in a login file" "$word" $prompt "        let path = \"/dev/$name\""
done
small says $g "a qualified call" "$word" $prompt '        Swift.print(link)'
small says $g "a logging function taken by its name" "$word" $prompt '        let say: (String) -> Void = Swift.print'
small says $g "a call left in a comment" "$word" $prompt '        // print(code.shown())'
small says $g "a forced try" "$word" $prompt '        let url = try! make(link)'
small says $g "a write to descriptor 1" "$word" $prompt '        write(1, bytes, bytes.count)'
small says $g "a write to a descriptor in a cast" "$word" $prompt '        write(Int32(2), bytes, bytes.count)'
small says $g "a write to a descriptor held in a value" "$word" \
  $prompt $'        let errFD: Int32 = 2\n        write(errFD, bytes, bytes.count)'
small says $g "a write split over two lines" "$word" $prompt $'        write(\n            2, bytes, bytes.count)'
small says $g "write taken by its name" "$word" $prompt '        let put = Darwin.write'
small says $g "write called through another module" "$word" $prompt '        AppKit.write(2, bytes, bytes.count)'
small says $g "a file handle on a descriptor" "$word" $prompt '        let sink = FileHandle(fileDescriptor: Int32(2))'
small says $g "a file handle split over two lines" "$word" \
  $prompt $'        let sink = FileHandle(fileDescriptor:\n            1)'
small harmless $g "writes to a file" \
  $prompt $'        try data.write(to: url)\n        try data.write(to: url, options: .atomic)\n        try FileOps.atomicWrite(data, to: url)'

# The imports a login file may hold.
small says $g "an import of os" "$import" $prompt 'import os'
small says $g "an import of one part of os" "$import" $prompt 'import struct os.OSAllocatedUnfairLock'
small says $g "an import of a logging package" "$import" $prompt 'import Logging'
small says $g "an import of a C module" "$import" $prompt 'import CLoginShim'
small says $g "an import of another module of this app" "$import" $prompt 'import GatewayControl'
small says $g "an import of os behind an attribute" "$import" $prompt '@_implementationOnly import os'
small says $g "an import split over two lines" "$import" $prompt $'import\n    os'
small says $g "an import of a module named behind an allowed one" "$import" $prompt 'import os.Foundation'
small says $g "an import with a word that is no kind of declaration" "$import" $prompt 'import some Foundation'
small harmless $g "the imports that are allowed" \
  $prompt $'import Foundation\n@testable import ProfileKit\n@preconcurrency import Dispatch\npublic import SwiftUI\nimport struct Foundation.URL\nimport Darwin.C'

# The link relay: rule 1 holds there, and nothing in it throws.
relayed="in the link relay"
small says $g "a throw in a relay folder named in lower case" "$relayed" Sources/orneticlinkrelay/Relay.swift 'throw RelayError.closed'
rmdir "$root/small/Sources/orneticlinkrelay" || bad+=("could not remove the relay folder named in lower case")
small says $g "a write in the link relay" "$word" $relay 'print(CommandLine.arguments[1])'
small says $g "a throw in the link relay" "$relayed" $relay 'throw RelayError.closed'
small says $g "a throwing function in the link relay" "$relayed" $relay 'func send(_ link: URL) throws {}'
small says $g "a rethrowing function in the link relay" "$relayed" $relay 'func each() rethrows {}'
small says $g "a try in the link relay" "$relayed" $relay 'let sent = try send(link)'
small says $g "a try at the end of a line in the link relay" "$relayed" $relay $'let sent = try\n    send(link)'
small harmless $g "a try? in the link relay" $relay 'let sent = try? send(link)'
small harmless $g "a try in a login file outside the relay" $prompt '        let made = try make(link)'

# What is in scope. Out of scope, this text would be a wrapper that nothing calls, and so would pass.
shows='func seededShow(_ text: String) { print(text) }'
says $g "a login file named in lower case" "$word" Sources/ProfileKit/Machine/accountLoginThing.swift "$shows"
says $g "a file in a folder named AccountLoginViews" "$word" Sources/ProfileDeckUI/AccountLoginViews/Sheet.swift "$shows"
says $g "a file in a folder named AccountLogin" "$word" Sources/ProfileDeckUI/AccountLogin/SystemAuthSession.swift "$shows"
says $g "a login file in another module" "$word" Sources/ProfileKit/Machine/AccountLoginProbe.swift "$shows"
says $g "the link relay as a program" "$word" Sources/OrneticLinkRelay/main.swift "$shows"
harmless $g "a file whose name only holds Login" Sources/ProfileKit/Machine/LoginAccount.swift "$shows"

# What the guard needs before it can check anything.
mv "$root/Sources" "$root/Sources.away" || bad+=("could not move Sources away")
within $g "Sources is gone" "search failed (find exit" .
mv "$root/Sources.away" "$root/Sources" || bad+=("could not put Sources back")
ln -s AccountLoginPrompt.swift "$root/Sources/DeckPresenter/Linked.swift" || bad+=("could not make a link")
within $g "a link under Sources" "a link under Sources" .
rm -f -- "$root/Sources/DeckPresenter/Linked.swift"
# With no in-app login file to read, the guard has checked nothing, and says so. The same with no other file.
mkdir "$root/bare" && cp -Rc Sources "$root/bare/Sources" || bad+=("could not make the copy without login files")
find "$root/bare/Sources" \( -name 'AccountLogin*' -o -name 'OrneticLinkRelay' \) -prune -exec rm -rf -- {} +
within $g "no login file to read" "no in-app login file found" bare
mkdir -p "$root/alone/${prompt:h}" && cp -c $prompt "$root/alone/$prompt" || bad+=("could not make the copy with one file")
within $g "no other file to read" "no other Swift file found" alone
# Every search the guard makes, made to fail in turn. The relay file is there so that the relay is searched too.
for turn in 1 2; do failing $g find $turn $relay 'let sent = try? send(link)'; done
for turn in 1 2 3; do failing $g grep $turn $relay 'let sent = try? send(link)'; done
for turn in 1 2 3 4; do failing $g awk $turn $relay 'let sent = try? send(link)'; done

# Rule 2: a function in another file that holds a write, called from a login file.
writes=(
  'print(text)'
  'os_log("%{public}@", text)'
  'Logger().info("\(text)")'
  '_ = OSLog(subsystem: "seeded", category: text)'
  '_ = OSSignposter()'
  'NSException(name: .genericException, reason: text).raise()'
  'FileHandle.standardError.write(Data(text.utf8))'
  'FileHandle.standardOutput.write(Data(text.utf8))'
  'emit(text, to: .standardError)'
  '_ = text.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }'
  '_ = text.withCString { Darwin.write(STDOUT_FILENO, $0, strlen($0)) }'
  'emit(text, __stderrp)'
  'emit(text, __stdoutp)'
  'emit(text, stderr)'
  'emit(stdout, text)'
  'try? text.write(toFile: "/dev/tty", atomically: false, encoding: .utf8)'
  'try? text.write(toFile: "/dev/fd/2", atomically: false, encoding: .utf8)'
  '_ = text.withCString { write(2, $0, strlen($0)) }'
  '_ = text.withCString { write(Int32(1), $0, strlen($0)) }'
  'FileHandle(fileDescriptor: 2).write(Data(text.utf8))'
  'FileHandle(fileDescriptor: CInt(1)).write(Data(text.utf8))'
  'fatalError(text)'
  'fatalError("stopped: " + text)'
  'fatalError("stopped \(text)")'
  'Swift.fatalError(text)'
  'assertionFailure(text)'
  'preconditionFailure(text)'
  'precondition(text.isEmpty, text)'
  'assert(text.isEmpty, text)'
  '_ = try! parse(text)'
)
for body in $writes; do
  says $g "a function around: $body" 'the function "note"' \
    $other "func note(_ text: String) { $body }" $prompt '        note(code.shown())'
done
says $g "a stop split over two lines" 'the function "halt"' \
  $other $'func halt(_ text: String) -> Never {\n    fatalError(\n        text)\n}' $prompt '        halt(code.shown())'
says $g "a wrapper called with a closure" 'the function "note"' \
  $other 'func note(_ make: () -> String) { print(make()) }' $prompt '        note { code.shown() }'
says $g "a wrapper added to String" 'the function "voiced"' \
  $other 'extension String { func voiced() { NSLog("%@", self) } }' $prompt '        code.shown().voiced()'
says $g "a call written in backticks" 'the function "note"' \
  $other 'func note(_ text: String) { `print`(text) }' $prompt '        note(code.shown())'
says $g "a wrapper declared and called in backticks" 'the function "note"' \
  $other 'func `note`(_ text: String) { print(text) }' $prompt '        `note`(code.shown())'
says $g "a write after a function inside the wrapper" 'the function "outer"' \
  $other $'func outer(_ text: String) {\n    func inner() {}\n    inner()\n    print(text)\n}' \
  $prompt '        outer(code.shown())'
says $g "a write in a function inside the wrapper" 'the function "outer"' \
  $other $'func outer(_ text: String) {\n    func inner() { print(text) }\n    inner()\n}' \
  $prompt '        outer(code.shown())'
says $g "the second of two functions on one line" 'the function "loud"' \
  $other 'func quiet() {}; func loud(_ text: String) { print(text) }' $prompt '        loud(code.shown())'
harmless $g "the first of two functions on one line" \
  $other 'func quiet() {}; func loud(_ text: String) { print(text) }' $prompt '        quiet()'
says $g "a logger taken as a parameter" 'the function "relate"' \
  $other $'func relate(\n    _ text: String,\n    with journal: Logger\n) {\n    journal.info(text)\n}' \
  $prompt '        relate(code.shown(), with: journal)'
says $g "a wrapper around a logger declared in backticks" 'the function "note"' \
  $other $'let `seededLog` = Logger(subsystem: "seeded", category: "seeded")\nfunc note(_ text: String) { seededLog.info("\\(text)") }' \
  $prompt '        note(code.shown())'
says $g "a wrapper around a second name for the logger type" 'the function "note"' \
  $other $'typealias Journal = Logger\nfunc note(_ text: String) { Journal(subsystem: "seeded", category: "seeded").info("\\(text)") }' \
  $prompt '        note(code.shown())'
says $g "a wrapper whose signature holds a closure" 'the function "note"' \
  $other $'func note(_ text: String, mark: () -> String = { "!" }) {\n    print(text + mark())\n}' \
  $prompt '        note(code.shown())'
says $g "a wrapper around a logger of a third file" 'the function "relate"' \
  $other 'let seededLog = Logger(subsystem: "seeded", category: "seeded")' \
  $third 'func relate(_ text: String) { seededLog.info(text) }' \
  $prompt '        relate(code.shown())'

# A static function is looked for only in a login file that names its type.
says $g "a static wrapper" 'the function "Seeded.shout"' \
  $other $'enum Seeded {\n    static func shout(_ text: String) {\n        print(text)\n    }\n}' \
  $prompt '        Seeded.shout(code.shown())'
says $g "a class wrapper" 'the function "Seeded.shout"' \
  $other 'final class Seeded { class func shout(_ text: String) { print(text) } }' \
  $prompt '        Seeded.shout(code.shown())'
says $g "a static wrapper in an extension" 'the function "Seeded.shout"' \
  $other $'enum Seeded {}\nextension Seeded { static func shout(_ text: String) { print(text) } }' \
  $prompt '        Seeded.shout(code.shown())'
harmless $g "a static wrapper whose type no login file names" \
  $other 'enum Seeded { static func run(_ text: String) { print(text) } }' $prompt '        try process.run()'
harmless $g "a static wrapper whose type another login file names" \
  $other 'enum Seeded { static func shout(_ text: String) { print(text) } }' \
  $prompt '        shout(code.shown())' $policy '        let seeded: Seeded? = nil'

# A type whose making, subscript or call holds a write may not be named in a login file.
teller='the type "Teller"'
says $g "a type that writes when made" "$teller" \
  $other 'struct Teller { init(_ text: String) { print(text) } }' $prompt '        _ = Teller(code.shown())'
says $g "the same, made with .init" "$teller" \
  $other 'struct Teller { init(_ text: String) { print(text) } }' $prompt '        let teller: Teller = .init(code.shown())'
says $g "the same, made with Teller.init" "$teller" \
  $other 'struct Teller { init(_ text: String) { print(text) } }' $prompt '        _ = Teller.init(code.shown())'
says $g "a generic init" "$teller" \
  $other 'struct Teller { init<T>(_ value: T) { print(value) } }' $prompt '        _ = Teller(code.shown())'
says $g "an init that may fail" "$teller" \
  $other 'struct Teller { init?(_ text: String) { print(text) } }' $prompt '        _ = Teller(code.shown())'
says $g "an init after a type inside the type" "$teller" \
  $other $'struct Teller {\n    struct Part {}\n    init(_ text: String) { print(text) }\n}' $prompt '        _ = Teller(code.shown())'
says $g "an init after a value of the type" "$teller" \
  $other $'struct Teller {\n    let name: String\n    init(_ text: String) { print(text); name = text }\n}' $prompt '        _ = Teller(code.shown())'
says $g "an actor whose init writes" "$teller" \
  $other 'actor Teller { init(_ text: String) { print(text) } }' $prompt '        _ = Teller(code.shown())'
says $g "a deinit that writes" "$teller" \
  $other $'final class Teller {\n    let name = "teller"\n    deinit { print(name) }\n}' $prompt '        _ = Teller()'
says $g "an operator that writes" "$teller" \
  $other $'struct Teller {\n    let name = "teller"\n    static func + (a: Teller, b: String) -> Teller { print(b); return a }\n}' \
  $prompt '        _ = Teller() + code.shown()'
says $g "a type that is called as a function" "$teller" \
  $other 'struct Teller { func callAsFunction(_ text: String) { print(text) } }' $prompt '        Teller()(code.shown())'
says $g "a subscript that writes" "$teller" \
  $other $'struct Teller {\n    let count = 0\n    subscript(_ text: String) -> Int { print(text); return count }\n}' \
  $prompt '        _ = Teller()[code.shown()]'
says $g "a type built on a logger" "$teller" \
  $other 'final class Teller: Keeper<Logger> {}' $prompt '        _ = Teller()'
harmless $g "a call of .init inside a function" \
  $other $'struct Quiet {\n    func twin(_ text: String) -> Quiet {\n        let twin = Quiet.init()\n        print(text)\n        return twin\n    }\n    init() {}\n}' \
  $prompt '        let quiet: Quiet? = nil'

# A value that stands for a write: a logger, a logging function under another name, a closure that writes.
logger='the value "seededLog"'
says $g "a logger in another file" "$logger" \
  $other 'let seededLog = Logger(subsystem: "seeded", category: "seeded")' $prompt '        seededLog.info("\(link)")'
says $g "a logger declared in backticks" "$logger" \
  $other 'let `seededLog` = Logger(subsystem: "seeded", category: "seeded")' $prompt '        seededLog.info("\(link)")'
says $g "a logger that may be missing" "$logger" \
  $other 'var seededLog: Logger? = nil' $prompt '        seededLog?.info("\(link)")'
says $g "a logger whose call starts on the next line" "$logger" \
  $other 'let seededLog = Logger()' $prompt $'        seededLog\n            .info(link)'
says $g "a logger declared over two lines" "$logger" \
  $other $'let seededLog =\n    Logger(subsystem: "seeded", category: "seeded")' $prompt '        seededLog.info("\(link)")'
says $g "a logger declared over two lines inside a function" "$logger" \
  $other $'func setUp() {\n    let seededLog =\n        Logger(subsystem: "seeded", category: "seeded")\n    keep(seededLog)\n}' \
  $prompt '        seededLog.info("\(link)")'
says $g "a logger declared by its type inside a function" "$logger" \
  $other $'func setUp() {\n    let seededLog: Logger\n    seededLog = make()\n    keep(seededLog)\n}' \
  $prompt '        seededLog.info("\(link)")'
says $g "a logger as the second value of one let" "$logger" \
  $other 'let seededCount = 1, seededLog = Logger()' $prompt '        seededLog.info("\(link)")'
says $g "a logger as a typed member" "$logger" \
  $other 'struct Seeded { let seededLog: os.Logger }' $prompt '        seededLog.info("\(link)")'
says $g "a logger as a computed static" "$logger" \
  $other 'enum Seeded { static var seededLog: Logger { .init() } }' $prompt '        Seeded.seededLog.info("\(link)")'
says $g "a logger type under another name" 'the value "Journal"' \
  $other 'typealias Journal = Logger' $prompt '        Journal().info("\(link)")'
says $g "a logging function under another name" 'the value "speak"' \
  $other 'let speak: (String) -> Void = Swift.print' $prompt '        speak(code.shown())'
says $g "a logging function cast to another name" 'the value "speak"' \
  $other 'let speak = NSLog as (String) -> Void' $prompt '        speak(code.shown())'
says $g "a stop under another name" 'the value "seededHalt"' \
  $other 'let seededHalt: (String) -> Never = fatalError' $prompt '        seededHalt(code.shown())'
says $g "a closure that writes" 'the value "seededTell"' \
  $other 'let seededTell: (String) -> Void = { text in print(text) }' $prompt '        seededTell(code.shown())'
says $g "a closure that writes, inside a function" 'the value "seededTell"' \
  $other $'func setUp() {\n    let seededTell: (String) -> Void = { text in print(text) }\n    keep(seededTell)\n}' \
  $prompt '        seededTell(code.shown())'
says $g "a closure that writes and may be missing" 'the value "seededTell"' \
  $other 'var seededTell: ((String) -> Void)? = { text in print(text) }' $prompt '        seededTell?(code.shown())'
says $g "a closure that writes on its second line" 'the value "seededTell"' \
  $other $'let seededTell: (String) -> Void = { text in\n    print(text)\n}' $prompt '        seededTell(code.shown())'
says $g "a handle on standard error" 'the value "seededOut"' \
  $other 'let seededOut: FileHandle = .standardError' $prompt '        seededOut.write(Data(code.shown().utf8))'
says $g "a handle from a closure that is called with standard error" 'the value "seededOut"' \
  $other $'let seededOut: FileHandle = { handle in\n    handle\n}(FileHandle.standardError)' \
  $prompt '        seededOut.write(Data(code.shown().utf8))'
says $g "a handle on standard error inside a function" 'the value "seededOut"' \
  $other $'func setUp() {\n    let seededOut: FileHandle = .standardError\n    keep(seededOut)\n}' \
  $prompt '        seededOut.write(Data(code.shown().utf8))'
harmless $g "a longer name that starts like a logger's" \
  $other 'let seededLog = Logger()' $prompt '        _ = seededLogs.count'

# A program cannot be imported: a write there is out of reach, unless a login file sits in the same program.
harmless $g "a wrapper in a program" \
  $lab 'func labNote(_ text: String) { print(text) }' $prompt '        labNote(code.shown())'
says $g "a wrapper in a program that holds a login file" 'the function "labNote"' \
  $lab 'func labNote(_ text: String) { print(text) }' Sources/GatewayLab/AccountLoginLab.swift '        labNote(code.shown())'

# Where the guard cannot tell what a write belongs to, or cannot follow a file, it fails and says where.
says $g "a write at the top of a file" "belongs to nothing this check can name" $other 'print("seeded")'
says $g "a brace that is never closed" "cannot follow this file" $other 'func broken() {'
says $g "a brace that closes nothing" "cannot follow this file" $other '}'
says $g "a string that is never closed" "cannot follow a string" $other 'let broken = "abc'

# What must pass.
harmless $g "forbidden words in the comments of another file" \
  $other $'// print(text), Logger, fatalError(text), try! and a block in """ three quotes\nfunc tidy() {}  // NSLog("%@", text)\nlet seededPlain = 1  // Logger()' \
  $prompt $'        tidy()\n        _ = seededPlain.description'
harmless $g "a comment that names a write inside a function" \
  $other $'func tidy(_ text: String) {\n    // print(text)\n    _ = text  // print(text)\n}' $prompt '        tidy(code.shown())'
harmless $g "a wrapper that nothing calls" $other 'func note(_ text: String) { print(text) }'
harmless $g "a call that no other file wraps" $prompt '        note(code.shown())'
harmless $g "an argument label named stderr" \
  $other 'func outcome(_ r: ProcessResult) -> PDError { .cliFailed(command: "", status: r.status, stderr: r.stderr) }' \
  $prompt '        _ = outcome(result)'
harmless $g "a stop with one plain literal" \
  $other 'func unreachable() -> Never { fatalError("not used") }' $prompt '        unreachable()'
harmless $g "stops that say nothing of their own" \
  $other $'func settle(_ ok: Bool) {\n    precondition(ok, "never b")\n    assert(ok)\n    if !ok { assertionFailure("never a") }\n    if !ok { preconditionFailure() }\n    if !ok { fatalError("never c") }\n}' \
  $prompt '        settle(true)'
harmless $g "an error case named precondition" \
  $other 'func checkedText(_ text: String) throws { throw PDError.precondition("no text") }' \
  $prompt '        try checkedText(code.shown())'
harmless $g "a member named like a stop" \
  $other 'func judge(_ text: String) -> Verdict { Verdict.assertionFailure(text) }' \
  $prompt '        _ = judge(code.shown())'
harmless $g "values declared before an init that may fail and a generic init" \
  $other $'struct Teller {\n    let label = "teller"\n    init?(_ text: String) { print(text) }\n}\nstruct Crier {\n    let title = "crier"\n    init<T>(_ value: T) { print(value) }\n}' \
  $prompt '        _ = label.count + title.count'
harmless $g "a logger that a protocol asks for and no login file uses" \
  $other $'protocol Speaker {\n    var seededLog: Logger { get }\n}'
harmless $g "a file under Sources that is not Swift" Sources/ProfileKit/Core/Seeded.txt 'print(text) {'
harmless $g "an import of OSLog in a file that writes nothing" \
  $other $'import OSLog\nfunc plain() {}' $prompt '        plain()'
harmless $g "a value made from a parameter named stdout" \
  $other $'func decodeSeeded(_ stdout: String) -> Int {\n    guard let seededValue = Int(stdout) else { return 0 }\n    return seededValue\n}' \
  $prompt '        _ = seededValue.description'
harmless $g "a pipe set as the standard error of a process" \
  $other 'func wire(_ process: Process, _ pipe: Pipe) { process.standardError = pipe }' $prompt '        wire(process, pipe)'
harmless $g "names that only hold the word print" \
  $other $'func blueprint(_ text: String) -> String { text }\nfunc imprint(_ text: String) -> String { text }' \
  $prompt $'        _ = blueprint(code.shown())\n        _ = imprint(code.shown())'
harmless $g "descriptors other than 1 and 2" \
  $other 'func far(_ text: String) { _ = write(12, text, text.utf8.count); _ = FileHandle(fileDescriptor: 12) }' \
  $prompt '        far(code.shown())'
harmless $g "a requirement of a protocol, before a function that writes" \
  $other $'protocol Speaker {\n    func voice(_ text: String)\n    var name: String { get }\n}\nfunc loud(_ text: String) { print(text) }' \
  $prompt '        speaker.voice(code.shown())'
harmless $g "strings that hold braces, slashes and quotes" \
  $other 'func seededShapes(_ text: String) -> String {
    let a = "https://example.com/{x}"
    let b = #"raw "quoted" \(text) } { // not a comment"#
    let c = "n \(text.map { "\($0)}" }.joined()) {"
    let d = """
        { { not code } "
        """
    return a + b + c + d
}' \
  $prompt '        _ = seededShapes(code.shown())'
clean $g

g=guard_login_lock_name
own=Sources/ProfileKit/Plans/AccountLoginLock.swift
clean $g
seeded $g "the lock's name in another file" $other 'let name = "login.lock"'
seeded $g "the lock's name in a comment in another file" Sources/ProfileKit/Plans/AppLock.swift '// The login keeps login.lock beside this one.'
seeded $g "the lock's name in a file of another part of the app" Sources/DeckPresenter/Seeded.swift 'let name = "login.lock"'
seeded $g "the lock's name in a file of the same name in another folder" Sources/ProfileKit/CLI/AccountLoginLock.swift 'let name = "login.lock"'
seeded $g "a line elsewhere that also names the lock's own file" $other "// $own: login.lock"
seeded $g "the lock's name in a file whose longer name starts like its own file's" ${own}.orig 'let name = "login.lock"'
harmless $g "the lock's name once more in its own file" $own '// login.lock, once more.'
harmless $g "names that only look like the lock's" $other 'let names = ["login-lock", "loginXlock", "login.loc"]'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other 'let name = "login.lock"'
missing $g Sources
clean $g

g=guard_login_browser_name
own=Sources/ProfileKit/CLI/AccountLoginEnvironment.swift
clean $g
seeded $g "the variable set where Claude Code is run" Sources/ProfileKit/CLI/ClaudeCLI.swift 'let more = ["BROWSER": "/usr/bin/true"]'
seeded $g "the variable in a comment in another file" $other '// The child gets "BROWSER" from here.'
seeded $g "the variable in a file of another part of the app" Sources/ProfileDeckUI/Seeded.swift 'let name = "BROWSER"'
seeded $g "the variable in a file of the same name in another folder" Sources/ProfileKit/Plans/AccountLoginEnvironment.swift 'let name = "BROWSER"'
seeded $g "a line elsewhere that also names the variable's own file" $other "// $own: \"BROWSER\""
seeded $g "the variable in a file whose longer name starts like its own file's" ${own}.orig 'let name = "BROWSER"'
harmless $g "the variable once more in its own file" $own '// "BROWSER", once more.'
harmless $g "the word without its quotes, and longer names that hold it" $other '// BROWSER is one thing; "BROWSER_PATH" and "MY_BROWSER" are others.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other 'let name = "BROWSER"'
missing $g Sources
clean $g

g=guard_login_stream_call
own=Sources/ProfileDeckUI/AccountLogin/AccountLoginRunner.swift
home=Sources/ProfileKit/Core/Subprocess.swift
call='let child = Subprocess.stream(path, [], environment: [], workingFolder: "/", output: .discarded, errors: .discarded) { _ in }'
clean $g
seeded $g "the call in another file" $other "$call"
seeded $g "the call in another file of the login's own folder" Sources/ProfileDeckUI/AccountLogin/Seeded.swift "$call"
seeded $g "the call where Claude Code is run" Sources/ProfileKit/CLI/ClaudeCLI.swift "$call"
seeded $g "the call in a comment in another file" Sources/DeckPresenter/Seeded.swift '// Start it with Subprocess.stream(path) instead.'
seeded $g "the call in a file of the same name in another folder" Sources/ProfileDeckUI/Model/AccountLoginRunner.swift "$call"
seeded $g "the call in a file named like the function's own, in another folder" Sources/ProfileKit/CLI/Subprocess.swift "$call"
seeded $g "a line elsewhere that also names the runner's file" $other "// $own: Subprocess.stream("
seeded $g "the call in a file whose longer name starts like the runner's" ${own}.orig "$call"
seeded $g "the call in a file whose longer name starts like the function's own file's" ${home}.orig "$call"
harmless $g "the call once more in the runner" $own '// Subprocess.stream(, once more.'
harmless $g "the call named in the file that holds the function" $home '// Subprocess.stream(, named here.'
harmless $g "the other way to run a program, and the same name on other things" $other \
  $'let listed = Subprocess.run("/bin/ls", [])\nlet a = feed.stream(1)\nlet b = Feed.stream(2)\nlet c = subprocess.stream(3)\n// Subprocess.stream is named here without a call; Subprocess.streamed( is another name.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other "$call"
missing $g Sources
clean $g

g=guard_login_no_clipboard
folder=Sources/ProfileDeckUI/AccountLogin/Seeded.swift
copy='NSPasteboard.general.setString(text, forType: .string)'
clean $g
seeded $g "the clipboard in a new file of the login's folder" $folder "$copy"
seeded $g "the clipboard in a login file of another part of the app" Sources/DeckPresenter/AccountLoginPrompt.swift "$copy"
seeded $g "the clipboard in a new login file elsewhere" Sources/ProfileKit/CLI/AccountLoginSeeded.swift "$copy"
seeded $g "the clipboard in a file whose name holds the login's in small letters" Sources/ProfileKit/Core/seeded-accountlogin-parts.swift "$copy"
seeded $g "the clipboard in a folder whose name holds the login's in other letters" Sources/ProfileKit/OldACCOUNTLOGINParts/Seeded.swift "$copy"
seeded $g "the clipboard in a folder inside the login's folder" Sources/ProfileDeckUI/AccountLogin/Parts/Seeded.swift "$copy"
seeded $g "the clipboard in the relay program" Sources/OrneticLinkRelay/main.swift "$copy"
seeded $g "the clipboard in a new file of the relay program" Sources/OrneticLinkRelay/Seeded.swift "$copy"
seeded $g "the clipboard in a folder inside the relay program's" Sources/OrneticLinkRelay/Parts/Seeded.swift "$copy"
seeded $g "the clipboard named only in a comment" $folder '// The link could go to NSPasteboard from here.'
seeded $g "the clipboard under a name in small letters" $folder 'let board = pasteboard(named: "general")'
seeded $g "another clipboard" $folder 'UIPasteboard.general.string = text'
seeded $g "the command that copies" $folder 'let tool = "/usr/bin/pbcopy"'
seeded $g "the command that pastes" $folder 'let tool = "/usr/bin/pbpaste"'
seeded $g "the command that copies, in capital letters" $folder 'let tool = "PBCOPY"'
seeded $g "the clipboard in a login file that is not Swift" Sources/ProfileDeckUI/AccountLogin/seeded.txt 'pbcopy < link'
harmless $g "the clipboard in a file that is no part of the login" $other "$copy"
harmless $g "the clipboard once more in the files that use it today" \
  Sources/ProfileDeckUI/Views/QuickAddView.swift "// $copy" \
  Sources/ProfileDeckUI/Views/GatewayPage.swift "// $copy" \
  Sources/ProfileDeckUI/App/UITest.swift "// $copy"
harmless $g "a line elsewhere that names a login file and the relay program beside the clipboard" $other \
  "// Sources/ProfileDeckUI/AccountLogin/AccountLoginRunner.swift and Sources/OrneticLinkRelay/main.swift: NSPasteboard, pbcopy"
harmless $g "files whose names only look like the login's or the relay program's" \
  Sources/ProfileKit/Core/AccountLogSeeded.swift "$copy" \
  Sources/ProfileKit/Core/AccountSeededLogin.swift "$copy" \
  Sources/OrneticLinkRelayOld/Seeded.swift "$copy"
harmless $g "words in a login file that only look like the clipboard's" $folder \
  '// Paste board, paste-board, pb copy, pbcop, bpaste and clipboard are other words.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $folder "$copy"
missing $g Sources
clean $g

g=guard_sources_no_links
clean $g
# One link at a time is made in the copy; the guard must fail and name it. The link is then taken away.
ln -s AccountLoginPrompt.swift "$root/Sources/DeckPresenter/Linked.swift" || bad+=("could not make a link to a file")
within $g "a link to a file beside it" "Sources/DeckPresenter/Linked.swift" .
rm -f -- "$root/Sources/DeckPresenter/Linked.swift"
ln -s ../ProfileKit "$root/Sources/DeckPresenter/Kit" || bad+=("could not make a link to a folder")
within $g "a link to a folder" "Sources/DeckPresenter/Kit" .
rm -f -- "$root/Sources/DeckPresenter/Kit"
ln -s /nowhere/at/all.swift "$root/Sources/ProfileDeckUI/AccountLogin/Gone.swift" || bad+=("could not make a link to nothing")
within $g "a link to nothing, in the login's folder" "Sources/ProfileDeckUI/AccountLogin/Gone.swift" .
rm -f -- "$root/Sources/ProfileDeckUI/AccountLogin/Gone.swift"
ln -s "$root/Sources/OrneticLinkRelay/main.swift" "$root/Sources/OrneticLinkRelay/again.swift" || bad+=("could not make a link by a whole path")
within $g "a link by a whole path, in the relay program" "Sources/OrneticLinkRelay/again.swift" .
rm -f -- "$root/Sources/OrneticLinkRelay/again.swift"
ln -s ../scripts "$root/Sources/Outside" || bad+=("could not make a link out of Sources")
within $g "a link right under Sources that leads out of it" "Sources/Outside" .
rm -f -- "$root/Sources/Outside"
mkdir -p "$root/Sources/ProfileKit/Deep/Deeper" && ln -s ../../Core/Subprocess.swift "$root/Sources/ProfileKit/Deep/Deeper/.hidden.swift" \
  || bad+=("could not make a hidden link in new folders")
within $g "a hidden link in new folders" "Sources/ProfileKit/Deep/Deeper/.hidden.swift" .
rm -rf -- "$root/Sources/ProfileKit/Deep"
# With two links there, each of them is named.
ln -s AccountLoginPrompt.swift "$root/Sources/DeckPresenter/First.swift" && ln -s ../ProfileKit "$root/Sources/ProfileDeck/Second" \
  || bad+=("could not make two links")
within $g "the first of two links" "Sources/DeckPresenter/First.swift" .
within $g "the second of two links" "Sources/ProfileDeck/Second" .
rm -f -- "$root/Sources/DeckPresenter/First.swift" "$root/Sources/ProfileDeck/Second"
harmless $g "new plain files, one of them named like a link and telling how to make one" \
  Sources/DeckPresenter/Linked.swift '// ln -s AccountLoginPrompt.swift Linked.swift would make a link; this file is none.' \
  Sources/ProfileKit/Deep/Plain.swift '// A plain file in a new folder.'
rm -rf -- "$root/Sources/ProfileKit/Deep"
failing $g find 1
missing $g Sources
clean $g

g=guard_login_session_file
own=Sources/ProfileDeckUI/AccountLogin/SystemAuthSession.swift
bring='import AuthenticationServices'
open='let session = ASWebAuthenticationSession(url: address, callback: .customScheme("seeded")) { _, _ in }'
clean $g
seeded $g "the framework brought into another file" $other "$bring"
seeded $g "the session opened in another file" Sources/ProfileDeckUI/Model/Seeded.swift "$open"
seeded $g "the session named in a comment in another file" Sources/DeckPresenter/Seeded.swift '// An ASWebAuthenticationSession could be opened from here.'
seeded $g "the framework named in a comment in another file" $other '// AuthenticationServices would be needed for that.'
seeded $g "the framework in a new file of the login's own folder" $folder "$bring"
seeded $g "the session's helper in another file of the login" Sources/ProfileDeckUI/AccountLogin/AccountLoginLive.swift \
  'extension Seeded: ASWebAuthenticationPresentationContextProviding {}'
seeded $g "SwiftUI's own name for the session" Sources/ProfileDeckUI/Views/Seeded.swift '    @Environment(\.webAuthenticationSession) private var session'
seeded $g "the framework under a name in small letters" $other '// authenticationservices, in small letters.'
seeded $g "the framework in the relay program" Sources/OrneticLinkRelay/Seeded.swift "$bring"
seeded $g "the framework in a file of the same name in another folder" Sources/ProfileDeckUI/Model/SystemAuthSession.swift "$bring"
seeded $g "a line elsewhere that also names the session's own file" $other "// $own: $bring"
seeded $g "the framework in a file whose longer name starts like its own file's" ${own}.orig "$bring"
seeded $g "the framework in a folder whose name starts like its own file's" "${own}:more/Seeded.swift" "$bring"
rmdir -- "$root/${own}:more" || bad+=("could not remove the folder named like the session's file")
seeded $g "the framework in a file that is not Swift" Sources/ProfileDeckUI/AccountLogin/seeded.h '#import <AuthenticationServices/AuthenticationServices.h>'
says $g "the other file is the one listed" "$other" $other "$bring"
harmless $g "the session and its framework once more in their own file" $own '// ASWebAuthenticationSession and AuthenticationServices, once more.'
harmless $g "names that only look like the session's" $other \
  '// SystemAuthSession.open, SystemAuthSessionTests, AuthenticationService, Authentication Services, WebAuthn and a web authentication are other things.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other "$bring"
missing $g Sources
clean $g

g=guard_no_web_view
views=Sources/ProfileDeckUI/Views/Seeded.swift
clean $g
seeded $g "the web view framework brought into a file" $other 'import WebKit'
seeded $g "a web view made in a view" $views 'let page = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())'
seeded $g "SwiftUI's web view in a view" $views '        WebView(url: address)'
seeded $g "a web view named only in a comment" Sources/DeckPresenter/Seeded.swift '// A WKWebView could show the page from here.'
seeded $g "the framework named only in a comment" $other '// WebKit would be needed for that.'
seeded $g "SwiftUI's web view named only in a comment" $views '// A WebView would show the page here.'
seeded $g "SwiftUI's web view as the last word of a line" $other '    let shown: WebView'
seeded $g "SwiftUI's web view as the first word of a line" $other 'WebView(page)'
seeded $g "the framework brought in with SwiftUI's part of it" $views 'import _WebKit_SwiftUI'
seeded $g "one type of the framework brought in" $other 'import class WebKit.WKWebView'
seeded $g "the framework asked for by a check" $other '#if canImport(WebKit)'
seeded $g "the older framework" $other 'import WebKitLegacy'
seeded $g "the store of a web view's cookies" $other 'let store = WKWebsiteDataStore.nonPersistent()'
seeded $g "a web view found by its name in text" $other 'let kind: AnyClass? = NSClassFromString("WKWebView")'
seeded $g "a web view in a new file of the login's folder" $folder 'let page = WKWebView()'
seeded $g "the framework in the file that opens the system's login window" Sources/ProfileDeckUI/AccountLogin/SystemAuthSession.swift 'import WebKit'
seeded $g "the framework in the relay program" Sources/OrneticLinkRelay/Seeded.swift 'import WebKit'
seeded $g "the framework in a file that is not Swift" Sources/CGatewayCodec/include/seeded.h '#import <WebKit/WebKit.h>'
says $g "the line is shown with its file and its number" "$other:1:import WebKit" $other 'import WebKit'
harmless $g "words that only look like a web view's" $other \
  $'let agent = "Mozilla/5.0 (Macintosh) AppleWebKit/605.1.15 (KHTML, like Gecko)"\nlet webView = 1\nstruct PreviewWebViewless {}\nstruct CobwebView {}\n// A web view, a webview, -webkit-box, webkit, WebViewModel, MyWKWebThing and SystemAuthSession are other words.'
failing $g grep 1
failing $g grep 1 $other 'import WebKit'
missing $g Sources
clean $g

g=guard_codex_login_file
own=Sources/ProfileKit/Codex/LoginFile.swift
name='let name = "auth.json"'
clean $g
seeded $g "the file's name in another part of the app" $other 'let file = home.appendingPathComponent("auth.json")'
seeded $g "the file's name only in a comment" $other '// Codex keeps it in auth.json.'
seeded $g "the file's name in another file of the Codex code" Sources/ProfileKit/Codex/Seeded.swift "$name"
seeded $g "the file's name in a file of the same name in another folder" Sources/ProfileKit/Core/LoginFile.swift "$name"
seeded $g "the file's name in a copy kept beside the one file" ${own}.orig "$name"
seeded $g "the file's name in a folder named like the one file" "${own}:1:/Seeded.swift" "$name"
seeded $g "the file's name in a login file" $folder "$name"
seeded $g "the file's name in the relay program" $relay "$name"
seeded $g "the file's name in a file that is not Swift" Sources/CGatewayCodec/include/seeded.h '// auth.json'
says $g "the file that holds the name is listed" "$other" $other "$name"
harmless $g "the name once more in the one file" $own '// auth.json, once more.'
harmless $g "names that only look like it" $other $'let a = "authXjson"\nlet b = "auth_json"\nlet c = "auth.js"\nlet d = "author.json"\n// The auth file, a json file.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other "$name"
missing $g Sources
clean $g

g=guard_claude_login_file
own=Sources/ProfileKit/Links/Links.swift
name='let name = ".credentials.json"'
clean $g
seeded $g "the file's name in another part of the app" $other 'let file = home.appendingPathComponent(".credentials.json")'
seeded $g "the file's name only in a comment" $other '// Claude Code keeps it in .credentials.json.'
seeded $g "the file's name in another file beside the one file" Sources/ProfileKit/Links/Seeded.swift "$name"
seeded $g "the file's name in a file of the same name in another folder" Sources/ProfileKit/Core/Links.swift "$name"
seeded $g "the file's name in a copy kept beside the one file" ${own}.orig "$name"
seeded $g "the file's name in a folder named like the one file" "${own}:1:/Seeded.swift" "$name"
seeded $g "the file's name in a login file" $folder "$name"
seeded $g "the file's name in the relay program" $relay "$name"
seeded $g "the file's name in a file that is not Swift" Sources/CGatewayCodec/include/seeded.h '// .credentials.json'
says $g "the file that holds the name is listed" "$other" $other "$name"
harmless $g "the name once more in the one file" $own '// .credentials.json, once more.'
harmless $g "names that only look like it" $other $'let a = "credentials.json"\nlet b = ".credentials-json"\nlet c = ".credentialsXjson"\nlet d = ".credentials"\n// The credentials, a json file.'
failing $g grep 1
failing $g grep 2
failing $g grep 2 $other "$name"
missing $g Sources
clean $g

g=guard_no_log_out
clean $g
seeded $g "a function that ends a login" $other 'func logout() {}'
seeded $g "the words only in a comment" $other '// Then log out of the account.'
seeded $g "the words as the last of a line" $other '// The person can log out'
seeded $g "the words on a button" Sources/ProfileDeckUI/Views/Seeded.swift 'Button("Log Out") {}'
seeded $g "the words in capital letters" $other 'let key = "LOGOUT"'
seeded $g "the words inside a longer name" $other 'struct LogOutcome {}'
seeded $g "the words inside another longer name" $other 'let logOutput = 1'
seeded $g "the words as an argument for a tool" Sources/ProfileKit/Codex/Seeded.swift 'let args = ["logout"]'
seeded $g "the words in a login file" $folder 'func logout() {}'
seeded $g "the words in the relay program" $relay 'func logout() {}'
seeded $g "the words in a file that is not Swift" Sources/CGatewayCodec/include/seeded.h '// logout'
says $g "the line is shown with its file and its number" "$other:1:func logout() {}" $other 'func logout() {}'
harmless $g "words that only look like them" $other $'// A catalog outline; a blog outage; a login; logs; a layout; log in; logged; lockout.\nlet outlog = 1'
failing $g grep 1
failing $g grep 1 $other 'func logout() {}'
missing $g Sources
clean $g

g=guard_no_mcp_list
clean $g
seeded $g "the two arguments side by side" $other 'let args = ["mcp", "list"]'
seeded $g "the two arguments with no space between" $other 'let args = ["mcp","list"]'
seeded $g "the two arguments with more space between" $other 'let args = ["mcp",   "list"]'
seeded $g "the two arguments with a tab between" $other $'let args = ["mcp",\t"list"]'
seeded $g "the two arguments after another one" $other 'let args = ["--json", "mcp", "list"]'
seeded $g "the two arguments only in a comment" $other '// It would run "mcp", "list" for that.'
seeded $g "the two arguments in the Codex code" Sources/ProfileKit/Codex/Seeded.swift 'let args = ["mcp", "list"]'
seeded $g "the two arguments in a login file" $folder 'let args = ["mcp", "list"]'
says $g "the line is shown with its file and its number" "$other:1:let args = [\"mcp\", \"list\"]" $other 'let args = ["mcp", "list"]'
harmless $g "other arguments, and the words on their own" $other $'let a = ["mcp", "add"]\nlet b = ["list", "mcp"]\nlet c = ["mcp", "get", "list"]\nlet d = "mcp list"\n// mcp, list'
failing $g grep 1
failing $g grep 1 $other 'let args = ["mcp", "list"]'
missing $g Sources
clean $g

g=guard_codex_no_output
codex=Sources/ProfileKit/Codex/Seeded.swift
clean $g
seeded $g "a program run with its output kept" $codex 'let got = Subprocess.run("/bin/ls", [])'
seeded $g "what a program printed" $codex 'let text = result.stdout'
seeded $g "what a program printed as errors" $codex 'let text = result.stderr'
seeded $g "a process of its own" $codex 'let job = Process()'
seeded $g "the call named only in a comment" $codex '// Subprocess.run( is not used here.'
seeded $g "a process in the file that looks for the login file" Sources/ProfileKit/Codex/LoginFile.swift 'let job = Process()'
seeded $g "a process in a folder inside the Codex code" Sources/ProfileKit/Codex/Parts/Seeded.swift 'let job = Process()'
seeded $g "a process in a file that is not Swift" Sources/ProfileKit/Codex/seeded.txt 'Process()'
says $g "the line is shown with its file and its number" "$codex:1:let job = Process()" $codex 'let job = Process()'
harmless $g "the same things outside the Codex code" $other $'let got = Subprocess.run("/bin/ls", [])\nlet text = got.stdout + got.stderr\nlet job = Process()'
harmless $g "names that only look like them" $codex $'let a = Subprocess.runs\nlet b = stdout\nlet c = stderr\nlet d = ProcessInfo.processInfo\nlet e = Process.self\n// A process, a subprocess, a run.'
failing $g grep 1
failing $g grep 1 $codex 'let job = Process()'
missing $g Sources/ProfileKit/Codex
missing $g Sources
clean $g

g=guard_grok_no_output
grok=Sources/ProfileKit/Grok/Seeded.swift
clean $g
seeded $g "a program run with its output kept" $grok 'let got = Subprocess.run("/bin/ls", [])'
seeded $g "what a program printed" $grok 'let text = result.stdout'
seeded $g "what a program printed as errors" $grok 'let text = result.stderr'
seeded $g "a process of its own" $grok 'let job = Process()'
seeded $g "the call named only in a comment" $grok '// Subprocess.run( is not used here.'
seeded $g "a process in a folder inside the Grok code" Sources/ProfileKit/Grok/Parts/Seeded.swift 'let job = Process()'
seeded $g "a process in a file that is not Swift" Sources/ProfileKit/Grok/seeded.txt 'Process()'
says $g "the line is shown with its file and its number" "$grok:1:let job = Process()" $grok 'let job = Process()'
harmless $g "the same things outside the Grok code" $other $'let got = Subprocess.run("/bin/ls", [])\nlet text = got.stdout + got.stderr\nlet job = Process()'
harmless $g "names that only look like them" $grok $'let a = Subprocess.runs\nlet b = stdout\nlet c = stderr\nlet d = ProcessInfo.processInfo\nlet e = Process.self\n// A process, a subprocess, a run.'
failing $g grep 1
failing $g grep 1 $grok 'let job = Process()'
missing $g Sources/ProfileKit/Grok
missing $g Sources
clean $g

g=guard_login_hand_over
policy=Sources/DeckPresenter/AccountLoginLinkPolicy.swift
prompt=Sources/DeckPresenter/AccountLoginPrompt.swift
coordinator=Sources/ProfileDeckUI/AccountLogin/AccountLoginCoordinator.swift
window=Sources/ProfileDeckUI/AccountLogin/AccountLoginWindow.swift
give='let address = link.handOver()'
show='let text = code.shown()'
clean $g
# The link's address.
seeded $g "the link's address asked for in another part of the app" $other "$give"
seeded $g "the link's address asked for in the app's model" Sources/ProfileDeckUI/Model/Seeded.swift "$give"
seeded $g "the link's function named only in a comment" $other '// handOver() gives the address.'
seeded $g "the link's function taken by its name" $other 'let give = link.handOver'
seeded $g "the link's function as the first word of a line" $other 'handOver()'
seeded $g "the link's address asked for in a new file of the login's folder" $folder "$give"
seeded $g "the link's address asked for in the login window" $window "$give"
seeded $g "the link's address asked for where the code is kept" $prompt "$give"
seeded $g "the link's address asked for in the relay program" $relay "$give"
seeded $g "the link's address asked for in a file of the same name in another folder" Sources/ProfileDeckUI/Model/AccountLoginCoordinator.swift "$give"
seeded $g "the link's address asked for in a copy kept beside an allowed file" ${policy}.orig "$give"
seeded $g "the link's address asked for in a folder named like an allowed file" "${coordinator}:1:/Seeded.swift" "$give"
seeded $g "the link's address asked for on a line that names an allowed file" $other "$give // $policy:"
seeded $g "the link's address asked for in a file that is not Swift" Sources/CGatewayCodec/include/seeded.h '// link.handOver()'
# The code's characters.
seeded $g "the code's characters asked for in another part of the app" $other "$show"
seeded $g "the code's characters asked for in the app's own folder" Sources/ProfileDeckUI/App/Seeded.swift "$show"
seeded $g "the code's characters asked for where an attempt's end is kept" Sources/ProfileDeckUI/AccountLogin/AccountLoginEnding.swift 'func text(_ code: AccountLoginCode?) -> String? { code?.shown() }'
seeded $g "the code's characters asked for in the coordinator" $coordinator "$show"
seeded $g "the code's characters asked for where the link is kept" $policy "$show"
seeded $g "the code's characters asked for in the relay program" $relay "$show"
seeded $g "the code's characters asked for with a space before the bracket" $other 'let text = code.shown ()'
seeded $g "the code's characters asked for on a line of its own" $other '    .shown()'
seeded $g "the code's characters asked for from inside its own type, in another file" $other 'extension AccountLoginCode { var text: String { shown() } }'
seeded $g "the code's function named in a comment" $other '// shown() gives the characters.'
seeded $g "the code's characters asked for in a file of the same name in another folder" Sources/ProfileDeckUI/Model/AccountLoginWindow.swift "$show"
seeded $g "the code's characters asked for in a copy kept beside an allowed file" ${prompt}.orig "$show"
seeded $g "the code's characters asked for in a folder named like an allowed file" "${window}:1:/Seeded.swift" "$show"
seeded $g "the code's characters asked for on a line that names an allowed file" $other "$show // $prompt:"
# What the guard prints.
says $g "the file that asks for the address is listed" "the link's handOver is named in:"$'\n'"$other" $other "$give"
says $g "the file that asks for the characters is listed" "the code's shown() is called in:"$'\n'"$other" $other "$show"
says $g "the link's file is listed when both are asked for" "the link's handOver is named in:"$'\n'"$other" $other "$give" $relay "$show"
says $g "the code's file is listed when both are asked for" "the code's shown() is called in:"$'\n'"$relay" $other "$give" $relay "$show"
# The two functions as they are declared today.
changed $g "the link's function under another name" $policy 'public func handOver() -> URL?' 'public func address() -> URL?'
changed $g "the link's function giving text" $policy 'public func handOver() -> URL?' 'public func handOver() -> String?'
changed $g "the code's function under another name" $prompt 'public func shown() -> String' 'public func characters() -> String'
changed $g "the code's function giving bytes" $prompt 'public func shown() -> String' 'public func shown() -> [UInt8]'
missing $g $policy
missing $g $prompt
harmless $g "each function named once more in the two files that may" \
  $policy '// handOver(), once more.' $coordinator '// link.handOver(), once more.' $prompt '// shown(), once more.' $window '// code.shown(), once more.'
harmless $g "names that only look like them" $other \
  $'let a = handOverride\nlet b = isShown(1)\nlet c = wasShown(x)\nlet d = shownNow()\nlet e = ask.shown\nself.shown = shown\nlet f = unshown(1)\nlet g = handOver2\n// Accounts are shown (two kinds). A handOverNow and a rehandOver are other words; so is hand over.'
failing $g grep 1
failing $g grep 2
failing $g grep 3
failing $g grep 4
failing $g grep 5
failing $g grep 6
failing $g grep 4 $other "$give"
failing $g grep 6 $other "$show"
missing $g Sources
clean $g

for g in guard_login_argument guard_launcher_quoting guard_login_no_logging guard_login_lock_name guard_login_browser_name guard_login_stream_call guard_login_no_clipboard guard_sources_no_links guard_login_session_file guard_no_web_view \
    guard_codex_login_file guard_claude_login_file guard_no_log_out guard_no_mcp_list guard_codex_no_output guard_grok_no_output guard_login_hand_over; do
  print -r -- "$g: passes when clean, caught ${caught[$g]:-0} seeded cases, passed ${passed[$g]:-0} harmless ones"
done
if (( ${#bad} )); then print -rl -- "${bad[@]}"; exit 1; fi
