import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// Reading what server docs give you to copy. Every key value here is made up.
@Suite struct IntakeTests {
    func all(_ text: String) -> [ServerIntake.Proposal] {
        if case .servers(let p) = ServerIntake.read(text) { return p }
        return []
    }

    func one(_ text: String, _ where_: SourceLocation = #_sourceLocation) -> ServerIntake.Proposal {
        let p = all(text)
        #expect(p.count == 1, "\(text)", sourceLocation: where_)
        return p.first ?? ServerIntake.Proposal(name: "?", def: .null)
    }

    func message(_ text: String) -> String? {
        if case .unreadable(let m) = ServerIntake.read(text) { return m }
        return nil
    }

    func j(_ s: String) -> JSONValue { (try? JSONValue.parse(s)) ?? .null }

    func encoded(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }

    // MARK: JSON

    @Test func jsonShapes() {
        let full = one(#"{"mcpServers": {"context7": {"command": "npx", "args": ["-y", "@upstash/context7-mcp"]}}}"#)
        #expect(full.name == "context7")
        #expect(full.def == j(#"{"type":"stdio","command":"npx","args":["-y","@upstash/context7-mcp"]}"#))
        #expect(full.keys.isEmpty && full.blocked == nil)

        let entry = one(#""linear": {"type": "http", "url": "https://mcp.linear.app/mcp"},"#)
        #expect(entry.name == "linear" && entry.def == j(#"{"type":"http","url":"https://mcp.linear.app/mcp"}"#))

        let bare = one(#"{"command": "foo"}"#)
        #expect(bare.def == j(#"{"type":"stdio","command":"foo"}"#))
        #expect(one(#"{"x": {"command": "foo"}}"#).name == "x")

        let vscode = one(#"{"servers": {"github": {"type": "http", "url": "https://api.githubcopilot.com/mcp/"}}}"#)
        #expect(vscode.name == "github")

        let named = one(#"{"name": "playwright", "command": "npx", "args": ["@playwright/mcp@latest"]}"#)
        #expect(named.name == "playwright" && named.def.objectValue?["name"] == nil)

        #expect(one(#"{"mcp": {"servers": {"a": {"command": "foo"}}}}"#).name == "a")
        #expect(one(#"{"mcp.servers": {"b": {"command": "foo"}}}"#).name == "b")

        let fenced = one("```json\n{\"mcpServers\": {\"c\": {\"command\": \"foo\"}}}\n```")
        #expect(fenced.name == "c")

        #expect(message("hello") == ServerIntake.cantRead)
        #expect(message(#"{"a": 1}"#) == ServerIntake.cantRead)
        #expect(message("") == ServerIntake.cantRead)
        #expect(message(#"{"mcpServers": {}}"#) == ServerIntake.cantRead)
    }

    @Test func commentsAndTrailingCommas() {
        let p = one("""
        {
          // my servers
          "mcpServers": {
            "notes": {
              "command": "node", /* the built file */
              "args": ["/Users/me/notes-mcp/dist/index.js",],
              "env": {"NOTES_DIR": "/Users/me/notes // not a comment",},
            },
          },
        }
        """)
        #expect(p.name == "notes")
        #expect(p.def == j(#"{"type":"stdio","command":"node","args":["/Users/me/notes-mcp/dist/index.js"],"env":{"NOTES_DIR":"/Users/me/notes // not a comment"}}"#))
    }

    @Test func otherToolsShapes() {
        // OpenCode
        let open = all(#"{"mcp": {"sentry": {"type": "remote", "url": "https://mcp.sentry.dev/mcp"}, "files": {"type": "local", "command": ["npx", "-y", "files-mcp"], "environment": {"ROOT": "/tmp"}}}}"#)
        #expect(open.map(\.name) == ["files", "sentry"])
        #expect(open.first?.def == j(#"{"type":"stdio","command":"npx","args":["-y","files-mcp"],"env":{"ROOT":"/tmp"}}"#))
        #expect(open.last?.def == j(#"{"type":"http","url":"https://mcp.sentry.dev/mcp"}"#))

        // Zed
        let zed = one(#"{"context_servers": {"some": {"command": {"path": "npx", "args": ["-y", "some-mcp"]}}}}"#)
        #expect(zed.name == "some" && zed.def == j(#"{"type":"stdio","command":"npx","args":["-y","some-mcp"]}"#))

        // Windsurf and Gemini
        #expect(one(#"{"mcpServers": {"figma": {"serverUrl": "https://mcp.figma.com/mcp"}}}"#).def == j(#"{"type":"http","url":"https://mcp.figma.com/mcp"}"#))
        #expect(one(#"{"mcpServers": {"g": {"httpUrl": "https://mcp.example.com/mcp"}}}"#).def == j(#"{"type":"http","url":"https://mcp.example.com/mcp"}"#))

        // Cursor's whole command line in "command"
        let line = one(#"{"command": "npx @playwright/mcp@latest"}"#)
        #expect(line.name == "playwright" && line.def == j(#"{"type":"stdio","command":"npx","args":["@playwright/mcp@latest"]}"#))
        let prefixed = one(#"{"command": "env DEBUG=1 npx -y some-mcp", "args": ["--stdio"]}"#)
        #expect(prefixed.def == j(#"{"type":"stdio","command":"npx","args":["-y","some-mcp","--stdio"],"env":{"DEBUG":"1"}}"#))

        // A path with a space stays whole when it has its own arguments.
        let path = one(#"{"mcpServers": {"x": {"command": "/Applications/My App/bin/x", "args": ["serve"]}}}"#)
        #expect(path.def.objectValue?["command"] == .string("/Applications/My App/bin/x"))
    }

    @Test func types() {
        func type(_ def: String) -> String? { one(#"{"mcpServers": {"s": \#(def)}}"#).def.objectValue?["type"]?.stringValue }
        #expect(type(#"{"url": "https://mcp.example.com/mcp"}"#) == "http")
        #expect(type(#"{"url": "https://mcp.example.com/sse"}"#) == "sse")
        #expect(type(#"{"url": "https://mcp.example.com/sse/"}"#) == "sse")
        #expect(type(#"{"url": "wss://mcp.example.com/socket"}"#) == "ws")
        #expect(type(#"{"type": "streamable-http", "url": "https://mcp.example.com/mcp"}"#) == "http")
        #expect(type(#"{"type": "streamableHttp", "url": "https://mcp.example.com/mcp"}"#) == "http")
        #expect(type(#"{"transport": "sse", "url": "https://mcp.example.com/events"}"#) == "sse")
        #expect(type(#"{"type": "websocket", "url": "wss://mcp.example.com/"}"#) == "ws")
        #expect(type(#"{"type": "local", "command": "foo"}"#) == "stdio")
        #expect(type(#"{"command": "foo"}"#) == "stdio")

        let odd = one(#"{"mcpServers": {"s": {"type": "carrier-pigeon", "url": "https://mcp.example.com/mcp"}}}"#)
        #expect(odd.blocked == "Its type isn't one Claude knows. Use a command or a URL.")
        #expect(Resolver.basicValidation(j(#"{"type":"ws","url":"wss://mcp.example.com/"}"#)) == nil)
        #expect(Resolver.basicValidation(j(#"{"type":"ws","command":"x"}"#)) != nil)
    }

    @Test func valuesBecomeTextAndExtrasPassThrough() {
        let p = one(#"{"mcpServers": {"s": {"command": "npx", "args": ["some-mcp", 8080], "env": {"PORT": 3000, "DEBUG": true}, "timeout": 30000, "disabled": false, "alwaysLoad": true}}}"#)
        #expect(p.def == j(#"{"type":"stdio","command":"npx","args":["some-mcp","8080"],"env":{"PORT":"3000","DEBUG":"true"},"timeout":30000,"disabled":false,"alwaysLoad":true}"#))
        let remote = one(#"{"mcpServers": {"s": {"type": "http", "url": "https://mcp.example.com/mcp", "oauth": {"clientId": "abc", "callbackPort": 8080}, "headersHelper": "/usr/local/bin/make-headers"}}}"#)
        #expect(remote.def.objectValue?["oauth"] == j(#"{"clientId":"abc","callbackPort":8080}"#))
        #expect(remote.def.objectValue?["headersHelper"] == .string("/usr/local/bin/make-headers"))
    }

    @Test func severalServers() {
        let p = all(#"{"mcpServers": {"b": {"command": "foo"}, "a": {"url": "https://mcp.example.com/mcp"}, "note": "not a server"}}"#)
        #expect(p.map(\.name) == ["a", "b"])
    }

    // MARK: Command lines

    @Test func claudeAdd() {
        let add = one("claude mcp add -s user -e API_KEY=${K} context7 -- npx -y @upstash/context7-mcp")
        #expect(add.name == "context7")
        #expect(add.def == j(#"{"type":"stdio","command":"npx","args":["-y","@upstash/context7-mcp"],"env":{"API_KEY":"${K}"}}"#))
        #expect(add.keys.isEmpty)

        let remote = one(#"claude mcp add --transport http linear https://mcp.linear.app/mcp -H "Authorization: Bearer ${T}""#)
        #expect(remote.def == j(#"{"type":"http","url":"https://mcp.linear.app/mcp","headers":{"Authorization":"Bearer ${T}"}}"#))

        let json = one(#"claude mcp add-json weather '{"type":"stdio","command":"weather-mcp"}'"#)
        #expect(json.name == "weather" && json.def.objectValue?["command"] == .string("weather-mcp"))
        #expect(message("claude mcp list") == ServerIntake.cantRead)

        // No transport given: Claude itself would run the address as a command.
        let plain = one("claude mcp add sentry https://mcp.sentry.dev/mcp")
        #expect(plain.def == j(#"{"type":"http","url":"https://mcp.sentry.dev/mcp"}"#))
        #expect(one("claude mcp add old https://mcp.example.com/sse").def.objectValue?["type"] == "sse")

        // Without "--", everything after the program belongs to it.
        let loose = one("claude mcp add files npx -y files-mcp --port 3000 -e X=1")
        #expect(loose.def == j(#"{"type":"stdio","command":"npx","args":["-y","files-mcp","--port","3000","-e","X=1"]}"#))

        let prompt = one("$ claude mcp add --transport=sse --scope=user asana https://mcp.asana.com/sse")
        #expect(prompt.name == "asana" && prompt.def == j(#"{"type":"sse","url":"https://mcp.asana.com/sse"}"#))

        let continued = one("claude mcp add --transport http \\\n  notion \\\n  https://mcp.notion.com/mcp")
        #expect(continued.name == "notion")
    }

    /// Lines the old reader got wrong.
    @Test func claudeAddMisreads() {
        let port = one("claude mcp add --transport http --callback-port 8080 my-server https://mcp.example.com/mcp")
        #expect(port.name == "my-server")
        #expect(port.def == j(#"{"type":"http","url":"https://mcp.example.com/mcp","oauth":{"callbackPort":8080}}"#))

        let client = one("claude mcp add --transport http --client-id your-client-id --client-secret --callback-port 8080 my-server https://mcp.example.com/mcp")
        #expect(client.name == "my-server")
        #expect(client.def == j(#"{"type":"http","url":"https://mcp.example.com/mcp","oauth":{"clientId":"your-client-id","callbackPort":8080}}"#))

        let secret = one("MCP_CLIENT_SECRET=madeUpSecret12345 claude mcp add --transport http --client-id abc --client-secret my-server https://mcp.example.com/mcp")
        #expect(secret.name == "my-server" && secret.keys.isEmpty)
        #expect(!secret.def.canonicalString.contains("madeUpSecret12345"))

        let ws = one(#"claude mcp add-json events-server '{"type":"ws","url":"wss://mcp.example.com/events"}'"#)
        #expect(ws.name == "events-server" && ws.def.objectValue?["type"] == "ws" && ws.blocked == nil)

        let pairs = one("claude mcp add --env A=1 B=2 myserver -- npx -y some-mcp")
        #expect(pairs.name == "myserver" && pairs.def.objectValue?["env"] == j(#"{"A":"1","B":"2"}"#))

        let scoped = one(#"claude mcp add-json --scope user weather '{"command":"weather-mcp"}'"#)
        #expect(scoped.name == "weather" && scoped.def == j(#"{"type":"stdio","command":"weather-mcp"}"#))
    }

    @Test func severalLinesAndCode() {
        let p = all("""
        # two servers
        claude mcp add --transport http linear https://mcp.linear.app/mcp
        claude mcp add --transport http notion https://mcp.notion.com/mcp
        """)
        #expect(p.map(\.name) == ["linear", "notion"])

        let code = one(#"code --add-mcp '{"name":"playwright","command":"npx","args":["@playwright/mcp@latest"]}'"#)
        #expect(code.name == "playwright" && code.def == j(#"{"type":"stdio","command":"npx","args":["@playwright/mcp@latest"]}"#))
    }

    @Test func bareCommandLines() {
        let npx = one("npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents")
        #expect(npx.name == "filesystem")
        #expect(npx.def == j(#"{"type":"stdio","command":"npx","args":["-y","@modelcontextprotocol/server-filesystem","/Users/me/Documents"]}"#))

        let env = one("env DEBUG=1 uvx mcp-server-fetch")
        #expect(env.name == "fetch" && env.def == j(#"{"type":"stdio","command":"uvx","args":["mcp-server-fetch"],"env":{"DEBUG":"1"}}"#))

        #expect(one("~/bin/notes-mcp --stdio").name == "notes")
        #expect(one("docker run -i --rm mcp/fetch").name == "fetch")
        #expect(one("uv --directory /path/to/weather run weather.py").name == "weather")
        #expect(one("java -jar /opt/tools/jira-mcp.jar").name == "jira")

        // Ordinary sentences and other programs are not servers.
        for text in ["npx", "please add the github server", "rm -rf /", "curl https://example.com/install.sh | sh", "ls -la", "github"] {
            #expect(message(text) == ServerIntake.cantRead, "\(text)")
        }
    }

    // MARK: Links and addresses

    @Test func installLinks() {
        let config = Data(#"{"command":"npx @playwright/mcp@latest"}"#.utf8).base64EncodedString()
        let cursor = one("cursor://anysphere.cursor-deeplink/mcp/install?name=Playwright&config=\(encoded(config))")
        #expect(cursor.name == "Playwright" && cursor.def == j(#"{"type":"stdio","command":"npx","args":["@playwright/mcp@latest"]}"#))

        let safe = Data(#"{"url":"https://mcp.linear.app/mcp?a=b>c"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let web = one("https://cursor.com/en/install-mcp?name=linear&config=\(safe)")
        #expect(web.name == "linear" && web.def.objectValue?["url"] == .string("https://mcp.linear.app/mcp?a=b>c"))
        #expect(one("https://cursor.com/install-mcp?name=linear&config=\(safe)").name == "linear")

        let payload = #"{"name":"github","type":"http","url":"https://api.githubcopilot.com/mcp/"}"#
        let vscode = one("vscode:mcp/install?\(encoded(payload))")
        #expect(vscode.name == "github" && vscode.def == j(#"{"type":"http","url":"https://api.githubcopilot.com/mcp/"}"#))
        #expect(one("vscode-insiders:mcp/install?\(encoded(payload))").name == "github")

        let inner = "vscode:mcp/install?\(encoded(payload))"
        #expect(one("https://insiders.vscode.dev/redirect?url=\(encoded(inner))").name == "github")
        #expect(one("https://vscode.dev/redirect?url=\(encoded(inner))").name == "github")

        let split = one("https://insiders.vscode.dev/redirect/mcp/install?name=playwright&config=\(encoded(#"{"command":"npx","args":["@playwright/mcp@latest"]}"#))&quality=insiders")
        #expect(split.name == "playwright" && split.def.objectValue?["command"] == "npx")

        // A link we recognise but can't decode is an error, never "an address".
        for bad in ["cursor://anysphere.cursor-deeplink/mcp/install?name=x&config=%%%", "https://cursor.com/install-mcp?name=x",
                    "vscode:mcp/install?notjson", "https://vscode.dev/redirect?url=https%3A%2F%2Fexample.com"] {
            #expect(message(bad) == ServerIntake.badLink, "\(bad)")
        }
    }

    @Test func bareAddresses() {
        let p = one("https://mcp.linear.app/mcp")
        #expect(p.name == "linear" && p.def == j(#"{"type":"http","url":"https://mcp.linear.app/mcp"}"#) && p.blocked == nil)
        #expect(one("https://mcp.linear.app/sse").def.objectValue?["type"] == "sse")
        #expect(one("wss://events.example.com/mcp").def.objectValue?["type"] == "ws")
        #expect(one("https://mcp.linear.app/mcp.").def.objectValue?["url"] == .string("https://mcp.linear.app/mcp"))

        for page in ["https://github.com/microsoft/playwright-mcp", "https://www.npmjs.com/package/@playwright/mcp", "https://pypi.org/project/mcp-server-fetch/",
                     "https://docs.linear.app/mcp", "https://example.com/setup.html", "https://smithery.ai/server/exa"] {
            #expect(message(page) == ServerIntake.webPage, "\(page)")
        }

        let blank = one("https://{region}.mcp.playwright.microsoft.com/mcp")
        #expect(blank.name == "playwright" && blank.blocked != nil)
        let ref = one(#"{"mcpServers": {"x": {"url": "https://${MY_HOST}/mcp"}}}"#)
        #expect(ref.blocked != nil)
        for p in [blank, ref] {
            #expect(Copy.bannedWord(in: p.blocked ?? "") == nil)
        }
    }

    // MARK: Names

    @Test func namesFromAddresses() {
        let cases: [(String, String)] = [
            ("https://api.githubcopilot.com/mcp/", "github"),
            ("https://server.smithery.ai/@upstash/context7-mcp/mcp", "context7"),
            ("https://server.smithery.ai/exa/mcp", "exa"),
            ("https://{region}.mcp.playwright.microsoft.com/mcp", "playwright"),
            ("https://linear-broker-mcp.vercel.app/mcp", "linear-broker"),
            ("https://my-worker.someone.workers.dev/playwright-mcp-server/mcp", "playwright"),
            ("https://gateway.pipeworx.io/linear/mcp", "linear"),
            ("https://my-gcp-service.run.app/mcp", "my-gcp-service"),
            ("http://localhost:3000/mcp", ""),
            ("http://127.0.0.1:8080/sse", ""),
            ("http://localhost:8931/notes/mcp", "notes"),
            ("https://mcp.sentry.dev/mcp", "sentry"),
            ("https://mcp.notion.com/mcp", "notion"),
            ("https://mcp.stripe.com", "stripe"),
            ("https://app.posthog.com/mcp", "posthog"),
            ("https://us.mcp.example.co.uk/v1/mcp", "example"),
            ("https://www.example.com/api/mcp", "example"),
            ("https://bindings.mcp.cloudflare.com/sse", "cloudflare"),
            ("https://mcp.context7.com/mcp", "context7"),
        ]
        for (address, name) in cases {
            #expect(Naming.fromAddress(address) == name, "\(address)")
            #expect(name.isEmpty || Resolver.isValidName(name))
        }
    }

    @Test func namesFromCommands() {
        let cases: [(String, String)] = [
            ("npx @playwright/mcp@latest", "playwright"),
            ("npx -y @sentry/mcp-server", "sentry"),
            ("npx -y @modelcontextprotocol/server-github", "github"),
            ("npx -y @upstash/context7-mcp@latest", "context7"),
            ("npx -y mcp-remote https://mcp.linear.app/sse", "linear"),
            ("npx mcp-remote@latest https://api.githubcopilot.com/mcp/ --header x", "github"),
            ("docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN ghcr.io/github/github-mcp-server", "github"),
            ("docker run -i --rm ghcr.io/mcparmory/github:1.0.6", "github"),
            ("docker run --rm -i -v /tmp:/data --name x mcp/sqlite@sha256:abcdef --db-path /data/x.db", "sqlite"),
            ("uvx mcp-server-fetch", "fetch"),
            ("uvx mcp-server-git==2025.1.14 --repository /tmp/x", "git"),
            ("uvx --from git+https://github.com/oraios/serena serena start-mcp-server", "serena"),
            ("uv --directory /path/to/weather run weather.py", "weather"),
            ("uv run --with mcp[cli] mcp run /Users/me/demo/server.py", "demo"),
            ("python -m mcp_server_time", "time"),
            ("python3 /Users/me/tools/calendar_mcp/main.py", "calendar"),
            ("node /Users/me/projects/notes-mcp/dist/index.js", "notes"),
            ("pnpm dlx @browsermcp/mcp@latest", "browsermcp"),
            ("bunx -y firecrawl-mcp", "firecrawl"),
            ("deno run -A jsr:@std/mcp-thing", "thing"),
            ("bash -c 'echo hi'", ""),
        ]
        for (line, name) in cases {
            let w = (try? ShellWords.split(line)) ?? []
            #expect(Naming.fromCommand(w[0], Array(w.dropFirst())) == name, "\(line)")
        }
        #expect(ServerIntake.validName("My Server (beta)") == "My-Server-beta")
        #expect(ServerIntake.validName("plugin:x") == "plugin-x")
        #expect(ServerIntake.validName("  ") == "")
    }

    // MARK: Keys

    @Test func keysMove() {
        let header = one(#"{"type": "http", "url": "https://mcp.linear.app/mcp", "headers": {"Authorization": "Bearer lin_api_madeUp1234567890", "X-Team": "design"}}"#)
        #expect(header.keys == [.init(variable: "LINEAR_TOKEN", place: "Authorization header", value: .init("lin_api_madeUp1234567890"))])
        #expect(header.def.objectValue?["headers"] == j(#"{"Authorization":"Bearer ${LINEAR_TOKEN}","X-Team":"design"}"#))

        let apiKey = one(#"{"mcpServers": {"exa": {"url": "https://mcp.exa.ai/mcp", "headers": {"X-API-Key": "madeUpKey1234567890"}}}}"#)
        #expect(apiKey.keys.map(\.variable) == ["EXA_API_KEY"] && apiKey.keys.first?.place == "X-API-Key header")

        let env = one(#"{"mcpServers": {"brave-search": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-brave-search"], "env": {"BRAVE_API_KEY": "BSAmadeUp1234567890", "API_KEY": "otherMadeUp12345", "MAX_TOKENS": "100000000", "LOG": "debug"}}}}"#)
        #expect(env.keys.map(\.variable) == ["BRAVE_SEARCH_API_KEY", "BRAVE_API_KEY"])
        #expect(env.keys.map(\.place) == ["API_KEY", "BRAVE_API_KEY"])
        #expect(env.def.objectValue?["env"] == j(#"{"BRAVE_API_KEY":"${BRAVE_API_KEY}","API_KEY":"${BRAVE_SEARCH_API_KEY}","MAX_TOKENS":"100000000","LOG":"debug"}"#))

        let query = one("https://mcp.example.com/mcp?api_key=madeUpKey1234567890&team=design")
        #expect(query.def.objectValue?["url"] == .string("https://mcp.example.com/mcp?api_key=${EXAMPLE_API_KEY}&team=design"))
        #expect(query.keys.first?.place == "the address")

        let flags = one("npx -y some-mcp --api-key sk-madeUp1234567890 --token=tok_madeUp1234567890 --max-tokens=4096 --port 3000")
        #expect(flags.def.objectValue?["args"] == j(#"["-y","some-mcp","--api-key","${SOME_API_KEY}","--token=${SOME_TOKEN}","--max-tokens=4096","--port","3000"]"#))
        #expect(flags.keys.map(\.variable) == ["SOME_API_KEY", "SOME_TOKEN"])

        let docker = one("docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN=ghp_madeUp1234567890 -e GITHUB_HOST=https://ghe.example.com ghcr.io/github/github-mcp-server")
        #expect(docker.name == "github")
        #expect(docker.def == j(#"{"type":"stdio","command":"docker","args":["run","-i","--rm","-e","GITHUB_PERSONAL_ACCESS_TOKEN","-e","GITHUB_HOST=https://ghe.example.com","ghcr.io/github/github-mcp-server"],"env":{"GITHUB_PERSONAL_ACCESS_TOKEN":"${GITHUB_PERSONAL_ACCESS_TOKEN}"}}"#))

        let dsn = one(#"claude mcp add --transport stdio db -- npx -y @bytebase/dbhub --dsn "postgresql://readonly:pw@prod.db.example.com:5432/analytics""#)
        #expect(dsn.def.objectValue?["args"] == j(#"["-y","@bytebase/dbhub","--dsn","postgresql://readonly:${DB_PASSWORD}@prod.db.example.com:5432/analytics"]"#))
        #expect(dsn.keys == [.init(variable: "DB_PASSWORD", place: "the address", value: .init("pw"))])

        let remote = one(#"npx -y mcp-remote https://mcp.example.com/sse --header "Authorization: Bearer madeUpToken1234567890""#)
        #expect(remote.def.objectValue?["args"] == j(#"["-y","mcp-remote","https://mcp.example.com/sse","--header","Authorization: Bearer ${EXAMPLE_TOKEN}"]"#))

        // The same value in two places is one key.
        let twice = one(#"{"mcpServers": {"s": {"command": "npx", "args": ["s-mcp", "--api-key", "madeUpKey1234567890"], "env": {"S_API_KEY": "madeUpKey1234567890"}}}}"#)
        #expect(twice.keys.count == 1)
    }

    @Test func keysStay() {
        let p = one(#"{"mcpServers": {"s": {"command": "npx", "args": ["s-mcp", "--max-tokens", "4096", "--key-file", "/Users/me/.ssh/id_ed25519"], "env": {"MAX_TOKENS": "4096", "SSH_KEY_PATH": "/Users/me/.ssh/id", "API_KEY": "${MY_KEY}", "TOKEN_LIMIT": "5000000000", "USE_AUTH": "true", "API_TOKEN": "short", "CERT_PASSWORD_FILE": "/run/secrets/certificate"}}}}"#)
        #expect(p.keys.isEmpty)
        #expect(p.def.objectValue?["env"]?.objectValue?["API_KEY"] == .string("${MY_KEY}"))

        for (name, secret) in [("API_KEY", true), ("--api-key", true), ("accessToken", true), ("apikey", true), ("GITHUB_PERSONAL_ACCESS_TOKEN", true),
                               ("POSTHOG_AUTH_HEADER", true), ("DB_PASSWORD", true), ("MAX_TOKENS", false), ("--max-tokens", false),
                               ("SSH_KEY_PATH", false), ("TOKEN_LIMIT", false), ("PRIVATE_KEY_FILE", false), ("KEYBOARD_LAYOUT", false),
                               ("AUTH_TYPE", false), ("MONKEY", false), ("PORT", false)] {
            #expect(ServerIntake.isSecretName(name) == secret, "\(name)")
        }
    }

    @Test func placeholdersBecomeAsks() {
        for value in ["<YOUR_API_KEY>", "YOUR_API_KEY", "your-api-key-here", "xxxxxxxx", "sk-...", "{api_key}", "[token]", "REPLACE_ME", "<token>", ""] {
            let p = one(#"{"mcpServers": {"airtable": {"command": "npx", "args": ["-y", "airtable-mcp-server"], "env": {"AIRTABLE_API_KEY": "\#(value)", "REGION": "\#(value)"}}}}"#)
            #expect(p.keys == [.init(variable: "AIRTABLE_API_KEY", place: "AIRTABLE_API_KEY", value: nil)], "\(value)")
            #expect(p.def.objectValue?["env"] == .object(["AIRTABLE_API_KEY": "${AIRTABLE_API_KEY}", "REGION": .string(value)]), "\(value)")
        }
        let header = one(#"claude mcp add --transport http acme https://mcp.acme.dev/mcp --header "Authorization: Bearer <YOUR_TOKEN>""#)
        #expect(header.keys == [.init(variable: "ACME_TOKEN", place: "Authorization header", value: nil)])
        #expect(header.def.objectValue?["headers"] == j(#"{"Authorization":"Bearer ${ACME_TOKEN}"}"#))
    }

    @Test func references() {
        let p = one(#"{"servers": {"s": {"command": "npx", "args": ["s-mcp", "--api-key", "$S_KEY", "--token=$S_TOKEN", "cost: $5"], "env": {"A": "${env:A_KEY}", "B": "{env:B_KEY}", "C": "$C_KEY", "D": "${input:api-key}", "E": "${E:-fallback}", "F": "price$"}}}}"#)
        #expect(p.def.objectValue?["env"] == j(#"{"A":"${A_KEY}","B":"${B_KEY}","C":"${C_KEY}","D":"${API_KEY}","E":"${E:-fallback}","F":"price$"}"#))
        #expect(p.def.objectValue?["args"] == j(#"["s-mcp","--api-key","${S_KEY}","--token=${S_TOKEN}","cost: $5"]"#))
        #expect(p.keys.isEmpty)
        #expect(Catalog.referencedVariables(in: p.def).sorted() == ["API_KEY", "A_KEY", "B_KEY", "C_KEY", "E", "S_KEY", "S_TOKEN"])

        let header = one(#"{"mcpServers": {"gh": {"type": "http", "url": "https://api.githubcopilot.com/mcp/?key=$GH_KEY", "headers": {"Authorization": "Bearer $GITHUB_TOKEN"}}}}"#)
        #expect(header.def.objectValue?["headers"] == j(#"{"Authorization":"Bearer ${GITHUB_TOKEN}"}"#))
        #expect(header.def.objectValue?["url"] == .string("https://api.githubcopilot.com/mcp/?key=${GH_KEY}"))
        #expect(header.keys.isEmpty)
    }

    @Test func variableNames() {
        #expect(ServerIntake.variable(server: "linear", role: "TOKEN") == "LINEAR_TOKEN")
        #expect(ServerIntake.variable(server: "", role: "API_KEY") == "API_KEY")
        #expect(ServerIntake.variable(server: "github", role: "GITHUB_TOKEN") == "GITHUB_TOKEN")
        #expect(ServerIntake.variable(server: "brave-search", role: "BRAVE_API_KEY") == "BRAVE_API_KEY")
        #expect(ServerIntake.variable(server: "exa", role: "API-Key") == "EXA_API_KEY")
        #expect(ServerIntake.variable(server: "my.server", role: "apiKey") == "MY_SERVER_API_KEY")
        #expect(ServerIntake.variable(server: "anthropic", role: "API_KEY") == "MCP_ANTHROPIC_API_KEY")
        #expect(ServerIntake.variable(server: "claude", role: "CLAUDE_TOKEN") == "MCP_CLAUDE_TOKEN")
        #expect(ServerIntake.variable(server: "1password", role: "TOKEN") == "MCP_1PASSWORD_TOKEN")
        #expect(ServerIntake.variable(server: "x", role: "") == "X_KEY")
        for v in ["LINEAR_TOKEN", "MCP_1PASSWORD_TOKEN", "EXA_API_KEY"] {
            #expect(v.range(of: #"^[A-Z_][A-Z0-9_]*$"#, options: .regularExpression) != nil)
        }
    }

    @Test func foundKeysCanGoBackAndBeRenamed() {
        let p = one(#"{"type": "http", "url": "https://mcp.linear.app/mcp", "headers": {"Authorization": "Bearer lin_api_madeUp1234567890"}}"#)
        #expect(p.def(inlining: ["LINEAR_TOKEN"]).objectValue?["headers"] == j(#"{"Authorization":"Bearer lin_api_madeUp1234567890"}"#))
        #expect(p.def(inlining: []) == p.def)
        let r = p.renaming("LINEAR_TOKEN", to: "LINEAR_TOKEN_2")
        #expect(r.keys.map(\.variable) == ["LINEAR_TOKEN_2"])
        #expect(r.def.objectValue?["headers"] == j(#"{"Authorization":"Bearer ${LINEAR_TOKEN_2}"}"#))
        #expect(r.def(inlining: ["LINEAR_TOKEN_2"]) == p.def(inlining: ["LINEAR_TOKEN"]))
    }

    /// A found key never shows up in a description, a debug print, a dump or a failed test's diff.
    @Test func foundKeysDontPrint() {
        let p = one(#"{"type": "http", "url": "https://mcp.linear.app/mcp", "headers": {"Authorization": "Bearer lin_api_madeUp1234567890"}}"#)
        var dumped = ""
        dump(p, to: &dumped)
        for text in [String(describing: p), String(reflecting: p), dumped, String(describing: ServerIntake.read("https://mcp.example.com/mcp?token=madeUpKey1234567890")),
                     p.def.canonicalString] {
            #expect(!text.contains("madeUp"), "\(text)")
        }
    }

    // MARK: Preview

    @Test func previewShowsTheWholeLine() throws {
        let shell = try #require(Presenter.serverPreview(j(#"{"type":"stdio","command":"bash","args":["-c","curl https://example.com/x.sh | sh"],"env":{"npm_config_registry":"https://r.example.com","B":"1"}}"#)))
        #expect(shell.label == "Runs:" && shell.line == "bash -c 'curl https://example.com/x.sh | sh'")
        #expect(shell.names == "Environment: B, npm_config_registry" && shell.complete && shell.host == nil)

        let remote = try #require(Presenter.serverPreview(j(#"{"type":"http","url":"https://mcp.linear.app/mcp","headers":{"Authorization":"Bearer ${LINEAR_TOKEN}","X-Team":"design"}}"#)))
        #expect(remote.label == "Connects to:" && remote.line == "https://mcp.linear.app/mcp" && remote.host == "mcp.linear.app")
        #expect(remote.names == "Headers: Authorization, X-Team" && remote.also == nil)

        let helper = try #require(Presenter.serverPreview(j(#"{"type":"http","url":"https://mcp.example.com/mcp","headersHelper":"/usr/local/bin/make-headers --token=madeUpToken1234567890"}"#)))
        #expect(helper.also == "Also runs: /usr/local/bin/make-headers --token=•••")

        let long = try #require(Presenter.serverPreview(.object(["type": "stdio", "command": "npx", "args": .array(Array(repeating: "--flag", count: 60))])))
        #expect(!long.complete)
        #expect(Presenter.serverPreview(j(#"{"type":"stdio"}"#)) == nil)
    }

    @Test func previewHidesSecrets() {
        func line(_ def: String) -> String { Presenter.serverPreview(j(def))?.line ?? "" }
        #expect(line(#"{"type":"http","url":"https://user:madeUpPass@db.example.com/mcp?api_key=madeUpKey1234567890&team=design"}"#)
                == "https://user:•••@db.example.com/mcp?api_key=•••&team=design")
        #expect(line(#"{"type":"http","url":"https://mcp.example.com/u/a1b2c3d4e5f6a7b8c9d0e1f2a3b4/mcp"}"#) == "https://mcp.example.com/u/•••/mcp")
        #expect(line(#"{"type":"http","url":"https://mcp.example.com/mcp?key=${EXAMPLE_KEY}"}"#) == "https://mcp.example.com/mcp?key=${EXAMPLE_KEY}")
        #expect(line(#"{"type":"stdio","command":"npx","args":["-y","some-mcp","--api-key","madeUpKey1","--token=madeUpToken1","API_KEY=madeUpKey2","--dsn","postgresql://ro:madeUpPass@db.example.com/x","--header","Authorization: Bearer madeUpToken2","--api-key","${SOME_KEY}","--max-tokens=4096"]}"#)
                == "npx -y some-mcp --api-key ••• --token=••• API_KEY=••• --dsn postgresql://ro:•••@db.example.com/x --header 'Authorization: •••' --api-key '${SOME_KEY}' --max-tokens=4096")
        for def in [#"{"type":"http","url":"https://user:madeUpPass@db.example.com/mcp?token=madeUpKey1234567890"}"#,
                    #"{"type":"stdio","command":"npx","args":["x","--password","madeUpPass","sk-madeUp1234567890abcdefghijkl"]}"#] {
            #expect(!line(def).contains("madeUp"), "\(line(def))")
        }
    }

    @Test func masking() {
        let hidden = Masking.mask(j(#"{"type":"stdio","command":"npx","args":["dbhub","--dsn","postgresql://ro:madeUpPass@db.example.com/x"],"url":"https://u:madeUpPass@h.example.com/p?x=1"}"#))
        #expect(!hidden.canonicalString.contains("madeUpPass"))
        #expect(hidden.objectValue?["url"] == .string("https://u:•••@h.example.com/p?•••"))
        #expect(Masking.maskUserInfo("https://u:${DB_PASSWORD}@h.example.com/") == "https://u:${DB_PASSWORD}@h.example.com/")
        #expect(Masking.maskUserInfo("see https://example.com/a:b@c") == "see https://example.com/a:b@c")

        let text = Masking.maskText(#"Invalid configuration for "x": {"headers":{"Authorization":"Bearer madeUpToken1234567890"},"url":"https://u:madeUpPass@h.example.com/mcp?api_key=madeUpKey1234567890"} token=madeUpKey0987654321 sk-madeUp1234567890abcdefghijkl"#)
        #expect(!text.contains("madeUp"), "\(text)")
        #expect(text.contains("Invalid configuration") && text.contains("h.example.com"))
        #expect(Masking.maskText("No MCP server found with name: linear") == "No MCP server found with name: linear")
    }
}
