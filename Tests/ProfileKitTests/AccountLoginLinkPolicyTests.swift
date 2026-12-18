import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// The shape a login link must have: the recorded shape passes as the bytes it came in, and each single change
/// to it is refused.
@Suite struct AccountLoginLinkPolicyTests {
    static let policy = AccountLoginLinkPolicy.claudeCode_2_1_348

    static let front = "https://claude.com/cai/oauth/authorize?"
    static let scope = "org%3Acreate_api_key+user%3Aprofile+user%3Ainference+user%3Asessions%3Aclaude_code+user%3Amcp_servers+user%3Afile_upload+user%3Aplugins+user%3Aprivacy_consents%3Awrite+org%3Adesktop_config"
    static let challenge = "pZ3xk9Qw-7LmN_2aBcD4eFgH5iJ6kL8mN0oPqRsTuVw"
    static let state = "A1b2C3d4E5f6G7h8I9j0-K_lMnOpQrStUvWxYz01234"

    /// The parameters of a link of the recorded shape, in the recorded order.
    static func parts(port: String = "54321", challenge: String = challenge, state: String = state) -> [String] {
        [
            "code=true",
            "client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e",
            "response_type=code",
            "redirect_uri=http%3A%2F%2Flocalhost%3A\(port)%2Fcallback",
            "scope=\(scope)",
            "code_challenge=\(challenge)",
            "code_challenge_method=S256",
            "state=\(state)",
        ]
    }

    static func link(_ parts: [String] = parts(), front: String = front) -> String {
        front + parts.joined(separator: "&")
    }

    static func accepts(_ text: String) -> Bool { policy.accept(Array(text.utf8)) != nil }

    /// A link with one parameter's whole value replaced.
    static func with(_ name: String, _ value: String) -> String {
        link(parts().map { $0.hasPrefix(name + "=") ? "\(name)=\(value)" : $0 })
    }

    // MARK: The recorded shape

    @Test func theRecordedShapePasses() throws {
        let text = Self.link()
        #expect(text.utf8.count == 500, "the recorded length with a five-digit port")
        let link = try #require(Self.policy.accept(Array(text.utf8)))
        #expect(link.port == 54321)
        #expect(link.handOver()?.absoluteString == text, "handed to macOS as the bytes received")
    }

    @Test func theRecordedShapeNamesEightParametersInOrder() {
        #expect(Self.policy.host == "claude.com" && Self.policy.path == "/cai/oauth/authorize")
        #expect(Self.policy.parameters.map(\.name) == ["code", "client_id", "response_type", "redirect_uri", "scope",
                                                         "code_challenge", "code_challenge_method", "state"])
        #expect(AccountLoginLinkPolicy.refusal == .unknownLink && AccountLoginLinkPolicy.refusal.number == 3)
    }

    @Test func theEdgesOfTheAllowedValuesPass() {
        #expect(Self.accepts(Self.link(Self.parts(port: "1024"))))
        #expect(Self.accepts(Self.link(Self.parts(port: "65535"))))
        #expect(Self.accepts(Self.link(Self.parts(port: "9999"))))
        #expect(Self.accepts(Self.link(Self.parts(challenge: String(repeating: "a", count: 20)))))
        #expect(Self.accepts(Self.link(Self.parts(state: String(repeating: "Z", count: 200)))))
        #expect(Self.accepts(Self.link(Self.parts(state: "abc-DEF.123_xyz~" + String(repeating: "9", count: 10)))))
        #expect(Self.accepts(Self.with("code", "true")))
    }

    // MARK: One change each

    @Test func aDifferentSchemeFails() {
        for front in ["http://claude.com/cai/oauth/authorize?", "HTTPS://claude.com/cai/oauth/authorize?",
                      "https:/claude.com/cai/oauth/authorize?", "claude://claude.com/cai/oauth/authorize?",
                      "//claude.com/cai/oauth/authorize?"] {
            #expect(!Self.accepts(Self.link(front: front)), "\(front)")
        }
    }

    @Test func aDifferentHostFails() {
        for host in ["claude.ai", "Claude.com", "claude.com.", "www.claude.com", "claude.com.example.org",
                     "xclaude.com", "claude.co", "localhost", "claude%2Ecom"] {
            #expect(!Self.accepts(Self.link(front: "https://\(host)/cai/oauth/authorize?")), "\(host)")
        }
    }

    @Test func aDifferentPathFails() {
        for path in ["/oauth/authorize", "/cai/oauth/authorize/", "/cai/oauth/Authorize", "/cai//oauth/authorize",
                     "/cai/oauth/authorize/..", "/cai/oauth/%61uthorize", "", "/"] {
            #expect(!Self.accepts(Self.link(front: "https://claude.com\(path)?")), "\"\(path)\"")
        }
        #expect(!Self.accepts("https://claude.com/cai/oauth/authorize"))
        #expect(!Self.accepts("https://claude.com/cai/oauth/authorize?"))
    }

    @Test func anExtraParameterFails() {
        let parts = Self.parts()
        for at in 0...parts.count {
            var more = parts
            more.insert("extra=1", at: at)
            #expect(!Self.accepts(Self.link(more)), "an extra parameter at \(at)")
        }
        #expect(!Self.accepts(Self.link() + "&"))
        #expect(!Self.accepts(Self.link() + "&="))
        #expect(!Self.accepts(Self.link(front: Self.front + "&")))
        #expect(!Self.accepts(Self.link().replacingOccurrences(of: "&scope=", with: "&&scope=")))
        #expect(!Self.accepts(Self.link() + "&prompt=none"))
    }

    @Test func aMissingParameterFails() {
        let parts = Self.parts()
        for at in parts.indices {
            var fewer = parts
            fewer.remove(at: at)
            #expect(!Self.accepts(Self.link(fewer)), "without \(parts[at].prefix(12))")
        }
        // A name with no value, and a name with no "=".
        for name in Self.policy.parameters.map(\.name) {
            #expect(!Self.accepts(Self.with(name, "")), "\(name) empty")
            #expect(!Self.accepts(Self.link(Self.parts().map { $0.hasPrefix(name + "=") ? name : $0 })), "\(name) bare")
        }
    }

    @Test func aParameterTwiceFails() {
        let parts = Self.parts()
        for at in parts.indices {
            var twice = parts
            twice.insert(parts[at], at: at)
            #expect(!Self.accepts(Self.link(twice)), "\(parts[at].prefix(12)) twice in a row")
            #expect(!Self.accepts(Self.link(parts + [parts[at]])), "\(parts[at].prefix(12)) again at the end")
        }
        #expect(!Self.accepts(Self.link(Self.parts() + ["redirect_uri=http%3A%2F%2Flocalhost%3A1%2Fcallback"])))
    }

    @Test func parametersInAnotherOrderFail() {
        let parts = Self.parts()
        for at in 0..<(parts.count - 1) {
            var swapped = parts
            swapped.swapAt(at, at + 1)
            #expect(!Self.accepts(Self.link(swapped)), "\(at) and \(at + 1) swapped")
        }
        #expect(!Self.accepts(Self.link(parts.reversed())))
    }

    @Test func aPortInTheLinkFails() {
        for host in ["claude.com:443", "claude.com:8443", "claude.com:", "claude.com:0"] {
            #expect(!Self.accepts(Self.link(front: "https://\(host)/cai/oauth/authorize?")), "\(host)")
        }
    }

    @Test func aUserNameOrPasswordFails() {
        for host in ["user@claude.com", "user:secret@claude.com", "@claude.com", "claude.com@example.org",
                     "claude.com:x@example.org"] {
            #expect(!Self.accepts(Self.link(front: "https://\(host)/cai/oauth/authorize?")), "\(host)")
        }
    }

    @Test func aFragmentFails() {
        #expect(!Self.accepts(Self.link() + "#"))
        #expect(!Self.accepts(Self.link() + "#state=other"))
        #expect(!Self.accepts(Self.link(front: "https://claude.com/cai/oauth/authorize#?")))
        #expect(!Self.accepts(Self.with("state", Self.state + "#x")))
    }

    @Test func aWrongRedirectFails() {
        let wrong = [
            "http%3A%2F%2F127.0.0.1%3A54321%2Fcallback",
            "http%3A%2F%2Flocalhost.example.org%3A54321%2Fcallback",
            "https%3A%2F%2Flocalhost%3A54321%2Fcallback",
            "http%3A%2F%2Flocalhost%3A54321%2Fcallback%2F",
            "http%3A%2F%2Flocalhost%3A54321%2Fcb",
            "http%3A%2F%2Flocalhost%3A54321",
            "http%3A%2F%2Flocalhost%2Fcallback",
            "http%3A%2F%2Flocalhost%3A%2Fcallback",
            "http%3a%2f%2flocalhost%3a54321%2fcallback",
            "http://localhost:54321/callback",
            "http%3A%2F%2Flocalhost%3A54321%2Fcallback%3Fx%3D1",
            "http%3A%2F%2Fuser%40localhost%3A54321%2Fcallback",
            "http%3A%2F%2Flocalhost%3A54321%40example.org%2Fcallback",
            "http%3A%2F%2Flocalhost%3A80%2Fcallback",
            "http%3A%2F%2Flocalhost%3A1023%2Fcallback",
            "http%3A%2F%2Flocalhost%3A65536%2Fcallback",
            "http%3A%2F%2Flocalhost%3A99999%2Fcallback",
            "http%3A%2F%2Flocalhost%3A123456%2Fcallback",
            "http%3A%2F%2Flocalhost%3A01024%2Fcallback",
            "http%3A%2F%2Flocalhost%3A0%2Fcallback",
            "http%3A%2F%2Flocalhost%3A5432a%2Fcallback",
            "http%3A%2F%2Flocalhost%3A-5432%2Fcallback",
            "http%3A%2F%2Flocalhost%3A54%2532%2Fcallback",
            "http%3A%2F%2Flocalhost%3A5432+%2Fcallback",
            // The same length as the recorded one, with another end.
            "http%3A%2F%2Flocalhost%3A54321%2Fcallbacx",
            "http%3A%2F%2Flocalhost%3A54321%2FCallback",
            "http%3A%2F%2Flocalhost%3A54321%2fcallback",
            "http%3A%2F%2Flocalhost%3A54321%3Fcallback",
        ]
        for value in wrong { #expect(!Self.accepts(Self.with("redirect_uri", value)), "\(value)") }
    }

    @Test func anOverLongOrTooShortValueFails() {
        #expect(!Self.accepts(Self.link(Self.parts(state: String(repeating: "a", count: 201)))))
        #expect(!Self.accepts(Self.link(Self.parts(challenge: String(repeating: "a", count: 201)))))
        #expect(!Self.accepts(Self.link(Self.parts(state: String(repeating: "a", count: 19)))))
        #expect(!Self.accepts(Self.link(Self.parts(challenge: String(repeating: "a", count: 19)))))
        #expect(!Self.accepts(Self.with("code", "abcd")))
        #expect(!Self.accepts(Self.with("code", "fals")))
        #expect(!Self.accepts(Self.with("code", "")))
        #expect(!Self.accepts(Self.with("code", "tru")))
        #expect(!Self.accepts(Self.with("code", "truee")))
        #expect(!Self.accepts(Self.with("code", "TRUE")))
        #expect(!Self.accepts(Self.with("code", "tru3")))
    }

    @Test func aLinkOverTheSizeLimitFails() {
        // A shape that would allow a very long value still stops at 4096 bytes for the whole link.
        var wide = Self.policy
        wide.parameters = wide.parameters.map {
            $0.name == "state" ? AccountLoginLinkPolicy.Parameter("state", .token(min: 20, max: 8000)) : $0
        }
        let other = Self.link(Self.parts(state: "")).utf8.count
        let fits = Self.link(Self.parts(state: String(repeating: "a", count: 4096 - other)))
        let over = Self.link(Self.parts(state: String(repeating: "a", count: 4097 - other)))
        #expect(fits.utf8.count == 4096 && over.utf8.count == 4097)
        #expect(wide.accept(Array(fits.utf8)) != nil)
        #expect(wide.accept(Array(over.utf8)) == nil)
        #expect(wide.accept([]) == nil)
    }

    @Test func aPercentOrAPlusInAVariableValueFails() {
        for name in ["state", "code_challenge"] {
            let base = name == "state" ? Self.state : Self.challenge
            for bad in ["%41", "+", "%", "%2B", "=", "/", ":", "@", "!", "*", "'", "(", ")", ",", ";", "$", "?"] {
                #expect(!Self.accepts(Self.with(name, base + bad)), "\(name) with \(bad) at the end")
                #expect(!Self.accepts(Self.with(name, bad + base)), "\(name) with \(bad) at the start")
                let middle = String(base.prefix(10)) + bad + String(base.dropFirst(10))
                #expect(!Self.accepts(Self.with(name, middle)), "\(name) with \(bad) inside")
            }
        }
        #expect(!Self.accepts(Self.with("code", "tr%75")))
        #expect(!Self.accepts(Self.with("code", "tr+e")))
    }

    @Test func aDifferentEscapeOfAFixedValueFails() {
        let scope = Self.scope
        let others = [
            ("scope", scope.replacingOccurrences(of: "%3A", with: "%3a")),
            ("scope", scope.replacingOccurrences(of: "%3A", with: ":")),
            ("scope", scope.replacingOccurrences(of: "+", with: "%20")),
            ("scope", scope.replacingOccurrences(of: "_", with: "%5F")),
            ("scope", scope.replacingOccurrences(of: "org%3Acreate_api_key", with: "%6Frg%3Acreate_api_key")),
            ("scope", scope + "+user%3Aextra"),
            ("scope", String(scope.dropLast(19))),
            ("client_id", "9d1c250a%2De61b%2D44d9%2D88ed%2D5944d1962f5e"),
            ("client_id", "9D1C250A-E61B-44D9-88ED-5944D1962F5E"),
            ("client_id", "9d1c250a-e61b-44d9-88ed-5944d1962f5f"),
            ("response_type", "%63ode"),
            ("response_type", "token"),
            ("response_type", "Code"),
            ("code_challenge_method", "%53256"),
            ("code_challenge_method", "s256"),
            ("code_challenge_method", "plain"),
        ]
        for (name, value) in others { #expect(!Self.accepts(Self.with(name, value)), "\(name)=\(value.prefix(40))") }
    }

    @Test func anythingThatIsNotPlainASCIIFails() {
        let good = Array(Self.link().utf8)
        for byte: UInt8 in [0x00, 0x09, 0x0A, 0x0D, 0x1B, 0x20, 0x7F, 0x80, 0xC3, 0xFF] {
            var front = good, middle = good, end = good
            front.insert(byte, at: 0)
            middle.insert(byte, at: good.count - 10)
            end.append(byte)
            for bytes in [front, middle, end] {
                #expect(Self.policy.accept(bytes) == nil, "byte \(byte)")
            }
        }
        #expect(!Self.accepts(Self.with("state", "é" + Self.state)))
        #expect(!Self.accepts(Self.link(front: "https://cl\u{0430}ude.com/cai/oauth/authorize?")), "a look-alike letter")
    }

    @Test func nothingIsDecodedBeforeComparing() {
        // The same address in another spelling is another link.
        #expect(!Self.accepts(Self.link(front: "https://claude.com/cai/oauth/authorize%3F")))
        #expect(!Self.accepts(Self.link().replacingOccurrences(of: "&", with: "%26")))
        #expect(!Self.accepts(Self.link().replacingOccurrences(of: "client_id=", with: "client%5Fid=")))
        #expect(!Self.accepts(Self.link().replacingOccurrences(of: "state=", with: "State=")))
        #expect(!Self.accepts(Self.link().replacingOccurrences(of: "&", with: ";")))
    }

    // MARK: The shape and the link value

    @Test func aShapeThatCouldHideAnAddressRefusesEverything() {
        let text = Self.link()
        for (host, path) in [("user@claude.com", "/cai/oauth/authorize"), ("claude.com:443", "/cai/oauth/authorize"),
                             ("", "/cai/oauth/authorize"), ("claude.com", "cai/oauth/authorize"),
                             ("claude.com", "/cai/oauth/authorize?x=1"), ("claude.com/x", "/cai/oauth/authorize"),
                             ("claude.com", "")] {
            var odd = Self.policy
            odd.host = host
            odd.path = path
            let same = text.replacingOccurrences(of: "https://claude.com/cai/oauth/authorize", with: "https://\(host)\(path)")
            #expect(odd.accept(Array(same.utf8)) == nil, "\(host) \(path)")
            #expect(odd.accept(Array(text.utf8)) == nil)
        }
        var empty = Self.policy
        empty.parameters = []
        #expect(empty.accept(Array(text.utf8)) == nil)
        var noRedirect = Self.policy
        noRedirect.parameters.removeAll { $0.name == "redirect_uri" }
        #expect(noRedirect.accept(Array(Self.link(Self.parts().filter { !$0.hasPrefix("redirect_uri=") }).utf8)) == nil)
        // A shape with two return addresses has no single port to report, so it refuses a link that fits it.
        var twice = Self.policy
        twice.parameters.append(.init("return_to", .redirect(before: "http%3A%2F%2Flocalhost%3A", after: "%2Fcallback")))
        let both = Self.link(Self.parts() + ["return_to=http%3A%2F%2Flocalhost%3A54321%2Fcallback"])
        #expect(twice.accept(Array(both.utf8)) == nil)
        #expect(twice.accept(Array(text.utf8)) == nil)
    }

    @Test func theLinkHasNoTextOfItsOwn() throws {
        let text = Self.link()
        let link = try #require(Self.policy.accept(Array(text.utf8)))
        var dumped = ""
        dump(link, to: &dumped)
        let shown = [String(describing: link), String(reflecting: link), "\(link)", dumped,
                     String(describing: Optional(link)), String(reflecting: [link])]
        for s in shown {
            for secret in [Self.state, Self.challenge, "claude.com", "54321", "client_id", "https"] {
                #expect(!s.contains(secret), "\"\(s)\" shows \(secret)")
            }
        }
        #expect(Mirror(reflecting: link).children.isEmpty)
    }
}
