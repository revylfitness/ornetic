import Foundation
import Testing
@testable import ProfileKit

/// Shapes recorded from the real CLI (plan F7, F9, F19) in a throwaway home.
@Suite struct PluginWireTests {
    let a = PluginID.of("a@m")

    func install(_ s: String, update: Bool = false, expected: PluginID? = nil) -> PluginWire.Parsed {
        PluginWire.parseInstallResult(stdout: Data(s.utf8), expected: expected ?? a, update: update)
    }

    func result(_ p: PluginWire.Parsed, sourceLocation: SourceLocation = #_sourceLocation) -> PluginWire.InstallResult? {
        guard case .result(let r) = p else { Issue.record("expected a result, got \(p)", sourceLocation: sourceLocation); return nil }
        return r
    }

    // MARK: Install

    @Test func installOk() {
        let r = result(install(#"{"command":"install","outcome":"ok","plugin":"a@m","pluginId":"a@m","scope":"user","unsetOptionCount":2,"configApplied":true,"message":"Installed a"}"#))
        #expect(r == PluginWire.InstallResult(outcome: .ok, unsetOptionCount: 2, message: "Installed a"))
    }

    @Test func installAlreadyInstalled() {
        let r = result(install(#"{"command":"install","outcome":"ok","plugin":"a@m","pluginId":"a@m","scope":"user","installedVersion":"1.0.0","availableVersion":"1.1.0","message":"already installed"}"#))
        #expect(r?.outcome == .ok)
        #expect(r?.updateOutcome == nil)
    }

    @Test func installNotFoundCarriesOnlyPlugin() {
        let r = result(install(#"{"command":"install","outcome":"failed","plugin":"a@m","scope":"user","failureCode":"not_found","message":"Plugin not found"}"#))
        #expect(r?.outcome == .failed)
        #expect(r?.failureCode == "not_found")
    }

    @Test func installAnsweredByDirectory() {
        let p = install(#"{"command":"install","outcome":"ok","plugin":"x@claude-plugins-official","pluginId":"x@anthropic-plugin-directory","scope":"user"}"#,
                        expected: .of("x@claude-plugins-official"))
        #expect(p == .otherId(.of("x@anthropic-plugin-directory")))
        #expect(install(#"{"outcome":"ok","pluginId":"noat","scope":"user"}"#) == .otherId(nil))
    }

    @Test func installRefusedCommandSource() {
        let r = result(install(#"{"command":"install","outcome":"failed","plugin":"a@m","pluginId":"a@m","scope":"user","failureCode":"command_source_refused","shownCommand":{"command":"npx","args":["x"]},"message":"Refused"}"#))
        #expect(r?.failureCode == "command_source_refused")
    }

    @Test func installFailureCodesAreKeptOrFolded() {
        for code in PluginWire.failureCodes {
            #expect(result(install(#"{"outcome":"failed","pluginId":"a@m","scope":"user","failureCode":"\#(code)"}"#))?.failureCode == code)
        }
        #expect(result(install(#"{"outcome":"failed","pluginId":"a@m","scope":"user","failureCode":"/Users/me/secret path"}"#))?.failureCode == "other")
        #expect(result(install(#"{"outcome":"failed","pluginId":"a@m","scope":"user"}"#))?.failureCode == "other")
        #expect(result(install(#"{"outcome":"ok","pluginId":"a@m","scope":"user","failureCode":"not_found"}"#))?.failureCode == nil)
        #expect(PluginWire.failureCode(nil) == nil)
    }

    @Test func installLineSelection() {
        let human = "Installing a@m…\n{\"outcome\":\"ok\",\"pluginId\":\"a@m\",\"scope\":\"user\"}\nDone. Restart Claude.\n"
        #expect(result(install(human))?.outcome == .ok)
        let two = "{\"outcome\":\"failed\",\"pluginId\":\"a@m\",\"scope\":\"user\"}\n  {\"outcome\":\"ok\",\"pluginId\":\"a@m\",\"scope\":\"user\"}  \n"
        #expect(result(install(two))?.outcome == .ok, "the last object wins")
        #expect(install("") == .noResult)
        #expect(install("Error: something\n") == .noResult)
        #expect(install("[1,2]\n") == .noResult)
        #expect(install("{\"outcome\":\"ok\"}") == .noResult, "no ID")
        #expect(install("{\"outcome\":\"ok\",\"pluginId\":\"a@m\",\"scope\":\"project\"}") == .noResult)
        #expect(install("{\"outcome\":\"maybe\",\"pluginId\":\"a@m\",\"scope\":\"user\"}") == .noResult)
        #expect(result(install("{\"outcome\":\"ok\",\"pluginId\":\"a@m\"}"))?.outcome == .ok, "no scope at all is fine")
        #expect(PluginWire.parseInstallResult(stdout: Data([0xff, 0xfe, 0x7b]), expected: a, update: false) == .noResult)
    }

    @Test func installFieldValidation() {
        let r = result(install(#"{"outcome":"ok","pluginId":"a@m","scope":"user","unsetOptionCount":-1,"oldVersion":"1.0.0 ; rm","newVersion":"1.1.0+build_2"}"#))
        #expect(r?.unsetOptionCount == nil)
        #expect(r?.oldVersion == nil)
        #expect(r?.newVersion == "1.1.0+build_2")
        #expect(result(install(#"{"outcome":"ok","pluginId":"a@m","unsetOptionCount":"2"}"#))?.unsetOptionCount == nil)
        #expect(result(install(#"{"outcome":"ok","pluginId":"a@m","unsetOptionCount":10000}"#))?.unsetOptionCount == nil)
        #expect(result(install(#"{"outcome":"ok","pluginId":"a@m","unsetOptionCount":0}"#))?.unsetOptionCount == 0)
        #expect(PluginWire.safeVersion("") == nil)
        #expect(PluginWire.safeVersion(String(repeating: "1", count: 65)) == nil)
        #expect(PluginWire.safeVersion("1.0.0-\u{e9}") == nil)
    }

    // MARK: Update

    @Test func updateOutcomes() {
        var r = result(install(#"{"command":"update","outcome":"ok","plugin":"a@m","pluginId":"a@m","scope":"user","updateOutcome":"updated","oldVersion":"1.0.0","newVersion":"1.1.0"}"#, update: true))
        #expect(r == PluginWire.InstallResult(outcome: .ok, updateOutcome: .updated, oldVersion: "1.0.0", newVersion: "1.1.0"))

        r = result(install(#"{"command":"update","outcome":"ok","pluginId":"a@m","scope":"user","updateOutcome":"up_to_date","oldVersion":"1.1.0","newVersion":"1.1.0"}"#, update: true))
        #expect(r?.updateOutcome == .upToDate)

        r = result(install(#"{"command":"update","outcome":"ok","pluginId":"a@m","scope":"user","updateOutcome":"updated","oldVersion":"1.0.0","newVersion":"0.9.0"}"#, update: true))
        #expect(r?.updateOutcome == .updated, "a downgrade is reported as updated")
        #expect(r?.newVersion == "0.9.0")

        #expect(install(#"{"command":"update","outcome":"ok","pluginId":"a@m","scope":"user"}"#, update: true) == .noResult)
        #expect(install(#"{"command":"update","outcome":"ok","pluginId":"a@m","scope":"user","updateOutcome":"sideways"}"#, update: true) == .noResult)

        r = result(install(#"{"command":"update","outcome":"failed","plugin":"a@m","pluginId":"a@m","scope":"user","failureCode":"not_installed"}"#, update: true))
        #expect(r?.outcome == .failed && r?.failureCode == "not_installed" && r?.updateOutcome == nil)
    }

    @Test func installIgnoresUpdateOutcome() {
        #expect(result(install(#"{"outcome":"ok","pluginId":"a@m","updateOutcome":"updated"}"#))?.updateOutcome == nil)
    }

    // MARK: Configure

    func configure(_ s: String, expected: PluginID? = nil) -> PluginWire.Configure {
        PluginWire.parseConfigure(stdout: Data(s.utf8), expected: expected ?? a)
    }

    @Test func configureRequiredAndUnset() {
        let json = #"""
        {"pluginId":"a@m","schema":{"token":{"type":"string","required":true,"sensitive":true},"region":{"type":"string","required":true},
         "theme":{"type":"string"},"debug":{"type":"boolean","required":false}},
         "unconfigured":["token","theme","debug"],"inputs":{"region":"SECRET-REGION-VALUE","token":"SECRET-TOKEN"}}
        """#
        let c = configure(json)
        #expect(c == .required(["token"]))
        #expect(!String(describing: c).contains("SECRET"))
    }

    @Test func configureNothingLeft() {
        #expect(configure(#"{"pluginId":"a@m","schema":{"token":{"required":true}},"unconfigured":[]}"#) == .required([]))
        #expect(configure(#"{"pluginId":"a@m","schema":{},"unconfigured":[]}"#) == .required([]))
    }

    @Test func configureUnavailable() {
        let cases = [
            #"{"pluginId":"b@m","schema":{},"unconfigured":[]}"#,
            #"{"schema":{},"unconfigured":[]}"#,
            #"[]"#,
            #"{"pluginId":"a@m","unconfigured":[]}"#,
            #"{"pluginId":"a@m","schema":{}}"#,
            #"{"pluginId":"a@m","schema":{},"unconfigured":[1]}"#,
            #"{"pluginId":"a@m","schema":{"bad key":{"required":true}},"unconfigured":["bad key"]}"#,
            "{\"pluginId\":\"a@m\",\"schema\":{},\"unconfigured\":[]}\n{\"pluginId\":\"a@m\",\"schema\":{},\"unconfigured\":[]}",
            "Configuring a@m\n{\"pluginId\":\"a@m\",\"schema\":{},\"unconfigured\":[]}",
            "",
        ]
        for s in cases { #expect(configure(s) == .unavailable, "\(s)") }
        #expect(PluginWire.isSafeKey("api_key-2.x"))
        #expect(!PluginWire.isSafeKey(""))
        #expect(!PluginWire.isSafeKey(String(repeating: "k", count: 65)))
    }
}
