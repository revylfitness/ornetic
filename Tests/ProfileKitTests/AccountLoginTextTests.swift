import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// The words a login shows: every result text and every warning is there once, says what was agreed, and keeps
/// to the app's own words.
@Suite struct AccountLoginTextTests {
    typealias Text = AccountLoginText

    static let inAppTools: [Identity.Tool] = [.claude, .codex]
    static let checkedTools: [Identity.Tool] = [.claude, .codex, .grok]

    /// F1 to F20 as agreed, with "{cli}" and "{account}" where a name goes in.
    static let failures: [Int: String] = [
        1: "Ornetic couldn't start {cli}.",
        2: "{cli} didn't reach the login step in time.",
        3: "This version of Claude Code uses a login link Ornetic doesn't know.",
        4: "Ornetic couldn't confirm the login page came from Claude Code.",
        5: "{cli} stopped before the login finished.",
        6: "The login took too long.",
        7: "Ornetic couldn't confirm the login.",
        8: "This version of Codex shows a login step Ornetic doesn't know.",
        9: "This account's folder changed during the login.",
        10: "macOS couldn't open the browser window.",
        11: "The browser window was closed before the login finished.",
        12: "Another login is still running. Try again when it has ended.",
        13: "Finish or cancel the login for {account} first.",
        14: "Ornetic couldn't start a login safely. Nothing was started.",
        15: "This account changed. Nothing was started.",
        16: "Ornetic couldn't find {cli} on this Mac.",
        17: "Log In Now was skipped. Press Log In on the account's page.",
        18: "Ornetic can't tell which folder this account uses. Nothing was started.",
        19: "Ornetic found a damaged login record. Restart your Mac, then try again.",
        20: "Ornetic couldn't confirm that {cli} stopped. Logins stay off until it has.",
    ]

    /// W1 to W5 as agreed.
    static let warnings: [Int: String] = [
        1: "This account already has a Codex login. Codex removes it as soon as a new login starts. If the new login isn't finished, the account has no login until you log in again.",
        2: "This account already has a Claude Code login. A new login replaces it. Ornetic hasn't confirmed that the current login is kept if the new one isn't finished.",
        3: "Ornetic couldn't check whether this account has a login. If it has one, a new login can remove it.",
        4: "This account's settings change how it logs in, so Ornetic can't start the login here and can't check whether the account already has a login. A login in Terminal follows those settings and can replace a login the account has.",
        5: "This account already has a Grok Build login. A new login replaces it. Ornetic hasn't confirmed that the current login is kept if the new one isn't finished.",
    ]

    static func cli(_ tool: Identity.Tool) -> String {
        switch tool {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok Build"
        case .antigravity: "Antigravity"
        }
    }

    @Test func everyResultTextF1ToF20IsThereOnce() throws {
        #expect(AccountLoginFailure.allCases.map(\.number) == Array(1...20))
        #expect(Self.failures.count == 20)
        for tool in Self.checkedTools {
            var texts: [String] = []
            for f in AccountLoginFailure.allCases {
                let want = try #require(Self.failures[f.number])
                    .replacingOccurrences(of: "{cli}", with: Self.cli(tool))
                    .replacingOccurrences(of: "{account}", with: "Work")
                let got = Text.failure(f, tool: tool, account: "Work")
                #expect(got == want, "F\(f.number)")
                texts.append(got)
            }
            #expect(Set(texts).count == 20, "every text differs from every other")
        }
    }

    @Test func everyWarningW1ToW5IsThereOnce() throws {
        #expect(AccountLoginWarning.allCases.map(\.number) == Array(1...5))
        #expect(AccountLoginWarning.codexHasLogin.number == 1 && AccountLoginWarning.claudeHasLogin.number == 2)
        #expect(AccountLoginWarning.cantTell.number == 3 && AccountLoginWarning.specialSettings.number == 4)
        #expect(AccountLoginWarning.grokHasLogin.number == 5)
        var texts: [String] = []
        for w in AccountLoginWarning.allCases {
            let got = Text.warning(w)
            #expect(got == Self.warnings[w.number], "W\(w.number)")
            texts.append(got)
        }
        #expect(Set(texts).count == 5)
    }

    @Test func theListOfAllTextsHoldsEachOneExactlyOnce() {
        let all = Text.all(account: "Work")
        var named = Set<String>()
        for tool in Self.checkedTools {
            for f in AccountLoginFailure.allCases {
                let t = Text.failure(f, tool: tool, account: "Work")
                named.insert(t)
                #expect(all.filter { $0 == t }.count == 1, "F\(f.number)")
            }
        }
        for w in AccountLoginWarning.allCases {
            let t = Text.warning(w)
            named.insert(t)
            #expect(all.filter { $0 == t }.count == 1, "W\(w.number)")
        }
        let others = [
            Text.logInNow, Text.title("Work"), Text.whichAccount("Work"), Text.checkBrowser, Text.enterCode,
            Text.onlyIfYouStarted, Text.cancel, Text.openTerminal, Text.close, Text.tryAgain, Text.cancelled,
            Text.finished(.claude), Text.finished(.codex), Text.settingsSwitch, Text.available(.claude),
            Text.available(.codex), Text.notAvailable(.claude), Text.notAvailable(.codex),
            Text.stateLine(.hasLogin), Text.stateLine(.noLogin), Text.stateLine(.cantTell),
        ]
        for t in others { #expect(all.filter { $0 == t }.count == 1, "\"\(t)\"") }
        named.formUnion(others)
        for tool in Self.inAppTools {
            if let hint = Text.hint(tool) {
                named.insert(hint)
                #expect(all.filter { $0 == hint }.count == 1)
            }
        }
        // And nothing that isn't named here.
        #expect(all.filter { !named.contains($0) } == [])
        #expect(all.count == named.count)
    }

    @Test func noTextUsesABannedWordOrTalksAboutLeaving() throws {
        let leaving = try NSRegularExpression(pattern: #"logout|log ?out\b"#, options: [.caseInsensitive])
        // The account's name is yours, so it is checked apart from the words around it.
        for t in Text.all(account: "Work") {
            #expect(Copy.bannedWord(in: t, ignoring: ["Work"]) == nil, "\"\(t)\"")
            #expect(leaving.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) == nil, "\"\(t)\"")
        }
        // The check itself bites.
        #expect(Copy.bannedWord(in: "Please sign in.") != nil)
        #expect(leaving.firstMatch(in: "Log out first", range: NSRange(location: 0, length: 13)) != nil)
    }

    @Test func theWindowsOwnLinesAreTheAgreedOnes() {
        #expect(Text.logInNow == "Log In Now")
        #expect(Text.title("Work") == "Log In — Work")
        #expect(Text.whichAccount("Work") == "Log in as the account you want for Work.")
        #expect(Text.checkBrowser == "Check that the browser window shows the account you want before you continue.")
        #expect(Text.enterCode == "Enter this code in the browser window:")
        #expect(Text.onlyIfYouStarted == "Only continue if you started this login here.")
        #expect(Text.hint(.claude) == "If the browser shows a code to paste, close it and press Open Terminal.")
        #expect(Text.hint(.codex)
            == "If the browser says device codes are not allowed for this account, close it and press Open Terminal.")
        #expect(Text.hint(.antigravity) == nil)
        #expect(Text.cancel == "Cancel" && Text.openTerminal == "Open Terminal")
        #expect(Text.close == "Close" && Text.tryAgain == "Try Again")
        #expect(Text.finished(.claude) == "Claude Code finished the login.")
        #expect(Text.finished(.codex) == "Codex finished the login.")
        #expect(Text.cancelled == "The login was cancelled.")
    }

    @Test func theStateLineSaysOnlyWhatIsCertain() {
        #expect(Text.stateLine(.hasLogin) == "This account has a login.")
        #expect(Text.stateLine(.noLogin) == "This account has no login.")
        let unsure = "Ornetic couldn't check this account's login."
        #expect(Text.stateLine(.cantTell) == unsure)
        #expect(Text.stateLine(.specialSettings) == unsure)
        #expect(Text.stateLine(nil) == unsure)
    }

    @Test func settingsHasTheSwitchAndOneLineForEachCLI() {
        #expect(Text.settingsSwitch == "Log in inside Ornetic")
        #expect(Text.available(.claude) == "Available for this version of Claude Code.")
        #expect(Text.available(.codex) == "Available for this version of Codex.")
        #expect(Text.notAvailable(.claude) == "Not available for this version of Claude Code. Log In opens Terminal.")
        #expect(Text.notAvailable(.codex) == "Not available for this version of Codex. Log In opens Terminal.")
    }
}
