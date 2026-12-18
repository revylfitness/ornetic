import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// The short list of what a login inside Ornetic is known to work with: an entry matches only when every
/// value it is bound to matches, and an empty list makes nothing in-app.
@Suite struct AccountLoginCapabilitiesTests {
    typealias Caps = AccountLoginCapabilities

    static let claudeHash = "a95db1e78c6bc8c8554f5b88f3db8876b0990f60947bfc394bfd6aab237dedfc"
    static let codexHash = "f30a99714dc984876864239ef60563949b1e21421a7c9180422f51fd39186bc6"
    static let mac = Caps.Machine(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27)

    // MARK: The built-in list

    @Test func theBuiltInListIsShortAndHoldsWhatWasChecked() throws {
        let caps = Caps.builtIn
        #expect(caps.windows == [Caps.Window(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27)])
        #expect(caps.clis.count == 2)

        let claude = try #require(caps.cli(.claude, sha256: Self.claudeHash))
        #expect(claude.version == "2.1.348" && claude.basis == "2026-12-17")
        #expect(claude.route == .claudeLink(.claudeCode_2_1_348))

        let codex = try #require(caps.cli(.codex, sha256: Self.codexHash))
        #expect(codex.version == "0.172.0" && codex.basis == "rust-v0.172.0")
        #expect(codex.route == .codexPrompt(.codex_0_172_0))

        #expect(caps.clis.allSatisfy { $0.isWhole })
        #expect(!caps.clis.contains { $0.tool == .antigravity })
    }

    @Test func everythingMatchingMakesBothToolsAvailable() {
        #expect(Caps.builtIn.windowMatches(Self.mac))
        #expect(Caps.builtIn.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))
        #expect(Caps.builtIn.available(.codex, switchOn: true, sha256: Self.codexHash, machine: Self.mac))
    }

    // MARK: One value off

    @Test func aChangedHashIsNotAvailable() {
        let caps = Caps.builtIn
        var oneOff = Array(Self.claudeHash)
        oneOff[63] = oneOff[63] == "c" ? "d" : "c"
        for hash in [String(oneOff), Self.codexHash, Self.claudeHash.uppercased(), String(Self.claudeHash.dropLast()),
                     Self.claudeHash + "0", " " + Self.claudeHash, ""] {
            #expect(caps.cli(.claude, sha256: hash) == nil, "\"\(hash)\"")
            #expect(!caps.available(.claude, switchOn: true, sha256: hash, machine: Self.mac))
        }
        // Each hash belongs to its own CLI.
        #expect(caps.cli(.codex, sha256: Self.claudeHash) == nil)
        #expect(!caps.available(.codex, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))
        #expect(caps.cli(.antigravity, sha256: Self.claudeHash) == nil)
    }

    @Test func aHashThatCouldNotBeComputedIsNotAvailable() {
        #expect(Caps.builtIn.cli(.claude, sha256: nil) == nil)
        #expect(!Caps.builtIn.available(.claude, switchOn: true, sha256: nil, machine: Self.mac))
        #expect(!Caps.builtIn.available(.codex, switchOn: true, sha256: nil, machine: Self.mac))
    }

    @Test func aChangedMacOSVersionIsNotAvailable() {
        for major in [26, 28, 0] {
            let machine = Caps.Machine(macOSMajor: major, browser: "com.apple.Safari", browserMajor: 27)
            #expect(!Caps.builtIn.windowMatches(machine))
            #expect(!Caps.builtIn.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: machine))
            #expect(!Caps.builtIn.available(.codex, switchOn: true, sha256: Self.codexHash, machine: machine))
        }
    }

    @Test func aChangedDefaultBrowserIsNotAvailable() {
        let others = [
            Caps.Machine(macOSMajor: 27, browser: "com.google.Chrome", browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: "com.apple.safari", browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: "com.apple.SafariTechnologyPreview", browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: "", browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 26),
            Caps.Machine(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 28),
        ]
        for machine in others {
            #expect(!Caps.builtIn.windowMatches(machine), "\(machine.browser ?? "") \(machine.browserMajor ?? -1)")
            #expect(!Caps.builtIn.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: machine))
            #expect(!Caps.builtIn.available(.codex, switchOn: true, sha256: Self.codexHash, machine: machine))
        }
    }

    @Test func aValueThatCouldNotBeReadMatchesNothing() {
        let unread = [
            Caps.Machine(macOSMajor: nil, browser: "com.apple.Safari", browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: nil, browserMajor: 27),
            Caps.Machine(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: nil),
            Caps.Machine(macOSMajor: nil, browser: nil, browserMajor: nil),
        ]
        for machine in unread {
            #expect(!Caps.builtIn.windowMatches(machine))
            #expect(!Caps.builtIn.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: machine))
        }
    }

    @Test func theSwitchOffIsNotAvailable() {
        #expect(!Caps.builtIn.available(.claude, switchOn: false, sha256: Self.claudeHash, machine: Self.mac))
        #expect(!Caps.builtIn.available(.codex, switchOn: false, sha256: Self.codexHash, machine: Self.mac))
    }

    @Test func availableOnlyWhenEveryValueMatchesAtOnce() {
        let machines = [Self.mac, Caps.Machine(macOSMajor: 28, browser: "com.apple.Safari", browserMajor: 27)]
        for on in [true, false] {
            for hash in [Self.codexHash, Self.claudeHash] {
                for machine in machines {
                    let all = on && hash == Self.codexHash && machine == Self.mac
                    #expect(Caps.builtIn.available(.codex, switchOn: on, sha256: hash, machine: machine) == all)
                }
            }
        }
    }

    // MARK: The list itself

    @Test func anEmptyListMakesNothingInApp() {
        #expect(Caps.none.windows.isEmpty && Caps.none.clis.isEmpty)
        #expect(!Caps.none.windowMatches(Self.mac))
        for tool in Identity.Tool.allCases {
            for hash in [Self.claudeHash, Self.codexHash] {
                #expect(Caps.none.cli(tool, sha256: hash) == nil)
                #expect(!Caps.none.available(tool, switchOn: true, sha256: hash, machine: Self.mac))
            }
        }
    }

    @Test func aListWithoutTheWindowOrWithoutTheCLIMakesNothingInApp() {
        let noWindow = Caps(windows: [], clis: Caps.builtIn.clis)
        #expect(noWindow.cli(.claude, sha256: Self.claudeHash) != nil)
        #expect(!noWindow.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))

        let noCLI = Caps(windows: Caps.builtIn.windows, clis: [])
        #expect(noCLI.windowMatches(Self.mac))
        #expect(!noCLI.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))

        // Removing one route leaves the other as it was.
        let codexOnly = Caps(windows: Caps.builtIn.windows, clis: Caps.builtIn.clis.filter { $0.tool == .codex })
        #expect(!codexOnly.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))
        #expect(codexOnly.available(.codex, switchOn: true, sha256: Self.codexHash, machine: Self.mac))
    }

    @Test func anEntryThatIsNotWholeNeverMatches() {
        let good = Caps.CLI(tool: .codex, sha256: Self.codexHash, version: "0.172.0", basis: "rust-v0.172.0",
                            route: .codexPrompt(.codex_0_172_0))
        #expect(good.isWhole)

        var wrongRoute = good
        wrongRoute.route = .claudeLink(.claudeCode_2_1_348)
        var noBasis = good
        noBasis.basis = ""
        var shortHash = good
        shortHash.sha256 = String(Self.codexHash.dropLast())
        var upperHash = good
        upperHash.sha256 = Self.codexHash.uppercased()
        var wrongTool = good
        wrongTool.tool = .antigravity

        for bad in [wrongRoute, noBasis, shortHash, upperHash, wrongTool] {
            #expect(!bad.isWhole)
            let caps = Caps(windows: Caps.builtIn.windows, clis: [bad])
            #expect(caps.cli(bad.tool, sha256: bad.sha256) == nil)
            #expect(!caps.available(bad.tool, switchOn: true, sha256: bad.sha256, machine: Self.mac))
        }
    }

    @Test func theVersionTextNeverDecidesAMatch() {
        var entry = Caps.builtIn.clis[0]
        entry.version = "something else"
        let caps = Caps(windows: Caps.builtIn.windows, clis: [entry])
        #expect(caps.available(.claude, switchOn: true, sha256: Self.claudeHash, machine: Self.mac))
    }
}
