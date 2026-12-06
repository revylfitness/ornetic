# Third-party notices

Ornetic is released under the [MIT License](LICENSE). Claude Code, Codex, and the plugins and MCP servers that you choose to install are independent projects. They are not bundled with Ornetic.

The optional native Local API uses [SwiftNIO](https://github.com/apple/swift-nio), [AsyncHTTPClient](https://github.com/swift-server/async-http-client), [Yams](https://github.com/jpsim/Yams), [Zstandard](https://github.com/facebook/zstd), and macOS zlib. [Package.resolved](Package.resolved) lists every direct and transitive Swift package with its source and exact revision. The app includes the license and notice files from each resolved dependency in `Contents/Resources/Licenses/`.

The [bcrypt and Blowfish sources](Sources/CVaporBcrypt) originate in OpenBSD and are used via Vapor. The original copyright notices, permissions and conditions stay with these sources and are reproduced in the app. Additional license texts are in [docs/local-api](docs/local-api/). EasyCLIProxyAPI, CLIProxyAPI and T3 Code are reference implementations for optional compatibility tests; their executables do not ship with Ornetic.
