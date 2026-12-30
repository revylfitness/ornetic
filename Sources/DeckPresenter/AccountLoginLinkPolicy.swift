import Foundation

/// The login link Claude Code handed over, exactly as it was received.
///
/// It is never stored, never copied anywhere else and never rebuilt. It has no text of its own: asking for its
/// description, or looking inside it, gives nothing away.
public struct AccountLoginLink: Sendable, Equatable {
    private let bytes: [UInt8]
    /// The port on this Mac where the CLI waits for the browser's answer.
    public let port: Int

    fileprivate init(bytes: [UInt8], port: Int) {
        self.bytes = bytes
        self.port = port
    }

    /// The address for macOS's own login window, made from the bytes as they came. Nil if macOS would read the
    /// link differently from how it was checked.
    public func handOver() -> URL? {
        let text = String(decoding: bytes, as: UTF8.self)
        guard let url = URL(string: text), Array(url.absoluteString.utf8) == bytes else { return nil }
        return url
    }
}

extension AccountLoginLink: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "(not shown)" }
    public var debugDescription: String { "(not shown)" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: nil) }
}

/// The shape a login link must have before Ornetic hands it to macOS.
///
/// The link is compared as the bytes received. Nothing is decoded first, so two spellings of the same character
/// are two different links. Anything the shape doesn't name is refused.
public struct AccountLoginLinkPolicy: Hashable, Sendable {
    /// What one parameter's value may be.
    public enum Value: Hashable, Sendable {
        /// Equal to these bytes, percent-escapes included.
        case fixed(String)
        /// A fresh value from the CLI: letters, digits, `-`, `.`, `_` and `~` only, so no `%` and no `+`.
        case token(min: Int, max: Int)
        /// Where the CLI waits for the answer, in its recorded encoded form. Only the port's digits differ.
        case redirect(before: String, after: String)
    }

    public struct Parameter: Hashable, Sendable {
        public var name: String
        public var value: Value
        public init(_ name: String, _ value: Value) {
            self.name = name
            self.value = value
        }
    }

    public var host: String
    public var path: String
    /// Every parameter, once each, in the recorded order.
    public var parameters: [Parameter]

    public init(host: String, path: String, parameters: [Parameter]) {
        self.host = host
        self.path = path
        self.parameters = parameters
    }

    public static let maxBytes = 4096
    public static let ports = 1024...65535
    /// What you are told when a link doesn't have the shape.
    public static let refusal = AccountLoginFailure.unknownLink

    /// What Claude Code 2.1.358 hands over, as recorded on 2026-12-30. `code` held the same bytes in every
    /// run, so it is one of the fixed parameters.
    public static let claudeCode_2_1_358 = AccountLoginLinkPolicy(
        host: "claude.com",
        path: "/cai/oauth/authorize",
        parameters: [
            Parameter("code", .fixed("true")),
            Parameter("client_id", .fixed("9d1c250a-e61b-44d9-88ed-5944d1962f5e")),
            Parameter("response_type", .fixed("code")),
            Parameter("redirect_uri", .redirect(before: "http%3A%2F%2Flocalhost%3A", after: "%2Fcallback")),
            Parameter("scope", .fixed("org%3Acreate_api_key+user%3Aprofile+user%3Ainference+user%3Asessions%3Aclaude_code+user%3Amcp_servers+user%3Afile_upload+user%3Aplugins+user%3Aprivacy_consents%3Awrite+org%3Adesktop_config")),
            Parameter("code_challenge", .token(min: 20, max: 200)),
            Parameter("code_challenge_method", .fixed("S256")),
            Parameter("state", .token(min: 20, max: 200)),
        ])

    /// The link if it has exactly this shape, else nil.
    public func accept(_ received: [UInt8]) -> AccountLoginLink? {
        guard (1...Self.maxBytes).contains(received.count) else { return nil }
        // Plain ASCII: no control byte, no space, nothing above the ASCII range.
        guard received.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        guard !received.contains(UInt8(ascii: "#")) else { return nil }
        guard shapeIsUsable else { return nil }

        // Scheme, host and path are one fixed run of bytes, so a user name, a password or a port can't sit in it.
        let front = Array("https://\(host)\(path)?".utf8)
        guard received.count > front.count, received.starts(with: front) else { return nil }

        let pieces = received[front.count...].split(separator: UInt8(ascii: "&"), omittingEmptySubsequences: false)
        guard pieces.count == parameters.count else { return nil }
        var port: Int?
        for (piece, parameter) in zip(pieces, parameters) {
            let name = Array("\(parameter.name)=".utf8)
            guard piece.starts(with: name) else { return nil }
            let value = Array(piece.dropFirst(name.count))
            switch parameter.value {
            case .fixed(let want):
                guard value == Array(want.utf8) else { return nil }
            case .token(let min, let max):
                guard min >= 1, min <= max, (min...max).contains(value.count),
                      value.allSatisfy(Self.isUnreserved) else { return nil }
            case .redirect(let before, let after):
                guard port == nil, let p = Self.port(in: value, before: Array(before.utf8), after: Array(after.utf8))
                else { return nil }
                port = p
            }
        }
        guard let port else { return nil }

        // What macOS reads from the same bytes has to agree with what was just checked.
        let link = AccountLoginLink(bytes: received, port: port)
        guard let url = link.handOver(), url.scheme == "https", url.host == host, url.path == path,
              url.port == nil, url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        return link
    }

    /// A shape with a host or a path that could itself hold a user name, a port or a second address refuses
    /// every link.
    private var shapeIsUsable: Bool {
        let hostOK = !host.isEmpty && host.utf8.allSatisfy {
            Self.isLowercase($0) || Self.isDigit($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-")
        }
        let pathOK = path.utf8.first == UInt8(ascii: "/") && path.utf8.allSatisfy {
            Self.isUnreserved($0) || $0 == UInt8(ascii: "/")
        }
        return hostOK && pathOK && !parameters.isEmpty
    }

    private static func isDigit(_ b: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) }
    private static func isLowercase(_ b: UInt8) -> Bool { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(b) }
    private static func isUnreserved(_ b: UInt8) -> Bool {
        isDigit(b) || isLowercase(b) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(b)
            || b == UInt8(ascii: "-") || b == UInt8(ascii: ".") || b == UInt8(ascii: "_") || b == UInt8(ascii: "~")
    }

    /// The port between the two recorded runs of bytes: four or five digits, no leading zero, 1024 to 65535.
    private static func port(in value: [UInt8], before: [UInt8], after: [UInt8]) -> Int? {
        guard !before.isEmpty, !after.isEmpty, value.count >= before.count + after.count + 4,
              value.starts(with: before), value.suffix(after.count).elementsEqual(after) else { return nil }
        let digits = value[before.count..<(value.count - after.count)]
        guard (4...5).contains(digits.count), digits.allSatisfy(isDigit), digits.first != UInt8(ascii: "0"),
              let port = Int(String(decoding: digits, as: UTF8.self)), ports.contains(port) else { return nil }
        return port
    }
}
