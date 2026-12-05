import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

@Suite struct DirectoryTests {
    func rows(_ bodies: [String], _ term: String, limit: Int = 8) -> [ServerDirectory.Row] {
        ServerDirectory.rows(from: bodies.map { Data($0.utf8) }, term: term, limit: limit) ?? []
    }

    func body(_ servers: String) -> String { #"{"servers":[\#(servers)],"metadata":{"count":1}}"# }

    func record(_ name: String, _ remote: String, status: String = "active") -> String {
        #"{"server":{"name":"\#(name)","version":"1.0.0","remotes":[\#(remote)]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"\#(status)","isLatest":true}}}"#
    }

    // MARK: The built-in list

    @Test func everyBuiltInCanBeAddedAsItIs() {
        let all = ServerDirectory.builtIn
        #expect(all.count >= 30)
        #expect(Set(all.map(\.name)).count == all.count)
        #expect(all.map(\.name) == all.map(\.name).sorted())
        for e in all {
            let p = ServerDirectory.proposal(e)
            #expect(p.blocked == nil, "\(e.name): \(p.blocked ?? "")")
            #expect(p.name == e.name && Resolver.isValidName(p.name))
            #expect(p.keys.count == e.keys.count && p.keys.allSatisfy { $0.value == nil })
            if let address = e.address {
                let a = Address(address)
                #expect(a?.scheme == "https" && a?.userinfo == nil && a?.port == nil && a?.query == nil, "\(e.name)")
                #expect(ServerDirectory.isPublicHost(a?.host ?? ""), "\(e.name)")
                #expect(e.command.isEmpty)
                #expect(ServerIntake.read(address) != .unreadable(ServerIntake.cantRead), "\(e.name) can't be pasted either")
            } else {
                #expect(e.command.first == "npx", "\(e.name) runs something other than npx")
            }
        }
    }

    @Test func builtInKeysBecomeReferences() {
        func entry(_ n: String) -> ServerDirectory.Entry { ServerDirectory.builtIn.first { $0.name == n }! }
        let github = ServerDirectory.proposal(entry("github"))
        #expect(github.def.canonicalString == #"{"headers":{"Authorization":"Bearer ${GITHUB_TOKEN}"},"type":"http","url":"https://api.githubcopilot.com/mcp/"}"#)
        #expect(github.keys.map(\.variable) == ["GITHUB_TOKEN"] && github.keys[0].optional == false)
        let statsig = ServerDirectory.proposal(entry("statsig"))
        #expect(statsig.def.objectValue?["headers"]?.canonicalString == #"{"statsig-api-key":"${STATSIG_API_KEY}"}"#)
        let context7 = ServerDirectory.proposal(entry("context7"))
        #expect(context7.keys.map(\.variable) == ["CONTEXT7_TOKEN"] && context7.keys[0].optional)
        let playwright = ServerDirectory.proposal(entry("playwright"))
        #expect(playwright.def.canonicalString == #"{"args":["@playwright/mcp@latest"],"command":"npx","type":"stdio"}"#)
        #expect(playwright.keys.isEmpty)
        #expect(ServerDirectory.proposal(entry("linear")).def.canonicalString == #"{"type":"http","url":"https://mcp.linear.app/mcp"}"#)
    }

    @Test func anOptionalKeyLeftEmptyTakesItsHeaderWithIt() {
        let p = ServerDirectory.proposal(ServerDirectory.builtIn.first { $0.name == "context7" }!)
        #expect(ServerDirectory.dropping(["CONTEXT7_TOKEN"], from: p.def).canonicalString == #"{"type":"http","url":"https://mcp.context7.com/mcp"}"#)
        #expect(ServerDirectory.dropping([], from: p.def) == p.def)
        #expect(ServerDirectory.dropping(["OTHER"], from: p.def) == p.def)
        let two = try! JSONValue.parse(#"{"type":"http","url":"https://x.example.com","headers":{"A":"Bearer ${ONE}","B":"${TWO}"}}"#)
        #expect(ServerDirectory.dropping(["ONE"], from: two).canonicalString == #"{"headers":{"B":"${TWO}"},"type":"http","url":"https://x.example.com"}"#)
    }

    // MARK: What was typed

    @Test func onlyNamesAreLookedUp() {
        #expect(ServerDirectory.term("  GitHub ") == "github")
        #expect(ServerDirectory.term("hugging face") == "hugging face")
        #expect(ServerDirectory.term("context7") == "context7")
        for no in ["", " ", "a b c", "https://mcp.linear.app/mcp", "mcp.linear.app/mcp", "npx -y foo", "{\"a\":1}", "claude mcp add x",
                   String(repeating: "a", count: 31), "-x", "gît"] {
            #expect(ServerDirectory.term(no) == nil, "\(no)")
        }
    }

    @Test func matchesStartWithTheNameThenHoldIt() {
        func names(_ t: String) -> [String] { ServerDirectory.matches(t).map(\.name) }
        #expect(names("git") == ["github", "gitlab"])
        #expect(names("GitH") == ["github"])
        #expect(names("jira") == ["atlassian"])
        #expect(names("hf") == ["huggingface"])
        #expect(names("hugging face") == ["huggingface"])
        #expect(names("chrome dev") == ["chrome-devtools"])
        #expect(names("hub") == ["github"])
        #expect(names("s").first == "sentry" && names("s").count <= 6)
        #expect(names("zzz").isEmpty && names("").isEmpty && names("https://github.com").isEmpty)
        // Two letters only match the start of a name.
        #expect(!names("la").contains("gitlab"))
    }

    @Test func onlyPlainNamesMayBeAsked() {
        for yes in ["neon", "resend", "context7", "open-router", "mcp.linear.app", " Attio "] {
            #expect(ServerDirectory.canAsk(yes), "\(yes)")
        }
        for no in ["", "ne", "my server", "ghp_abcdefgh", "sk-live", "github_pat_x", "xoxb-team", "abc1234", "Ab1cd", "token",
                   "secret-thing", "bearer", String(repeating: "a", count: 25), "hf_abcdef", "eyJhbGci", "https://x.io", "a/b"] {
            #expect(!ServerDirectory.canAsk(no), "\(no)")
        }
    }

    // MARK: The registry's answer

    @Test func neonComesBackInOrder() {
        let got = rows(FixtureRegistry.neon, "neon")
        #expect(got.map(\.registryName) == ["com.neon/mcp", "io.github.mcp-dir/neon-mcp", "com.neonloops/neonloops", "io.usefulapi/neon-crm",
                                           "solutions.avineon/mcp", "io.github.neonix-video/neonix-mcp"])
        let neon = got[0]
        #expect(neon.address == "https://mcp.neon.tech/mcp" && neon.host == "mcp.neon.tech" && neon.type == "http")
        // Its key is optional (the registry doesn't say required); its read-only setting isn't a key and is left out.
        #expect(neon.keys == [ServerDirectory.KeyHeader("Authorization", optional: true)])
        #expect(rows(FixtureRegistry.neon, "neon", limit: 2).count == 2)
        // The same record in both answers is listed once.
        #expect(rows(FixtureRegistry.neon + FixtureRegistry.neon, "neon").count == 6)
    }

    @Test func aRegistryRowBecomesAServerWithItsKeyAskedFor() {
        let p = ServerDirectory.proposal(rows(FixtureRegistry.neon, "neon")[0])
        #expect(p.name == "neon" && p.blocked == nil)
        #expect(p.def.canonicalString == #"{"headers":{"Authorization":"Bearer ${NEON_TOKEN}"},"type":"http","url":"https://mcp.neon.tech/mcp"}"#)
        #expect(p.keys.map(\.variable) == ["NEON_TOKEN"] && p.keys[0].optional && p.keys[0].value == nil)
        #expect(p.keys[0].place == "Authorization header")
    }

    @Test func linearsOwnServerIsFirst() {
        let got = rows([RegistrySamples.linearA, RegistrySamples.linearB], "linear")
        #expect(got.first?.registryName == "app.linear/linear")
        #expect(got.first?.address == "https://mcp.linear.app/mcp" && got.first?.keys.isEmpty == true)
        #expect(got.count <= 8 && got.allSatisfy { $0.address.hasPrefix("https://") })
        #expect(ServerDirectory.isOwnDomain(got[0]))
    }

    @Test func aHeaderTheRegistryFixesIsNotOffered() {
        let got = rows([RegistrySamples.posthogA, RegistrySamples.posthogB], "posthog")
        #expect(!got.contains { $0.registryName.lowercased() == "io.github.posthog/mcp" })
        // Package-only entries are never offered: one click must not run someone's package.
        #expect(got.map(\.registryName) == ["io.github.pipeworx-io/posthog"])
    }

    @Test func gitHubsOwnServerLeadsAndOldOrOddOnesAreLeftOut() {
        let got = rows([RegistrySamples.githubA, RegistrySamples.githubB], "github")
        #expect(Array(got.map(\.registryName).prefix(3)) == ["io.github.github/github-mcp-server", "com.robinsonaisystems/github", "com.thenextgennexus/github-mcp-server"])
        let names = Set(got.map(\.registryName))
        #expect(!names.contains("dev.reapx/github-repos"))                                 // deprecated
        #expect(!names.contains("io.github.TheNextGenNexus/github-analytics-mcp-server"))  // deprecated, package only
        #expect(!names.contains("app.tuper/github-repos"))                                 // the address carries a query
        let sse = got.first { $0.registryName == "io.github.therealMrFunGuy/github-insights" }
        #expect(sse?.type == "sse" && sse?.keys == [ServerDirectory.KeyHeader("X-API-Key")])
        #expect(got.first { $0.registryName == "com.thenextgennexus/github-mcp-server" }?.keys == [ServerDirectory.KeyHeader("Authorization")])
        #expect(got[0].keys == [ServerDirectory.KeyHeader("Authorization", optional: true)])
    }

    @Test func addressesWithBlanksAreLeftOutAndHttpIsPreferred() {
        let got = rows([RegistrySamples.odd], "x")
        #expect(Set(got.map(\.registryName)) == ["co.axiom/mcp", "ai.waystation/airtable"])
        #expect(got.first { $0.registryName == "co.axiom/mcp" }?.address == "https://mcp.axiom.co/mcp")
        #expect(got.allSatisfy { $0.type == "http" })
    }

    @Test func anythingButPlainHttpsOnAPublicHostIsLeftOut() {
        let bad = [
            #"{"type":"streamable-http","url":"http://mcp.acme.com/mcp"}"#,
            #"{"type":"streamable-http","url":"https://localhost/mcp"}"#,
            #"{"type":"streamable-http","url":"https://127.0.0.1/mcp"}"#,
            #"{"type":"streamable-http","url":"https://10.0.0.8/mcp"}"#,
            #"{"type":"streamable-http","url":"https://printer.local/mcp"}"#,
            #"{"type":"streamable-http","url":"https://intranet/mcp"}"#,
            #"{"type":"streamable-http","url":"https://user:pass@mcp.acme.com/mcp"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com:8443/mcp"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp?key=abc"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp#x"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/${HOME}"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/{id}"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acmé.com/mcp"}"#,
            #"{"type":"stdio","url":"https://mcp.acme.com/mcp"}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","variables":{"a":{}}}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"Authorization","value":"Bearer abc"}]}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"X-Team","isRequired":true}]}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"Bad Name","isSecret":true}]}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"Authorization","isSecret":true,"default":"x"}]}"#,
            #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"A","isSecret":true},{"name":"a","isSecret":true}]}"#,
        ]
        for (i, r) in bad.enumerated() {
            #expect(rows([body(record("com.acme/case\(i)", r))], "acme").isEmpty, "\(r)")
        }
        let good = #"{"type":"streamable-http","url":"https://mcp.acme.com/mcp","headers":[{"name":"X-Api-Key","isSecret":true,"isRequired":true},{"name":"X-Region"}]}"#
        #expect(rows([body(record("com.acme/ok", good))], "acme").first?.keys == [ServerDirectory.KeyHeader("X-Api-Key")])
        #expect(rows([body(record("com.acme/old", good, status: "deprecated"))], "acme").isEmpty)
        #expect(rows([body(record("not a name", good))], "acme").isEmpty)
        #expect(rows([body(record("com.acme/a b", good))], "acme").isEmpty)
    }

    @Test func anAnswerThatCantBeReadIsAFailureNotAnEmptyList() {
        #expect(ServerDirectory.rows(from: [Data("<html>".utf8)], term: "neon") == nil)
        #expect(ServerDirectory.rows(from: [], term: "neon") == nil)
        #expect(ServerDirectory.rows(from: [Data(#"{"servers":[]}"#.utf8)], term: "neon") == [])
        #expect(ServerDirectory.rows(from: [Data("nope".utf8), Data(FixtureRegistry.neon[1].utf8)], term: "neon")?.first?.registryName == "com.neon/mcp")
    }

    // MARK: Asking

    @Test func theQuestionIsTheWordAndNothingElse() {
        #expect(LiveRegistry.addresses("neon").map(\.absoluteString) == [
            "https://registry.modelcontextprotocol.io/v0.1/servers?search=/neon&version=latest&limit=100",
            "https://registry.modelcontextprotocol.io/v0.1/servers?search=neon/&version=latest&limit=100",
        ])
    }

    @Test func theRealRegistryIsNeverAskedAboutSomethingThatIsntAName() async {
        // These are refused before anything is sent, so this needs no network.
        for no in ["ghp_abcdefgh", "my server", "ab", "https://x.io"] {
            await #expect(throws: RegistryError.self) { _ = try await LiveRegistry().search(no) }
        }
    }

    @Test func theFixtureAnswersWithoutTheNetwork() async throws {
        let f = FixtureRegistry()
        #expect(try await f.search("neon").count == 2)
        #expect(rows(try await f.search("nothing").map { String(decoding: $0, as: UTF8.self) }, "nothing").isEmpty)
        await #expect(throws: RegistryError.self) { _ = try await f.search("offline") }
        #expect(f.asked == ["neon", "nothing", "offline"])
    }
}
