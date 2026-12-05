import Foundation
import DeckPresenter

/// Asks the MCP registry about one word. Called only when "Search the MCP registry" is pressed.
public protocol RegistrySearching: Sendable {
    /// The registry's raw answers (one per question asked). Throws when none could be had.
    func search(_ term: String) async throws -> [Data]
}

public enum RegistryError: Error { case notAsked, noAnswer }

/// The real registry. Sends the word and nothing else: no cookies, no cache, no saved logins,
/// a plain client name, and it won't follow a redirect anywhere else.
public struct LiveRegistry: RegistrySearching {
    static let host = "registry.modelcontextprotocol.io"
    /// Far above any real answer (about 50 KB for 100 servers).
    static let most = 2_000_000

    public init() {}

    /// The two questions: names ending in the word (`app.linear/linear`) and publishers ending in it (`com.neon/mcp`).
    static func addresses(_ term: String) -> [URL] {
        ["/" + term, term + "/"].compactMap { q in
            var c = URLComponents()
            c.scheme = "https"
            c.host = host
            c.path = "/v0.1/servers"
            c.queryItems = [URLQueryItem(name: "search", value: q), URLQueryItem(name: "version", value: "latest"),
                            URLQueryItem(name: "limit", value: "100")]
            return c.url
        }
    }

    public func search(_ term: String) async throws -> [Data] {
        // Checked again here, so nothing that isn't a plain name can ever be sent.
        guard ServerDirectory.canAsk(term), let word = ServerDirectory.term(term) else { throw RegistryError.notAsked }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        config.httpAdditionalHeaders = ["User-Agent": "mcp-client/1.0", "Accept": "application/json", "Accept-Language": "en"]
        let session = URLSession(configuration: config, delegate: SameHost(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let urls = Self.addresses(word)
        let got = await withTaskGroup(of: Data?.self) { group in
            for u in urls { group.addTask { await Self.fetch(u, session) } }
            var out: [Data] = []
            for await d in group { if let d { out.append(d) } }
            return out
        }
        guard !got.isEmpty else { throw RegistryError.noAnswer }
        return got
    }

    static func fetch(_ url: URL, _ session: URLSession) async -> Data? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == host, data.count <= most else { return nil }
        return data
    }

    /// Follows a redirect only to the registry itself, over https.
    final class SameHost: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let ok = request.url?.scheme == "https" && request.url?.host == LiveRegistry.host
            completionHandler(ok ? request : nil)
        }
    }
}

/// Canned answers for the demo, tests and pictures: nothing leaves the Mac. `neon` has real (cut-down) answers,
/// `offline` fails, anything else finds nothing.
public final class FixtureRegistry: RegistrySearching, @unchecked Sendable {
    private let lock = NSLock()
    private var words: [String] = []

    public init() {}

    /// Every word that was asked about, in order.
    public var asked: [String] { lock.withLock { words } }

    public func search(_ term: String) async throws -> [Data] {
        lock.withLock { words.append(term) }
        if term == "offline" { throw RegistryError.noAnswer }
        if term == "neon" { return Self.neon.map { Data($0.utf8) } }
        return [Data(#"{"servers":[],"metadata":{"count":0}}"#.utf8)]
    }

    /// What the registry answered for `/neon` and `neon/` (2026-11), cut down to the fields that are read.
    public static let neon = [
        #"{"servers":[{"server":{"name":"com.neonloops/neonloops","version":"1.0.1","remotes":[{"type":"streamable-http","url":"https://app.neonloops.com/api/mcp/v1"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"io.github.mcp-dir/neon-mcp","version":"0.1.0","remotes":[{"type":"streamable-http","url":"https://api.mcp.ai/p_neon"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"io.github.neonix-video/neonix-mcp","version":"1.0.0","remotes":[{"type":"streamable-http","url":"https://www.neonix.video/api/mcp"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"io.usefulapi/neon-crm","version":"1.37.3","remotes":[{"type":"streamable-http","url":"https://neon-crm.usefulapi.io/mcp"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}}],"metadata":{"count":4}}"#,
        #"{"servers":[{"server":{"name":"com.neon/mcp","version":"2.0.0","remotes":[{"type":"streamable-http","url":"https://mcp.neon.tech/mcp","headers":[{"isSecret":true,"name":"Authorization"},{"format":"boolean","default":"false","name":"x-read-only"}]}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"io.github.jxoesneon/gemini-audio-mcp","version":"0.1.0","packages":[{"registryType":"oci","identifier":"ghcr.io/jxoesneon/gemini-audio-mcp:0.1.0"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"io.github.jxoesneon/ultranix-mcp","version":"1.4.0","packages":[{"registryType":"oci","identifier":"ghcr.io/jxoesneon/ultranix-mcp:1.4.0"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}},{"server":{"name":"solutions.avineon/mcp","version":"0.1.9","remotes":[{"type":"streamable-http","url":"https://agents.avineon.solutions/mcp"}]},"_meta":{"io.modelcontextprotocol.registry/official":{"status":"active","isLatest":true}}}],"metadata":{"count":4}}"#,
    ]
}
