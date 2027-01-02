import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// Reading Codex's code step: the exact recorded block passes however it is cut into reads, nothing is accepted
/// before the closing line, and anything else is refused.
@Suite struct AccountLoginPromptTests {
    typealias Prompt = AccountLoginPrompt
    typealias Step = AccountLoginPrompt.Step

    static let esc = "\u{1B}"
    static let blue = "\u{1B}[94m", gray = "\u{1B}[90m", reset = "\u{1B}[0m"
    static let code = "ABCD-12345"

    static let closing = "Continue only if you started this login in Codex. If a website or another person gave you this code, cancel."

    /// The fourteen lines Codex 0.180.0 wrote when the code step was recorded, colour codes included.
    static func lines(code: String = code) -> [String] {
        [
            "",
            "Welcome to Codex [v\(gray)0.180.0\(reset)]",
            "\(gray)OpenAI's command-line coding agent\(reset)",
            "",
            "Follow these steps to sign in with ChatGPT using device code authorization:",
            "",
            "1. Open this link in your browser and sign in to your account",
            "   \(blue)https://auth.openai.com/codex/device\(reset)",
            "",
            "2. Enter this one-time code \(gray)(expires in 15 minutes)\(reset)",
            "   \(blue)\(code)\(reset)",
            "",
            "\(gray)\(closing)\(reset)",
            "",
        ]
    }

    static func text(_ lines: [String] = lines()) -> String { lines.map { $0 + "\n" }.joined() }
    static func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
    static func fresh() -> Prompt { Prompt(.codex_0_180_0) }

    /// The whole text in one read at time zero.
    static func whole(_ s: String) -> (Step, Prompt) {
        var p = fresh()
        let step = p.read(bytes(s), at: 0)
        return (step, p)
    }

    static func shown(_ step: Step) -> String? {
        if case .accepted(let code) = step { code.shown() } else { nil }
    }

    /// The recorded lines with one of them replaced.
    static func replacing(_ index: Int, with line: String) -> String {
        var l = lines()
        l[index] = line
        return text(l)
    }

    // MARK: The exact block

    @Test func theExactBlockPasses() {
        let (step, p) = Self.whole(Self.text())
        #expect(Self.shown(step) == Self.code)
        #expect(p.isComplete && !p.isRefused)
        #expect(p.accepted?.shown() == Self.code)
        #expect(Self.text().count == 476, "the recorded size with a ten-character code")
    }

    @Test func theBlockWithoutColourCodesPasses() {
        let plain = Self.text().replacingOccurrences(of: Self.blue, with: "")
            .replacingOccurrences(of: Self.gray, with: "").replacingOccurrences(of: Self.reset, with: "")
        #expect(!plain.contains(Self.esc))
        #expect(Self.shown(Self.whole(plain).0) == Self.code)
    }

    @Test func aBlockSplitAcrossReadsPasses() {
        let all = Self.bytes(Self.text())
        let closingEnds = Self.bytes(Self.text(Array(Self.lines().prefix(13)))).count

        // One byte at a time: nothing until the closing line's end, then the code exactly once.
        var p = Self.fresh()
        var accepted = 0
        for (i, byte) in all.enumerated() {
            let step = p.read([byte], at: Double(i) / 1000)
            if i + 1 < closingEnds {
                #expect(step == .more, "byte \(i)")
                #expect(p.accepted == nil && !p.isComplete)
            } else if i + 1 == closingEnds {
                #expect(Self.shown(step) == Self.code)
                accepted += 1
            } else {
                #expect(step == .more)
            }
        }
        #expect(accepted == 1 && p.isComplete)

        // Cut in two at every place.
        for cut in 0...all.count {
            var q = Self.fresh()
            let first = q.read(all[..<cut], at: 1)
            let second = q.read(all[cut...], at: 2)
            if cut >= closingEnds {
                #expect(Self.shown(first) == Self.code && second == .more, "cut at \(cut)")
            } else {
                #expect(first == .more && Self.shown(second) == Self.code, "cut at \(cut)")
            }
            #expect(q.accepted?.shown() == Self.code)
        }
    }

    @Test func emptyReadsChangeNothing() {
        var p = Self.fresh()
        #expect(p.read([], at: 0) == .more)
        #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(p.read([], at: 500) == .more)
        #expect(p.isComplete)
    }

    @Test func aCodeOfAnyAllowedShapePasses() {
        for code in ["A", "0", "ABCD-EFGH", "ABCDEFGH12345678", "----", "Z9-Z9-Z9"] {
            #expect(Self.shown(Self.whole(Self.text(Self.lines(code: code))).0) == code, "\(code)")
        }
    }

    // MARK: Lines before the block

    @Test func linesBeforeTheBlockPassOnlyIfRecorded() {
        let l = Self.lines()
        let block = Array(l[7...])

        // Some or all of the recorded lines may be missing, as long as the rest keep their order.
        #expect(Self.shown(Self.whole(Self.text(block)).0) == Self.code)
        #expect(Self.shown(Self.whole(Self.text([l[1], l[6]] + block)).0) == Self.code)
        #expect(Self.shown(Self.whole(Self.text(Array(l[4...]))).0) == Self.code)

        // A line that was never recorded.
        for extra in ["Update available!", " ", "Welcome to Codex", "Welcome to Codex [v0.173.0]", "warning: something",
                      "https://example.org/", "1. Open this link in your browser and sign in to your account "] {
            #expect(Self.whole(Self.text([extra] + l)).0 == .refused, "\"\(extra)\" first")
            var inside = l
            inside.insert(extra, at: 5)
            #expect(Self.whole(Self.text(inside)).0 == .refused, "\"\(extra)\" inside")
            var last = l
            last.insert(extra, at: 7)
            #expect(Self.whole(Self.text(last)).0 == .refused, "\"\(extra)\" just before the address")
        }

        // A recorded line twice, or out of its order.
        #expect(Self.whole(Self.text([l[1], l[1]] + block)).0 == .refused)
        #expect(Self.whole(Self.text([l[6], l[4]] + block)).0 == .refused)
        #expect(Self.whole(Self.text([l[2], l[1]] + block)).0 == .refused)
        // One empty line more than was recorded.
        #expect(Self.whole(Self.text(["", "", "", ""] + block)).0 == .refused)
        #expect(Self.shown(Self.whole(Self.text(["", "", ""] + block)).0) == Self.code)
    }

    @Test func neverMoreThanEightLinesOr4096BytesBeforeTheBlock() {
        let block = Array(Self.lines()[7...])
        var many = Prompt.Recorded.codex_0_180_0
        many.before = (1...9).map { "line \($0)" }
        var p = Prompt(many)
        #expect(Self.shown(p.read(Self.bytes(Self.text(Array(many.before.prefix(8)) + block)), at: 0)) == Self.code)
        var q = Prompt(many)
        #expect(q.read(Self.bytes(Self.text(many.before + block)), at: 0) == .refused)

        var wide = Prompt.Recorded.codex_0_180_0
        wide.before = (1...4).map { String(repeating: "\($0)", count: 1200) }
        var r = Prompt(wide)
        #expect(Self.shown(r.read(Self.bytes(Self.text(Array(wide.before.prefix(3)) + block)), at: 0)) == Self.code)
        var s = Prompt(wide)
        #expect(s.read(Self.bytes(Self.text(wide.before + block)), at: 0) == .refused)

        // The limit is exact. Each line counts with its line end: 4096 bytes pass, one more fails.
        var edge = Prompt.Recorded.codex_0_180_0
        edge.before = [String(repeating: "a", count: 2047), String(repeating: "b", count: 2047)]
        var t = Prompt(edge)
        #expect(Self.shown(t.read(Self.bytes(Self.text(edge.before + block)), at: 0)) == Self.code)
        var over = Prompt.Recorded.codex_0_180_0
        over.before = [String(repeating: "a", count: 2047), String(repeating: "b", count: 2048)]
        var u = Prompt(over)
        #expect(u.read(Self.bytes(Self.text(over.before + block)), at: 0) == .refused)
    }

    // MARK: Changes to the block

    @Test func aChangedLineFails() {
        let changed: [(Int, String)] = [
            (7, "   https://auth.openai.com/codex/device/"),
            (7, "   https://auth.openai.com/codex/devices"),
            (7, "   http://auth.openai.com/codex/device"),
            (7, "   https://auth.openai.com.example.org/codex/device"),
            (7, "   https://auth.openai.com/codex/device?x=1"),
            (7, "https://auth.openai.com/codex/device"),
            (7, "    https://auth.openai.com/codex/device"),
            (7, "   https://auth.openai.com/codex/device "),
            (7, "   HTTPS://AUTH.OPENAI.COM/codex/device"),
            (9, "2. Enter this one-time code (expires in 10 minutes)"),
            (9, "2. Enter this one-time code"),
            (9, "2. Enter this one time code (expires in 15 minutes)"),
            (9, " 2. Enter this one-time code (expires in 15 minutes)"),
            (12, String(Self.closing.dropLast())),
            (12, Self.closing + " "),
            (12, Self.closing.replacingOccurrences(of: "Codex", with: "codex")),
            (12, "Continue."),
        ]
        for (index, line) in changed {
            let (step, p) = Self.whole(Self.replacing(index, with: line))
            #expect(step == .refused, "line \(index + 1): \"\(line)\"")
            #expect(p.accepted == nil && p.isRefused && !p.isComplete)
        }
    }

    @Test func anExtraLineInsideTheBlockFails() {
        for at in 8...12 {
            for extra in ["Tip: something else", "3. Another step", " "] {
                var l = Self.lines()
                l.insert(extra, at: at)
                #expect(Self.whole(Self.text(l)).0 == .refused, "\"\(extra)\" before line \(at + 1)")
            }
        }
        // The block's lines in another order.
        var swapped = Self.lines()
        swapped.swapAt(9, 10)
        #expect(Self.whole(Self.text(swapped)).0 == .refused)
        // Empty lines between the block's lines are skipped.
        var spaced = Self.lines()
        spaced.insert(contentsOf: ["", ""], at: 11)
        spaced.insert("", at: 8)
        #expect(Self.shown(Self.whole(Self.text(spaced)).0) == Self.code)
    }

    @Test func anOverLongOrOddCodeFails() {
        for code in ["ABCDEFGH123456789", String(repeating: "A", count: 400), "abcd-1234", "ABCD 1234", "ABCD_1234",
                     "ABCD-1234 ", " ABCD-1234", "ABCD.1234", "ÀBCD-1234", "ABCD/1234", "ABCD-1234;"] {
            let (step, p) = Self.whole(Self.text(Self.lines(code: code)))
            #expect(step == .refused, "\"\(code)\"")
            #expect(p.accepted == nil)
        }
        // A code line with nothing in it, or without what it starts with.
        #expect(Self.whole(Self.replacing(10, with: "   ")).0 == .refused)
        #expect(Self.whole(Self.replacing(10, with: Self.code)).0 == .refused)
        #expect(Self.whole(Self.replacing(10, with: "  \(Self.code)")).0 == .refused)
        // Two codes.
        var twice = Self.lines()
        twice.insert("   OTHER-CODE", at: 11)
        #expect(Self.whole(Self.text(twice)).0 == .refused)
    }

    @Test func colourCodesBeyondTheLimitsFail() {
        // 64 in a line pass, 65 don't.
        let many = String(repeating: Self.reset, count: 62)
        #expect(Self.shown(Self.whole(Self.replacing(10, with: "   \(Self.blue)\(Self.code)\(Self.reset)\(many)")).0) == Self.code)
        #expect(Self.whole(Self.replacing(10, with: "   \(Self.blue)\(Self.code)\(Self.reset)\(many)\(Self.reset)")).0 == .refused)

        // 16 bytes in one pass, 17 don't.
        let sixteen = "\(Self.esc)[38;5;123;1;4;m", seventeen = "\(Self.esc)[38;5;123;1;4;0m"
        #expect(sixteen.utf8.count == 16 && seventeen.utf8.count == 17)
        #expect(Self.shown(Self.whole(Self.replacing(10, with: "   \(sixteen)\(Self.code)\(Self.reset)")).0) == Self.code)
        #expect(Self.whole(Self.replacing(10, with: "   \(seventeen)\(Self.code)\(Self.reset)")).0 == .refused)
        #expect(Self.shown(Self.whole(Self.replacing(10, with: "   \(Self.esc)[m\(Self.code)")).0) == Self.code)
    }

    @Test func anyOtherControlSequenceFails() {
        let e = Self.esc
        let odd = [
            "\(e)[2J", "\(e)[1A", "\(e)[?25l", "\(e)]0;title\u{07}", "\(e)[94", "\(e)", "\(e)(B", "\(e)[9 4m", "\(e)[94M",
            "\r", "\t", "\u{08}", "\u{07}", "\u{00}", "\u{7F}", "\u{0C}",
        ]
        for seq in odd {
            for index in [1, 7, 9, 10, 12] {
                let line = Self.lines()[index]
                #expect(Self.whole(Self.replacing(index, with: seq + line)).0 == .refused, "line \(index + 1), start")
                #expect(Self.whole(Self.replacing(index, with: line + seq)).0 == .refused, "line \(index + 1), end")
            }
        }
        // Lines ended the other way.
        #expect(Self.whole(Self.text().replacingOccurrences(of: "\n", with: "\r\n")).0 == .refused)
    }

    // MARK: Time

    @Test func aBlockThatTakesMoreThanTenSecondsFails() {
        let l = Self.lines()
        let head = Self.bytes(Self.text(Array(l[..<8]))), tail = Self.bytes(Self.text(Array(l[8...])))

        var onTime = Self.fresh()
        #expect(onTime.deadline == nil)
        #expect(onTime.read(head, at: 100) == .more)
        #expect(onTime.deadline == 110)
        #expect(onTime.time(110) == .more)
        #expect(Self.shown(onTime.read(tail, at: 110)) == Self.code)
        #expect(onTime.deadline == nil)

        var late = Self.fresh()
        #expect(late.read(head, at: 100) == .more)
        #expect(late.read(tail, at: 110.5) == .refused)
        #expect(late.accepted == nil && late.isRefused)

        // With nothing more to read, the clock alone refuses.
        var silent = Self.fresh()
        #expect(silent.read(head, at: 100) == .more)
        #expect(silent.time(109.9) == .more)
        #expect(silent.time(110.1) == .refused)
        #expect(silent.read(tail, at: 110.2) == .refused)

        // The lines before the block may take longer: the ten seconds start at the address line.
        var slowStart = Self.fresh()
        #expect(slowStart.read(Self.bytes(Self.text(Array(l[..<7]))), at: 0) == .more)
        #expect(slowStart.time(50) == .more)
        #expect(Self.shown(slowStart.read(Self.bytes(Self.text(Array(l[7...]))), at: 55)) == Self.code)

        // Once accepted, time alone changes nothing.
        #expect(slowStart.time(10_000) == .more)
        #expect(slowStart.isComplete)
    }

    // MARK: Nothing before the closing line

    @Test func nothingIsAcceptedUntilTheClosingLine() {
        let l = Self.lines()
        var p = Self.fresh()
        // Everything up to and including the code line.
        #expect(p.read(Self.bytes(Self.text(Array(l[..<11]))), at: 0) == .more)
        #expect(p.accepted == nil && !p.isComplete)
        #expect(p.read(Self.bytes("\n"), at: 1) == .more)
        // The closing line without its end.
        #expect(p.read(Self.bytes(l[12]), at: 2) == .more)
        #expect(p.accepted == nil && !p.isComplete)
        #expect(Self.shown(p.read(Self.bytes("\n"), at: 3)) == Self.code)
        #expect(p.isComplete)

        // A block that never gets its closing line gives nothing.
        var q = Self.fresh()
        #expect(q.read(Self.bytes(Self.text(Array(l[..<12]))), at: 0) == .more)
        #expect(q.accepted == nil && !q.isComplete && !q.isRefused)
    }

    // MARK: After the block

    @Test func outputAfterTheBlockIsThrownAway() {
        var p = Self.fresh()
        #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        let later = [
            "Successfully logged in\n", "\n\n\n", "Some other line with \u{1B}[2J and \t and \r in it\n",
            String(repeating: "x", count: 10_000) + "\n", String(repeating: "y\n", count: 40_000), "no line end",
            "   lower-case\n", "   TOO-LONG-TO-BE-A-CODE-LINE\n", "ABCD-1234\n",
        ]
        for (i, s) in later.enumerated() {
            #expect(p.read(Self.bytes(s), at: Double(20 + i)) == .more, "\"\(s.prefix(30))\"")
        }
        #expect(p.isComplete && p.accepted?.shown() == Self.code)
    }

    @Test func aSecondAddressAfterTheBlockRefuses() {
        #expect(Prompt.refusal == .unknownStep && Prompt.refusal.number == 8)
        let again = [
            "   https://auth.openai.com/codex/device\n",
            "   \(Self.blue)https://auth.openai.com/codex/device\(Self.reset)\n",
            "https://auth.openai.com/codex/device\n",
            "Open https://auth.openai.com/codex/device again\n",
            String(repeating: "x", count: 9000) + "https://auth.openai.com/codex/device",
            "\u{1B}[2Jhttps://auth.openai.com/codex/device",
        ]
        for s in again {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes("Working...\n"), at: 1) == .more)
            #expect(p.read(Self.bytes(s), at: 2) == .refused, "\"\(s.suffix(50))\"")
            #expect(p.accepted == nil && p.isRefused && !p.isComplete)
        }

        // Split across reads, and in the same read as the block.
        var split = Self.fresh()
        #expect(Self.shown(split.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(split.read(Self.bytes("   https://auth.openai.com/co"), at: 1) == .more)
        #expect(split.read(Self.bytes("dex/device"), at: 2) == .refused)

        let (step, p) = Self.whole(Self.text() + Self.text())
        #expect(step == .refused && p.accepted == nil)
    }

    @Test func aSecondCodeLineAfterTheBlockRefuses() {
        for s in ["   WXYZ-98765\n", "   \(Self.blue)WXYZ-98765\(Self.reset)\n", "   \(Self.code)\n", "   A\n"] {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes(s), at: 1) == .refused, "\"\(s)\"")
            #expect(p.accepted == nil && p.isRefused)
        }
        // Not yet a line: nothing happens until it ends.
        var p = Self.fresh()
        #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(p.read(Self.bytes("   WXYZ-98765"), at: 1) == .more)
        #expect(p.accepted?.shown() == Self.code)
        #expect(p.read(Self.bytes("\n"), at: 2) == .refused)

        let (step, q) = Self.whole(Self.text() + "\n   WXYZ-98765\n")
        #expect(step == .refused && q.accepted == nil)
    }

    @Test func aSecondCodeLineBehindOtherControlBytesRefuses() {
        let manyColours = String(repeating: Self.blue, count: 65)
        for s in ["   WXYZ-98765\r\n", "\r   WXYZ-98765\n", "\u{1B}[2K   WXYZ-98765\n", "\u{1B}[1;1H   WXYZ-98765\u{1B}[K\n",
                  "   \(manyColours)WXYZ-98765\n", "   WXYZ\u{07}-98765\n", "\u{1B}   WXYZ-98765\n",
                  "\u{1B}[38;5;200;48;5;17;1;4m   WXYZ-98765\n", "   WXYZ-98765\u{1B}[\n",
                  "\u{1B}[2Khttps://auth.openai.com/codex/device\r\n"] {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes(s), at: 1) == .refused, "\(Array(s.utf8))")
            #expect(p.accepted == nil && p.isRefused)
        }
        // Other text stays thrown away, control bytes or not.
        for s in ["Done.\r\n", "\u{1B}[2K\r\n", "   wxyz-98765\r\n", "\u{1B}[2K   Waiting\n", "   WXYZ-98765-ABCD-EFGH\r\n"] {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes(s), at: 1) == .more, "\(Array(s.utf8))")
            #expect(p.accepted?.shown() == Self.code)
        }
    }

    @Test func aSecondCodeLineThatNeverEndsRefusesAfterAQuietSecond() {
        #expect(Prompt.quietSeconds == 1)
        // As long as the accepted code: refused once it has stood for a second, by the clock or by the next read.
        for late in [false, true] {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes("   WXYZ-9876"), at: 5) == .more)
            #expect(p.time(5.5) == .more)
            #expect(p.read(Self.bytes("5"), at: 5.5) == .more)
            #expect(p.time(6.4) == .more)
            #expect(p.accepted?.shown() == Self.code)
            if late { #expect(p.read(Self.bytes("x"), at: 6.5) == .refused) } else { #expect(p.time(6.5) == .refused) }
            #expect(p.accepted == nil && p.isRefused)
        }
        // A clock that gives no number counts as a second gone.
        var odd = Self.fresh()
        #expect(Self.shown(odd.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(odd.read(Self.bytes("\u{1B}[2K   WXYZ-98765"), at: 5) == .more)
        #expect(odd.time(.nan) == .refused)

        // Shorter or longer than the accepted code, or other text: it may still be growing, so nothing happens.
        for s in ["   W", "   WXYZ-9876", "   WXYZ-987654", "   Waiting", "Done"] {
            var p = Self.fresh()
            #expect(Self.shown(p.read(Self.bytes(Self.text()), at: 0)) == Self.code)
            #expect(p.read(Self.bytes(s), at: 5) == .more)
            #expect(p.time(60) == .more, "\"\(s)\"")
            #expect(p.accepted?.shown() == Self.code)
        }
        // A line that ended is not looked at twice, and one being thrown away for its length is left alone.
        var ended = Self.fresh()
        #expect(Self.shown(ended.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(ended.read(Self.bytes("Done.\n"), at: 5) == .more)
        #expect(ended.time(60) == .more)
        var long = Self.fresh()
        #expect(Self.shown(long.read(Self.bytes(Self.text()), at: 0)) == Self.code)
        #expect(long.read([UInt8](repeating: UInt8(ascii: "A"), count: Prompt.lineBytes + 1), at: 5) == .more)
        #expect(long.time(60) == .more)
    }

    @Test func aLateReadOrAClockThatGivesNoNumberFailsInsideTheBlock() {
        let l = Self.lines()
        let head = Self.bytes(Self.text(Array(l[..<8])))
        // Late, with only part of a line: the lateness alone refuses.
        var late = Self.fresh()
        #expect(late.read(head, at: 100) == .more)
        #expect(late.read(Self.bytes("2. Enter"), at: 110.5) == .refused)
        #expect(late.isRefused)
        // A whole line with a time that is no number, or no end.
        for now in [TimeInterval.nan, .infinity] {
            var p = Self.fresh()
            #expect(p.read(head, at: 100) == .more)
            #expect(p.read(Self.bytes(Self.text(Array(l[8...]))), at: now) == .refused, "\(now)")
            #expect(p.accepted == nil && p.isRefused)
        }
        // The block's first line arriving at a time that is no number.
        var p = Self.fresh()
        #expect(p.read(Self.bytes(Self.text()), at: .nan) == .refused)
    }

    // MARK: Limits and what stays

    @Test func aLineOrAWholeThatIsTooLongFails() {
        // A line of 4096 bytes is read (and refused for what it says); one more byte is refused before its end.
        var p = Self.fresh()
        #expect(p.read([UInt8](repeating: UInt8(ascii: "x"), count: 4096), at: 0) == .more)
        #expect(p.read([UInt8(ascii: "x")], at: 0) == .refused)

        // Empty lines inside the block are skipped, but not for ever.
        let head = Self.bytes(Self.text(Array(Self.lines()[..<8])))
        var q = Self.fresh()
        #expect(q.read(head, at: 0) == .more)
        #expect(q.read([UInt8](repeating: 0x0A, count: 65_536 - head.count), at: 1) == .more)
        #expect(q.read([0x0A], at: 2) == .refused)
    }

    @Test func onceRefusedItStaysRefused() {
        var p = Self.fresh()
        #expect(p.read(Self.bytes("Something else entirely\n"), at: 0) == .refused)
        #expect(p.read(Self.bytes(Self.text()), at: 1) == .refused)
        #expect(p.time(2) == .refused)
        #expect(p.read([], at: 3) == .refused)
        #expect(p.accepted == nil && p.isRefused && !p.isComplete && p.deadline == nil)
    }

    @Test func theRecordedLinesAreTheOnesFromTheSource() {
        let r = Prompt.Recorded.codex_0_180_0
        #expect(r.before.count == 7 && r.before.count <= Prompt.beforeLines)
        #expect(r.before.map { $0.utf8.count + 1 }.reduce(0, +) <= Prompt.beforeBytes)
        #expect(r.address == "   https://auth.openai.com/codex/device")
        #expect(Prompt.address == "https://auth.openai.com/codex/device")
        #expect(r.instruction == "2. Enter this one-time code (expires in 15 minutes)")
        #expect(r.codeStart == "   " && r.closing == Self.closing)
        #expect(Prompt.lineBytes == 4096 && Prompt.totalBytes == 65_536)
        #expect(Prompt.coloursPerLine == 64 && Prompt.colourBytes == 16 && Prompt.codeLength == 16)
        #expect(Prompt.blockSeconds == 10)
    }

    @Test func theCodeAndTheReaderHaveNoTextOfTheirOwn() throws {
        var p = Self.fresh()
        let step = p.read(Self.bytes(Self.text()), at: 0)
        guard case .accepted(let code) = step else {
            Issue.record("not accepted")
            return
        }
        var dumped = ""
        dump(code, to: &dumped)
        dump(p, to: &dumped)
        dump(step, to: &dumped)
        let shown = [String(describing: code), String(reflecting: code), "\(code)", String(describing: Optional(code)),
                     String(describing: p), String(reflecting: p), "\(p)", String(describing: step),
                     String(reflecting: step), dumped]
        for s in shown { #expect(!s.contains(Self.code) && !s.contains("ABCD"), "\"\(s)\"") }
        #expect(Mirror(reflecting: code).children.isEmpty && Mirror(reflecting: p).children.isEmpty)
        #expect(code.shown() == Self.code)
    }
}
