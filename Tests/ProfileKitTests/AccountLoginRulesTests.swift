import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// What one press of Log In does: every state, every press, the switch on or off and the route available or
/// not gives exactly one result, and the refusals that come before the table come in their order.
@Suite struct AccountLoginRulesTests {
    typealias Rules = AccountLoginRules
    typealias Press = AccountLoginRules.Press
    typealias Result = AccountLoginRules.Result

    static let both: [Identity.Tool] = [.claude, .codex]
    static let flags = [true, false]

    /// The table as the plan writes it, one row per state. Columns: Log In, "Open Terminal" in the login
    /// window, "Log In Now". Written out here by hand, so a change to the rules has to be made twice.
    static func expected(_ press: Press, tool: Identity.Tool, state: AccountLoginState, inApp: Bool) -> Result {
        let sheet: Result
        switch state {
        case .hasLogin: sheet = .warn(tool == .codex ? .codexHasLogin : .claudeHasLogin)
        case .cantTell: sheet = .warn(.cantTell)
        case .specialSettings: sheet = .warn(.specialSettings)
        case .noLogin: sheet = .terminal
        }
        switch (state, inApp, press) {
        case (.hasLogin, _, .logIn), (.hasLogin, _, .windowTerminal): return sheet
        case (.hasLogin, _, .logInNow): return .refuse(.logInNowSkipped)
        case (.cantTell, _, .logIn), (.cantTell, _, .windowTerminal): return sheet
        case (.cantTell, _, .logInNow): return .refuse(.logInNowSkipped)
        case (.specialSettings, _, .logIn), (.specialSettings, _, .windowTerminal): return sheet
        case (.specialSettings, _, .logInNow): return .refuse(.logInNowSkipped)
        case (.noLogin, true, .logIn): return .startInApp
        case (.noLogin, true, .windowTerminal): return .terminal
        case (.noLogin, true, .logInNow): return .startInApp
        case (.noLogin, false, .logIn): return .terminal
        case (.noLogin, false, .windowTerminal): return .terminal
        case (.noLogin, false, .logInNow): return .refuse(.logInNowSkipped)
        }
    }

    static func facts(_ state: AccountLoginState = .noLogin, on: Bool = true, cli: Bool = true, window: Bool = true,
                      busy: Bool = false, lock: Rules.Lock = .taken, target: Rules.Target = .same,
                      found: Bool = true) -> Rules.Facts {
        Rules.Facts(quittingOrBusy: busy, lock: lock, target: target, cliFound: found, state: state, switchOn: on,
                    cliMatches: cli, windowMatches: window)
    }

    // MARK: The table

    @Test func everyCaseGivesExactlyTheTablesResult() {
        var seen = 0
        for tool in Self.both {
            for state in AccountLoginState.allCases {
                for press in Press.allCases {
                    for on in Self.flags {
                        for cli in Self.flags {
                            for window in Self.flags {
                                let inApp = on && cli && window
                                let got = Rules.decide(press, tool: tool, Self.facts(state, on: on, cli: cli, window: window))
                                #expect(got == Self.expected(press, tool: tool, state: state, inApp: inApp),
                                        "\(tool) \(state) \(press) switch \(on) cli \(cli) window \(window)")
                                seen += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(seen == 2 * 4 * 3 * 8)
    }

    @Test func inAppNeedsTheSwitchTheCLIAndTheWindow() {
        for on in Self.flags {
            for cli in Self.flags {
                for window in Self.flags {
                    #expect(Rules.inAppAvailable(switchOn: on, cliMatches: cli, windowMatches: window)
                        == (on && cli && window))
                }
            }
        }
    }

    @Test func theSwitchOnlyChoosesBetweenInAppAndTerminal() {
        for tool in Self.both {
            for state in AccountLoginState.allCases {
                let on = Rules.decide(.logIn, tool: tool, Self.facts(state, on: true))
                let off = Rules.decide(.logIn, tool: tool, Self.facts(state, on: false))
                if state == .noLogin {
                    #expect(on == .startInApp && off == .terminal)
                } else {
                    #expect(on == off, "\(tool) \(state)")
                }
            }
        }
    }

    @Test func aLoginThatIsThereAlwaysGetsItsOwnWarning() {
        #expect(Rules.table(.logIn, tool: .codex, state: .hasLogin, inApp: true) == .warn(.codexHasLogin))
        #expect(Rules.table(.logIn, tool: .claude, state: .hasLogin, inApp: true) == .warn(.claudeHasLogin))
        #expect(Rules.table(.windowTerminal, tool: .codex, state: .hasLogin, inApp: false) == .warn(.codexHasLogin))
        #expect(Rules.table(.windowTerminal, tool: .claude, state: .hasLogin, inApp: false) == .warn(.claudeHasLogin))
    }

    @Test func cantTellNeverStartsAnything() {
        for tool in Self.both {
            for press in Press.allCases {
                for on in Self.flags {
                    for cli in Self.flags {
                        for window in Self.flags {
                            let got = Rules.decide(press, tool: tool, Self.facts(.cantTell, on: on, cli: cli, window: window))
                            #expect(!got.starts, "\(tool) \(press)")
                            #expect(got == (press == .logInNow ? .refuse(.logInNowSkipped) : .warn(.cantTell)))
                        }
                    }
                }
            }
        }
    }

    @Test func onlyNoLoginStartsAnything() {
        for tool in Self.both {
            for state in AccountLoginState.allCases where state != .noLogin {
                for press in Press.allCases {
                    for inApp in Self.flags {
                        #expect(!Rules.table(press, tool: tool, state: state, inApp: inApp).starts, "\(tool) \(state) \(press)")
                    }
                }
            }
        }
    }

    @Test func logInNowNeverOpensTerminalAndNeverShowsASheet() {
        for tool in Identity.Tool.allCases {
            for state in AccountLoginState.allCases {
                for on in Self.flags {
                    for cli in Self.flags {
                        for window in Self.flags {
                            for lock in Rules.Lock.allCases {
                                for target in Rules.Target.allCases {
                                    for found in Self.flags {
                                        let f = Self.facts(state, on: on, cli: cli, window: window, lock: lock,
                                                           target: target, found: found)
                                        switch Rules.decide(.logInNow, tool: tool, f) {
                                        case .terminal, .terminalUnchecked, .warn, .dropped:
                                            Issue.record("\(tool) \(state) \(lock) \(target)")
                                        case .startInApp:
                                            #expect(tool != .antigravity && tool != .grok && state == .noLogin && on && cli && window
                                                && lock == .taken && target == .same && found)
                                        case .refuse:
                                            break
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Before the table

    @Test func quittingOrBusyDropsThePressBeforeAnythingElse() {
        for tool in Identity.Tool.allCases {
            for press in Press.allCases {
                for lock in Rules.Lock.allCases {
                    for target in Rules.Target.allCases {
                        let f = Self.facts(busy: true, lock: lock, target: target, found: false)
                        #expect(Rules.decide(press, tool: tool, f) == .dropped)
                        #expect(Rules.sheetTerminal(tool: tool, f, shownState: .hasLogin, sameCLI: true) == .dropped)
                    }
                }
            }
        }
        #expect(!Result.dropped.starts)
    }

    @Test func eachLockAnswerHasItsOwnRefusal() {
        #expect(Rules.refusal(Rules.Lock.taken) == nil)
        #expect(Rules.refusal(Rules.Lock.ownAttempt) == .finishFirst)
        #expect(Rules.refusal(Rules.Lock.anotherCopy) == .anotherRunning)
        #expect(Rules.refusal(Rules.Lock.leftoverProcess) == .stopUnconfirmed)
        #expect(Rules.refusal(Rules.Lock.damagedRecord) == .damagedRecord)
        #expect(Rules.refusal(Rules.Lock.failed) == .notSafe)
        #expect(AccountLoginFailure.finishFirst.number == 13 && AccountLoginFailure.anotherRunning.number == 12)
        #expect(AccountLoginFailure.stopUnconfirmed.number == 20 && AccountLoginFailure.damagedRecord.number == 19)
        #expect(AccountLoginFailure.notSafe.number == 14)
    }

    @Test func theLockIsAskedBeforeTheAccountAndTheAccountBeforeTheCLI() {
        for tool in Identity.Tool.allCases {
            for press in Press.allCases {
                for lock in Rules.Lock.allCases where lock != .taken {
                    for target in Rules.Target.allCases {
                        let got = Rules.decide(press, tool: tool, Self.facts(lock: lock, target: target, found: false))
                        #expect(got == .refuse(Rules.refusal(lock)!), "\(tool) \(press) \(lock) \(target)")
                    }
                }
                #expect(Rules.decide(press, tool: tool, Self.facts(target: .changed, found: false)) == .refuse(.accountChanged))
                #expect(Rules.decide(press, tool: tool, Self.facts(target: .unusable, found: false)) == .refuse(.folderUnknown))
            }
        }
        #expect(AccountLoginFailure.accountChanged.number == 15 && AccountLoginFailure.folderUnknown.number == 18)
    }

    @Test func anUnusableTargetIsRefusedAndNeverReachesASheet() {
        for tool in Identity.Tool.allCases {
            for state in AccountLoginState.allCases {
                for on in Self.flags {
                    for cli in Self.flags {
                        for window in Self.flags {
                            for found in Self.flags {
                                let f = Self.facts(state, on: on, cli: cli, window: window, target: .unusable, found: found)
                                for press in Press.allCases {
                                    #expect(Rules.decide(press, tool: tool, f) == .refuse(.folderUnknown),
                                            "\(tool) \(state) \(press)")
                                }
                                for shown in AccountLoginState.allCases {
                                    #expect(Rules.sheetTerminal(tool: tool, f, shownState: shown, sameCLI: true)
                                        == .refuse(.folderUnknown))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func aMissingCLIIsRefusedForClaudeCodeAndCodex() {
        for tool in Self.both {
            for press in Press.allCases {
                for state in AccountLoginState.allCases {
                    #expect(Rules.decide(press, tool: tool, Self.facts(state, found: false)) == .refuse(.cliMissing))
                }
            }
        }
        #expect(Rules.refusal(cliFound: true) == nil)
        #expect(AccountLoginFailure.cliMissing.number == 16)
    }

    // MARK: Antigravity

    @Test func antigravityOpensTerminalAsTodayAfterTheFirstThreeSteps() {
        for state in AccountLoginState.allCases {
            for on in Self.flags {
                for found in Self.flags {
                    let f = Self.facts(state, on: on, found: found)
                    #expect(Rules.decide(.logIn, tool: .antigravity, f) == .terminalUnchecked)
                    #expect(Rules.decide(.windowTerminal, tool: .antigravity, f) == .terminalUnchecked)
                    #expect(Rules.decide(.logInNow, tool: .antigravity, f) == .refuse(.logInNowSkipped))
                }
            }
        }
        #expect(Rules.decide(.logIn, tool: .antigravity, Self.facts(lock: .anotherCopy)) == .refuse(.anotherRunning))
        #expect(Rules.decide(.logIn, tool: .antigravity, Self.facts(target: .changed)) == .refuse(.accountChanged))
        #expect(Result.terminalUnchecked.starts && Result.terminal.starts && Result.startInApp.starts)
        #expect(!Result.warn(.cantTell).starts && !Result.refuse(.notSafe).starts)
    }

    // MARK: "Open Terminal" on a warning

    @Test func openTerminalOnAWarningOpensTerminalOnlyIfNothingChanged() {
        for tool in Self.both {
            for shown in AccountLoginState.allCases where shown != .noLogin {
                for now in AccountLoginState.allCases {
                    for sameCLI in Self.flags {
                        for on in Self.flags {
                            let got = Rules.sheetTerminal(tool: tool, Self.facts(now, on: on), shownState: shown, sameCLI: sameCLI)
                            #expect(got == (now == shown && sameCLI ? .terminal : .refuse(.accountChanged)),
                                    "\(tool) shown \(shown) now \(now) same CLI \(sameCLI)")
                        }
                    }
                }
            }
        }
    }

    @Test func openTerminalOnAWarningNeverStartsInAppAndNeverShowsAnotherSheet() {
        for tool in Identity.Tool.allCases {
            for shown in AccountLoginState.allCases {
                for now in AccountLoginState.allCases {
                    for sameCLI in Self.flags {
                        switch Rules.sheetTerminal(tool: tool, Self.facts(now), shownState: shown, sameCLI: sameCLI) {
                        case .startInApp, .warn, .terminalUnchecked, .dropped:
                            Issue.record("\(tool) shown \(shown) now \(now)")
                        case .terminal:
                            #expect(tool != .antigravity && shown != .noLogin && now == shown && sameCLI)
                        case .refuse(let why):
                            #expect(why == .accountChanged)
                        }
                    }
                }
            }
        }
    }

    @Test func openTerminalOnAWarningShowsARefusalFromTheEarlierStepsAsItIs() {
        for tool in Self.both + [.grok] {
            #expect(Rules.sheetTerminal(tool: tool, Self.facts(.hasLogin, lock: .anotherCopy), shownState: .hasLogin, sameCLI: true)
                == .refuse(.anotherRunning))
            #expect(Rules.sheetTerminal(tool: tool, Self.facts(.hasLogin, lock: .ownAttempt), shownState: .hasLogin, sameCLI: true)
                == .refuse(.finishFirst))
            #expect(Rules.sheetTerminal(tool: tool, Self.facts(.hasLogin, target: .changed), shownState: .hasLogin, sameCLI: true)
                == .refuse(.accountChanged))
            #expect(Rules.sheetTerminal(tool: tool, Self.facts(.hasLogin, found: false), shownState: .hasLogin, sameCLI: true)
                == .refuse(.cliMissing))
        }
    }

    @Test func grokUsesCheckedTerminalLoginAndNeverStartsInApp() {
        for on in Self.flags {
            for cli in Self.flags {
                for window in Self.flags {
                    #expect(Rules.decide(.logIn, tool: .grok, Self.facts(.noLogin, on: on, cli: cli, window: window)) == .terminal)
                    #expect(Rules.decide(.windowTerminal, tool: .grok, Self.facts(.noLogin, on: on, cli: cli, window: window)) == .terminal)
                    #expect(Rules.decide(.logInNow, tool: .grok, Self.facts(.noLogin, on: on, cli: cli, window: window)) == .refuse(.logInNowSkipped))
                    #expect(Rules.decide(.logIn, tool: .grok, Self.facts(.hasLogin, on: on, cli: cli, window: window)) == .warn(.grokHasLogin))
                    #expect(Rules.decide(.logIn, tool: .grok, Self.facts(.cantTell, on: on, cli: cli, window: window)) == .warn(.cantTell))
                    #expect(Rules.decide(.logIn, tool: .grok, Self.facts(.specialSettings, on: on, cli: cli, window: window)) == .warn(.specialSettings))
                }
            }
        }
        #expect(Rules.decide(.logIn, tool: .grok, Self.facts(.noLogin, found: false)) == .refuse(.cliMissing))
        #expect(Rules.sheetTerminal(tool: .grok, Self.facts(.hasLogin), shownState: .hasLogin, sameCLI: true) == .terminal)
        #expect(Rules.sheetTerminal(tool: .grok, Self.facts(.noLogin), shownState: .hasLogin, sameCLI: true) == .refuse(.accountChanged))
    }
}
