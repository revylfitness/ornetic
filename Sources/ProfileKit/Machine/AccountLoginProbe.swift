import Darwin
import Foundation

/// What Ornetic can find out about one account's login without ever reading it.
///
/// It answers for a Log In press, and again just before a CLI starts: which account the press means, whether
/// that target may be used, whether a login is there, and whether the account's settings change how it logs in.
/// One more answer is about the tool, not the account: which program file would be started.
///
/// It only asks whether an entry exists. It never opens a login file, never asks the Keychain for secret data
/// and never runs a CLI. An answer that isn't exact is "can't tell", never "not there".
///
/// Everything it reads on the machine comes through `Dependencies`, so tests run it on temporary folders.
/// Call it off the main thread: it waits for the stores, and it hashes a program file.
public enum AccountLoginProbe {
    // MARK: What it reads through

    /// Every way the probe reaches the machine. The app uses `live`; tests hand in their own.
    public struct Dependencies: Sendable {
        /// Ornetic's list of accounts, read exactly. A read that fails throws: it is never an empty list.
        public var registry: @Sendable () throws -> Registry
        /// The three-valued Keychain lookup, by service and account.
        public var keychain: @Sendable (_ service: String, _ account: String?) -> KeychainProbe.Lookup
        /// The user a login file and a settings file must belong to.
        public var owner: uid_t
        /// Each tool's default account folder.
        public var defaultFolders: [Identity.Tool: URL]
        /// Ornetic's own data folder.
        public var dataFolder: URL
        /// Policy locations outside the account folder. One that exists makes that tool's settings special.
        public var policy: [Identity.Tool: [URL]]
        /// Where a tool's CLI was found, or nil.
        public var cli: @Sendable (Identity.Tool) -> URL?
        /// SHA-256 of a whole file as hex, or nil.
        public var hash: @Sendable (URL) -> String?
        /// The hashes already worked out.
        public var hashes: HashCache
        /// How long the stores and the settings may take to answer, in seconds.
        public var limit: TimeInterval

        public init(registry: @escaping @Sendable () throws -> Registry,
                    keychain: @escaping @Sendable (_ service: String, _ account: String?) -> KeychainProbe.Lookup,
                    owner: uid_t, defaultFolders: [Identity.Tool: URL], dataFolder: URL,
                    policy: [Identity.Tool: [URL]] = [:], cli: @escaping @Sendable (Identity.Tool) -> URL? = { _ in nil },
                    hash: @escaping @Sendable (URL) -> String? = { Hashing.fileSHA256($0) },
                    hashes: HashCache = HashCache(), limit: TimeInterval = 5) {
            self.registry = registry
            self.keychain = keychain
            self.owner = owner
            self.defaultFolders = defaultFolders
            self.dataFolder = dataFolder
            self.policy = policy
            self.cli = cli
            self.hash = hash
            self.hashes = hashes
            self.limit = limit
        }

        /// Each tool's default folder for `env`, shared by the live probe and login-reference capture.
        public static func defaultFolders(for env: PDEnvironment) -> [Identity.Tool: URL] {
            [.claude: env.defaultFolder, .codex: env.defaultCodexHome, .grok: env.defaultGrokHome,
             .antigravity: env.defaultAntigravityHome]
        }

        /// The real machine, as `env` describes it.
        public static func live(_ env: PDEnvironment) -> Dependencies {
            Dependencies(
                registry: { try Registry.loadStrict(env) },
                keychain: { KeychainProbe.lookup(service: $0, account: $1) },
                owner: getuid(),
                defaultFolders: defaultFolders(for: env),
                dataFolder: env.appSupport,
                policy: policyLocations(env),
                cli: { tool in
                    switch tool {
                    case .claude: env.claudePath
                    case .codex: env.codexCommand
                    case .grok: env.grokCommand
                    case .antigravity: nil
                    }
                },
                hashes: .shared)
        }

        /// The policy locations outside an account folder. For Codex and Grok Build these are the system and policy
        /// layers their loaders read on a Mac; the ones inside the folder are looked for with the settings.
        ///
        /// For Claude Code the last one is the folder of Anthropic profiles in your home folder. It is one
        /// folder for the whole Mac, whichever account folder Claude Code is started with, so a login kept
        /// there belongs to no single account: while it exists, an account without a login of its own reads
        /// "special settings" and not "no login".
        public static func policyLocations(_ env: PDEnvironment) -> [Identity.Tool: [URL]] {
            let managed = URL(fileURLWithPath: "/Library/Managed Preferences")
            let mine = managed.appendingPathComponent(NSUserName())
            let system = env.codexSystemConfig.deletingLastPathComponent()
            let grokSystem = env.grokSystemConfig.deletingLastPathComponent()
            return [
                .claude: [
                    managed.appendingPathComponent("com.anthropic.claudecode.plist"),
                    mine.appendingPathComponent("com.anthropic.claudecode.plist"),
                    URL(fileURLWithPath: "/Library/Application Support/ClaudeCode"),
                    env.home.appendingPathComponent(".config/anthropic"),
                ],
                .codex: [
                    env.codexSystemConfig,
                    system.appendingPathComponent("requirements.toml"),
                    system.appendingPathComponent("managed_config.toml"),
                    managed.appendingPathComponent("com.openai.codex.plist"),
                    mine.appendingPathComponent("com.openai.codex.plist"),
                ],
                .grok: [
                    env.grokSystemConfig,
                    grokSystem.appendingPathComponent("requirements.toml"),
                    grokSystem.appendingPathComponent("managed_config.toml"),
                    managed.appendingPathComponent("ai.x.grok.plist"),
                    mine.appendingPathComponent("ai.x.grok.plist"),
                ],
            ]
        }
    }

    // MARK: Which account

    /// Why a target can't be used for a login.
    public enum Unusable: String, Error, Hashable, Sendable, CaseIterable {
        /// Ornetic's list of accounts couldn't be read exactly.
        case registryUnreadable
        /// More than one account carries the slug.
        case slugNotUnique
        /// The folder's path can't be resolved, or the folder can't be opened.
        case pathFails
        /// The path leads to something that isn't a folder.
        case notADirectory
        /// A non-default account is recorded under a path that isn't its real one.
        case recordedPathDiffers
        /// The folder is Ornetic's data folder, holds it, or is the same folder under another name.
        case dataFolder
        /// Another account resolves to the same folder, or can't be shown not to.
        case sharedFolder
        /// Another account's login would go under the same Keychain name.
        case sharedStoreName
    }

    /// Why no reference could be captured.
    public enum Refusal: Error, Hashable, Sendable {
        /// No account carries the slug.
        case gone
        case unusable(Unusable)
    }

    /// How a reference compares with the account as it is now.
    public enum Target: Hashable, Sendable {
        /// Every field is the same, and the target passed the check.
        case same
        /// A field differs, or the account is gone.
        case changed
        case unusable(Unusable)
    }

    /// The reference for the account that carries a slug now. This only resolves the account: `check` says
    /// whether the target may be used.
    public static func capture(slug: String, _ deps: Dependencies) throws(Refusal) -> AccountRef {
        guard let registry = try? deps.registry() else { throw .unusable(.registryUnreadable) }
        let found = registry.entries.filter { $0.slug == slug }
        guard let entry = found.first else { throw .gone }
        guard found.count == 1 else { throw .unusable(.slugNotUnique) }
        switch resolve(entry, deps) {
        case .success(let ref): return ref
        case .failure(let why): throw .unusable(why)
        }
    }

    /// Resolves the account again and compares every field of the reference a press carries, then runs the
    /// target check. No store is read here.
    public static func check(_ ref: AccountRef, _ deps: Dependencies) -> Target {
        guard let registry = try? deps.registry() else { return .unusable(.registryUnreadable) }
        let found = registry.entries.indices.filter { registry.entries[$0].slug == ref.slug }
        guard let index = found.first else { return .changed }
        guard found.count == 1 else { return .unusable(.slugNotUnique) }
        let entry = registry.entries[index]
        // What the list alone says comes first, so a slug that now means another folder reads as changed even
        // when that folder is broken.
        guard entry.tool == ref.tool, (entry.path == nil) == ref.isDefault else { return .changed }
        if let path = recorded(entry, deps), path != ref.recordedPath { return .changed }
        let now: AccountRef
        switch resolve(entry, deps) {
        case .success(let fresh): now = fresh
        case .failure(let why): return .unusable(why)
        }
        guard now == ref else { return .changed }
        if let why = unusable(now, at: index, in: registry, deps) { return .unusable(why) }
        return .same
    }

    /// The folder an entry is recorded under: its own path, or its tool's default folder.
    static func recorded(_ entry: Registry.Entry, _ deps: Dependencies) -> String? {
        entry.path ?? deps.defaultFolders[entry.tool]?.path
    }

    /// Reads one entry's folder: its strict real path, then its device and inode numbers through the folder
    /// opened as a directory.
    static func resolve(_ entry: Registry.Entry, _ deps: Dependencies) -> Result<AccountRef, Unusable> {
        guard let path = recorded(entry, deps), case .path(let real) = strictPath(path) else {
            return .failure(.pathFails)
        }
        let opened = openDirectory(real)
        guard opened.fd >= 0 else { return .failure(opened.error == ENOTDIR ? .notADirectory : .pathFails) }
        defer { close(opened.fd) }
        var st = stat()
        guard fstat(opened.fd, &st) == 0 else { return .failure(.pathFails) }
        guard kind(st) == S_IFDIR else { return .failure(.notADirectory) }
        return .success(AccountRef(slug: entry.slug, tool: entry.tool, isDefault: entry.path == nil,
                                   recordedPath: path, realPath: real, folder: identity(st)))
    }

    /// The target check, for an account just resolved. Nil when the target may be used.
    ///
    /// Every entry in the list counts as an account, hidden ones too. Another account whose folder is exactly
    /// missing can't be this folder; one that can't be read exactly might be, so it makes the target unusable.
    static func unusable(_ ref: AccountRef, at index: Int, in registry: Registry, _ deps: Dependencies) -> Unusable? {
        if !ref.isDefault, ref.recordedPath != ref.realPath { return .recordedPathDiffers }
        if holdsDataFolder(realPath: ref.realPath, folder: ref.folder, dataFolder: deps.dataFolder) { return .dataFolder }
        let names = storeNames(tool: ref.tool, isDefault: ref.isDefault, recordedPath: ref.recordedPath,
                               realPath: ref.realPath)
        for (i, other) in registry.entries.enumerated() where i != index {
            guard let path = recorded(other, deps) else { return .sharedFolder }
            var theirReal: String?
            switch strictPath(path) {
            case .missing: break
            case .failed: return .sharedFolder
            case .path(let real):
                if real == ref.realPath { return .sharedFolder }
                switch seen(real, follow: true) {
                case .missing: break
                case .failed: return .sharedFolder
                case .found(let st): if identity(st) == ref.folder { return .sharedFolder }
                }
                theirReal = real
            }
            guard other.tool == ref.tool else { continue }
            let theirs = storeNames(tool: other.tool, isDefault: other.path == nil, recordedPath: path, realPath: theirReal)
            if !names.isDisjoint(with: theirs) { return .sharedStoreName }
        }
        return nil
    }

    /// Whether a folder is Ornetic's data folder, holds it, or is the same folder under another name.
    ///
    /// The data folder may not exist yet, so its deepest existing part is resolved and the missing names are
    /// added back. Then every folder from there up to the root is compared, by path and by device and inode.
    /// Anything that can't be read exactly counts as yes.
    static func holdsDataFolder(realPath: String, folder: DirIdentity, dataFolder: URL) -> Bool {
        var path = dataFolder.standardizedFileURL.path
        var missing: [String] = []
        var base: String?
        while base == nil {
            switch strictPath(path) {
            case .path(let real): base = real
            case .failed: return true
            case .missing:
                guard path != "/", !path.isEmpty else { return true }
                missing.insert((path as NSString).lastPathComponent, at: 0)
                path = (path as NSString).deletingLastPathComponent
            }
        }
        var at = missing.reduce(base ?? "/") { ($0 as NSString).appendingPathComponent($1) }
        while true {
            if at == realPath { return true }
            switch seen(at, follow: true) {
            case .missing: break
            case .failed: return true
            case .found(let st): if identity(st) == folder { return true }
            }
            if at == "/" { return false }
            at = (at as NSString).deletingLastPathComponent
        }
    }

    // MARK: Store names

    /// The Keychain name a login goes under.
    public struct StoreName: Hashable, Sendable {
        public var service: String
        public var account: String?

        public init(service: String, account: String?) {
            self.service = service
            self.account = account
        }
    }

    /// The Keychain name an account's login goes under, or nil for a tool that keeps none Ornetic asks about.
    /// Claude Code names it after the folder path it is started with; Codex after the folder's strict real path.
    public static func storeName(_ ref: AccountRef) -> StoreName? {
        storeName(tool: ref.tool, isDefault: ref.isDefault, startPath: startPath(ref.recordedPath), realPath: ref.realPath)
    }

    /// The folder path Ornetic starts a CLI with: the recorded path in its standard form, as `Identity.dir`
    /// has it. That form drops a leading `/private` while the folder exists.
    static func startPath(_ recordedPath: String) -> String {
        URL(fileURLWithPath: recordedPath).standardizedFileURL.path
    }

    static func storeName(tool: Identity.Tool, isDefault: Bool, startPath: String, realPath: String) -> StoreName? {
        switch tool {
        case .claude:
            let base = claudeBases[0]
            if isDefault { return StoreName(service: base, account: nil) }
            return StoreName(service: base + "-" + String(Hashing.sha256Hex(startPath).prefix(8)), account: nil)
        case .codex:
            return StoreName(service: "Codex Auth", account: "cli|" + String(Hashing.sha256Hex(realPath).prefix(16)))
        case .grok, .antigravity:
            return nil
        }
    }

    /// Every Keychain name an account's login could go under: the one it has now, and the ones another
    /// spelling of the same folder path would give. `/private/var/x` and `/var/x` are one folder, and which
    /// of the two the standard form picks depends on whether the folder exists. `realPath` is nil for a
    /// folder that is missing.
    ///
    /// For Claude Code each spelling also counts in its composed and its decomposed Unicode form, because
    /// those are forms the Keychain is asked under (`askedNames`): two accounts whose folder paths differ
    /// only in that form would otherwise be asked about under each other's name.
    ///
    /// The spellings are kept in a list and never in a set of texts. Swift calls two texts equal when they
    /// differ only in Unicode form, so a set would keep one of them, while their hashes, taken from the
    /// bytes, differ.
    static func storeNames(tool: Identity.Tool, isDefault: Bool, recordedPath: String, realPath: String?) -> Set<StoreName> {
        var spellings = [recordedPath, startPath(recordedPath)]
        if let realPath { spellings.append(realPath) }
        for path in spellings {
            if path.hasPrefix("/private/") {
                spellings.append(String(path.dropFirst("/private".count)))
            } else if path.hasPrefix("/") {
                spellings.append("/private" + path)
            }
        }
        if tool == .claude { spellings = spellings.flatMap(unicodeForms) }
        return Set(spellings.compactMap { storeName(tool: tool, isDefault: isDefault, startPath: $0, realPath: $0) })
    }

    /// A path as it is, in its composed Unicode form and in its decomposed one, in that order. For a path of
    /// plain letters the three are the same bytes. They are a list because Swift calls them equal texts.
    static func unicodeForms(_ path: String) -> [String] {
        [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
    }

    /// The two names Claude Code may keep a login under before the folder's hash is added. The first is the
    /// one its login with a Claude account is known to use. The second is the same name without its ending,
    /// which a login with an API key may use.
    static let claudeBases = ["Claude Code-credentials", "Claude Code"]

    /// Every Keychain name Ornetic asks about for an account, in the order it asks them. The first is
    /// `storeName(_:)`, the name a login is known to go under.
    ///
    /// Codex has one name. Claude Code has more, because two things about its naming were not measured:
    /// whether a login with an API key goes under the name without `-credentials`, and whether the folder
    /// path is brought to one Unicode form before it is hashed. So both names are asked, and for an account
    /// other than the default one each of them with the hash of the start path as it is, of its composed
    /// form and of its decomposed form. A name that comes out twice is asked once.
    public static func askedNames(_ ref: AccountRef) -> [StoreName] {
        switch ref.tool {
        case .claude:
            let hashes = ref.isDefault ? [] : unicodeForms(startPath(ref.recordedPath)).map {
                String(Hashing.sha256Hex($0).prefix(8))
            }
            var names: [StoreName] = []
            for base in claudeBases {
                let services = ref.isDefault ? [base] : hashes.map { base + "-" + $0 }
                for service in services {
                    let name = StoreName(service: service, account: nil)
                    // Service names are plain letters and digits here, so equal ones are equal bytes.
                    if !names.contains(name) { names.append(name) }
                }
            }
            return names
        case .codex, .grok, .antigravity:
            return storeName(ref).map { [$0] } ?? []
        }
    }

    // MARK: Stores

    /// What one store said about a login. Only whether an entry exists is ever asked.
    public enum Answer: String, Hashable, Sendable, Codable, CaseIterable {
        case there
        case notThere = "not-there"
        case cantTell = "cant-tell"
    }

    /// The account's Keychain entry, asked about under every name in `askedNames`. An entry under any of
    /// them is "there", and no further name is asked. Only the system's exact "item not found" for every
    /// name is "not there": one name that could not be asked about makes the answer "can't tell".
    public static func keychainEntry(_ ref: AccountRef, _ deps: Dependencies) -> Answer {
        if ref.tool == .grok { return .notThere }
        let names = askedNames(ref)
        guard !names.isEmpty else { return .cantTell }
        var failed = false
        for name in names {
            switch deps.keychain(name.service, name.account) {
            case .found: return .there
            case .notFound: break
            case .error: failed = true
            }
        }
        return failed ? .cantTell : .notThere
    }

    /// The account's login file, asked about by name inside the folder and never opened. "Not there" is
    /// exactly "no such file", without following a link. "There" is a regular file, owned by you, with one
    /// hard link. A link, a second hard link, another owner or a folder that can't be read is "can't tell".
    public static func loginFile(_ ref: AccountRef, _ deps: Dependencies) -> Answer {
        guard let name = loginFileName(ref.tool), let folder = openFolder(ref) else { return .cantTell }
        defer { close(folder) }
        switch seen(name, in: folder) {
        case .missing: return .notThere
        case .failed: return .cantTell
        case .found(let st):
            return kind(st) == S_IFREG && st.st_uid == deps.owner && st.st_nlink == 1 ? .there : .cantTell
        }
    }

    static func loginFileName(_ tool: Identity.Tool) -> String? {
        switch tool {
        case .claude: ClaudeLoginFile.fileName
        case .codex, .grok: CodexLoginFile.fileName
        case .antigravity: nil
        }
    }

    // MARK: Settings

    /// What an account's settings say about how it logs in.
    public enum Settings: String, Hashable, Sendable, Codable, CaseIterable {
        /// Read exactly, and nothing in them or in a policy location changes the login.
        case plain
        case special
        case cantTell = "cant-tell"
    }

    /// Top-level names in Claude Code's `settings.json` that change how it logs in. Naming one is enough,
    /// whatever its value. `env` is here because it can set a key, a token, a base address or a cloud provider.
    static let claudeKeys: Set<String> = [
        "apiKeyHelper", "forceLoginMethod", "forceLoginOrgUUID", "forceLoginGatewayUrl", "allowedAdminConsoleOrgUUIDs",
        "allowedProviders", "enforceAnthropicSignIn", "policyHelper", "awsAuthRefresh", "awsCredentialExport",
        "gcpAuthRefresh", "env",
    ]
    /// Words that mark a key of the same kind that isn't in the list above. See `hinted`.
    static let claudeHints = ["apikey", "authtoken", "authrefresh", "credential", "forcelogin", "signin", "orguuid",
                              "oauth", "baseurl", "gateway", "provider", "policy"]

    /// The same for Codex's `config.toml`.
    static let codexKeys: Set<String> = [
        "cli_auth_credentials_store", "profile", "profiles", "model_provider", "model_providers", "chatgpt_base_url",
        "openai_base_url", "forced_login_method", "forced_chatgpt_workspace_id", "mcp_enterprise_managed_auth",
        "allow_symlinked_codex_home",
    ]
    static let codexHints = ["auth", "oauth", "credential", "baseurl", "provider", "profile", "forced"]

    /// Whether a name holds one of the hints, starting where a word starts. A word starts at a capital letter
    /// and after anything that isn't a letter or a digit, so "customBaseUrl" and "chatgpt_base_url" hold
    /// "baseurl", and "includeCoAuthoredBy" doesn't hold "oauth".
    static func hinted(_ name: String, _ hints: [String]) -> Bool {
        var letters: [UInt8] = []
        var starts: [Int] = []
        var fresh = true
        for character in name {
            guard character.isLetter || character.isNumber else {
                fresh = true
                continue
            }
            if fresh || character.isUppercase { starts.append(letters.count) }
            fresh = false
            letters.append(contentsOf: character.lowercased().utf8)
        }
        return starts.contains { start in
            hints.contains { letters[start...].starts(with: $0.utf8) }
        }
    }

    /// Top-level keys in Grok Build's `config.toml` that change how it logs in or where it sends credentials.
    static let grokKeys: Set<String> = ["auth", "endpoints", "api_key", "env_key", "base_url", "auth_provider", "endpoint"]
    static let grokEndpointKeys: Set<String> = ["base_url", "api_url", "endpoint", "api_key", "env_key", "auth_provider", "token"]
    static let grokModelAuthKeys: Set<String> = ["base_url", "api_key", "env_key", "auth_provider"]
    static let grokHints = ["apikey", "envkey", "baseurl", "authprovider", "endpoint"]

    /// Policy files inside an account folder: Claude Code's remote settings, Codex's cloud settings, and Grok Build's policy files.
    static let claudeRemoteSettings = "remote-settings.json"
    static let codexCloudCache = "cloud-config-bundle-cache.json"
    static let codexCloudPrefix = "managed-config-"
    static let grokRequirements = "requirements.toml"
    static let grokManagedConfig = "managed_config.toml"

    /// A settings file longer than this isn't read.
    static let maxSettingsBytes = 4 << 20

    /// The account's settings, read strictly.
    ///
    /// The settings file is usually a link to a shared file, so a link is resolved first. The resolved file is
    /// opened without following a further link and examined through that handle before one byte is read.
    /// A file that fails any check is "can't tell", and it is not read.
    public static func settings(_ ref: AccountRef, _ deps: Dependencies) -> Settings {
        let name: String
        switch ref.tool {
        case .claude: name = "settings.json"
        case .codex, .grok: name = "config.toml"
        case .antigravity: return .cantTell
        }
        guard let folder = openFolder(ref) else { return .cantTell }
        defer { close(folder) }
        guard let policy = policyExists(ref, deps), let named = namesSpecial(name, in: folder, ref, deps) else {
            return .cantTell
        }
        return policy || named ? .special : .plain
    }

    /// Whether a policy location exists for the account's tool. Nil when one can't be asked about exactly.
    static func policyExists(_ ref: AccountRef, _ deps: Dependencies) -> Bool? {
        var any = false
        var paths = (deps.policy[ref.tool] ?? []).map(\.path)
        switch ref.tool {
        case .claude:
            paths.append((ref.realPath as NSString).appendingPathComponent(claudeRemoteSettings))
        case .codex:
            paths.append((ref.realPath as NSString).appendingPathComponent(codexCloudCache))
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: ref.realPath) else { return nil }
            if names.contains(where: { $0.hasPrefix(codexCloudPrefix) && $0.hasSuffix(".json") }) { any = true }
        case .grok:
            paths.append((ref.realPath as NSString).appendingPathComponent(grokRequirements))
            paths.append((ref.realPath as NSString).appendingPathComponent(grokManagedConfig))
        case .antigravity:
            return nil
        }
        for path in paths {
            switch seen(path, follow: false) {
            case .found: any = true
            case .missing: break
            case .failed: return nil
            }
        }
        return any
    }

    /// Whether the settings file names something special. No file names nothing. Nil is "can't tell".
    static func namesSpecial(_ name: String, in folder: Int32, _ ref: AccountRef, _ deps: Dependencies) -> Bool? {
        let file: Int32
        switch seen(name, in: folder) {
        case .missing: return false
        case .failed: return nil
        case .found(let st):
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            if kind(st) == S_IFLNK {
                let link = (ref.realPath as NSString).appendingPathComponent(name)
                guard case .path(let real) = strictPath(link), !carriesLoginName(real) else { return nil }
                file = open(real, flags)
            } else {
                file = openat(folder, name, flags)
            }
        }
        guard file >= 0 else { return nil }
        defer { close(file) }
        var st = stat()
        guard fstat(file, &st) == 0, kind(st) == S_IFREG, st.st_uid == deps.owner, st.st_nlink == 1,
              st.st_size <= maxSettingsBytes,
              let logins = loginFiles(ref, deps), !logins.contains(identity(st)),
              let data = bytes(file, limit: maxSettingsBytes)
        else { return nil }
        switch ref.tool {
        case .claude: return claudeNamesSpecial(data)
        case .codex: return codexNamesSpecial(data)
        case .grok: return grokNamesSpecial(data)
        case .antigravity: return nil
        }
    }

    /// Whether a path ends in a login file's name, under either tool. Upper and lower case count as the same.
    static func carriesLoginName(_ path: String) -> Bool {
        let last = (path as NSString).lastPathComponent.lowercased()
        return [ClaudeLoginFile.fileName, CodexLoginFile.fileName].contains { $0.lowercased() == last }
    }

    /// The device and inode numbers of every account's login file, under either tool's name, so that a
    /// settings file that is one of them is never read. Where the name is a link, what it leads to counts too.
    /// Nil when a folder can't be asked about exactly.
    static func loginFiles(_ ref: AccountRef, _ deps: Dependencies) -> Set<DirIdentity>? {
        guard let registry = try? deps.registry() else { return nil }
        var folders: Set<String> = [ref.realPath]
        for entry in registry.entries {
            guard let path = recorded(entry, deps) else { return nil }
            folders.insert(path)
        }
        var out: Set<DirIdentity> = []
        for folder in folders {
            let url = URL(fileURLWithPath: folder)
            for path in [ClaudeLoginFile.url(in: url).path, CodexLoginFile.url(home: url).path] {
                switch seen(path, follow: false) {
                case .missing: continue
                case .failed: return nil
                case .found(let st):
                    out.insert(identity(st))
                    guard kind(st) == S_IFLNK else { continue }
                    switch seen(path, follow: true) {
                    case .missing: continue
                    case .failed: return nil
                    case .found(let target): out.insert(identity(target))
                    }
                }
            }
        }
        return out
    }

    /// Claude Code's settings: one JSON object in UTF-8. Nil when it can't be parsed.
    static func claudeNamesSpecial(_ data: Data) -> Bool? {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil, !closesAfterAComma(data),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return object.keys.contains { claudeKeys.contains($0) || hinted($0, claudeHints) }
    }

    /// Whether a comma comes straight before a closing bracket, outside a string. The system's reader lets
    /// that through. JSON doesn't, and a CLI that reads the file strictly would not take it.
    static func closesAfterAComma(_ data: Data) -> Bool {
        var inText = false
        var escaped = false
        var comma = false
        for byte in data {
            if inText {
                if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { inText = false }
                continue
            }
            switch byte {
            case 0x22:
                inText = true
                comma = false
            case 0x2C: comma = true
            case 0x7D, 0x5D: if comma { return true }
            case 0x20, 0x09, 0x0A, 0x0D: break
            default: comma = false
            }
        }
        return false
    }

    /// Codex's settings: TOML, read by the strict reader. Nil when it can't be parsed.
    static func codexNamesSpecial(_ data: Data) -> Bool? {
        guard let document = try? TOMLDocument(data: data) else { return nil }
        return document.root.keys.contains { codexKeys.contains($0) || hinted($0, codexHints) }
    }

    /// Grok Build's settings: TOML, flagging only auth/endpoint overrides without flagging compat, UI,
    /// marketplaces, plugins, or MCP servers. Nil when it can't be parsed.
    static func grokNamesSpecial(_ data: Data) -> Bool? {
        guard let document = try? TOMLDocument(data: data) else { return nil }
        for (key, value) in document.root {
            if grokKeys.contains(key) || hinted(key, grokHints) { return true }
            if key == "grok_com_config", case .table(let t) = value {
                if tableContainsAny(t, keys: grokEndpointKeys) { return true }
            }
            if (key == "model" || key == "models"), case .table(let t) = value {
                if tableContainsAny(t, keys: grokModelAuthKeys) { return true }
            }
        }
        return false
    }

    private static func tableContainsAny(_ table: [String: TOMLValue], keys: Set<String>) -> Bool {
        for (k, v) in table {
            if keys.contains(k) { return true }
            if case .table(let sub) = v, tableContainsAny(sub, keys: keys) { return true }
            if case .array(let items) = v {
                for item in items {
                    if case .table(let sub) = item, tableContainsAny(sub, keys: keys) { return true }
                }
            }
        }
        return false
    }

    // MARK: Evidence

    /// The three answers about one account, and the state they add up to.
    public struct Evidence: Hashable, Sendable, Codable {
        public var keychain: Answer
        public var file: Answer
        public var settings: Settings

        public init(keychain: Answer, file: Answer, settings: Settings) {
            self.keychain = keychain
            self.file = file
            self.settings = settings
        }

        /// Nothing could be told.
        public static let unknown = Evidence(keychain: .cantTell, file: .cantTell, settings: .cantTell)

        /// The state, in priority order. This order chooses a warning: a found entry comes before an answer
        /// that isn't exact. Use `isExact` as well where a found entry must not hide a failed read.
        public var state: AccountLoginState {
            if keychain == .there || file == .there { return .hasLogin }
            if !isExact { return .cantTell }
            return settings == .special ? .specialSettings : .noLogin
        }

        /// Whether every answer is exact.
        public var isExact: Bool { keychain != .cantTell && file != .cantTell && settings != .cantTell }
    }

    /// What the check and the stores said for one press.
    public struct Reading: Hashable, Sendable {
        public var target: Target
        /// Nil unless the target is `.same`: no store is read for a target that failed the check.
        public var evidence: Evidence?

        public init(target: Target, evidence: Evidence?) {
            self.target = target
            self.evidence = evidence
        }
    }

    /// The target check first, then the stores, and only for a target that passed.
    public static func reading(_ ref: AccountRef, _ deps: Dependencies) -> Reading {
        let target = check(ref, deps)
        return Reading(target: target, evidence: target == .same ? evidence(ref, deps) : nil)
    }

    /// Asks both stores and the settings, for a target that passed `check`.
    ///
    /// The three questions run at the same time, away from the calling thread, and share one time limit.
    /// One that hasn't answered by then is "can't tell", and its late answer is dropped.
    public static func evidence(_ ref: AccountRef, _ deps: Dependencies) -> Evidence {
        guard ref.tool != .antigravity else { return .unknown }
        let deadline = DispatchTime.now() + deps.limit
        return gathered(keychain: timed { keychainEntry(ref, deps) }, file: timed { loginFile(ref, deps) },
                        settings: timed { self.settings(ref, deps) }, until: deadline)
    }

    /// What the three answers add up to at the deadline. One that hasn't arrived by then is "can't tell".
    static func gathered(keychain: Slot<Answer>, file: Slot<Answer>, settings: Slot<Settings>,
                         until deadline: DispatchTime) -> Evidence {
        Evidence(keychain: keychain.take(until: deadline) ?? .cantTell,
                 file: file.take(until: deadline) ?? .cantTell,
                 settings: settings.take(until: deadline) ?? .cantTell)
    }

    /// One answer that may come late. Once it has been asked for, a value that arrives later is dropped.
    final class Slot<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let arrived = DispatchSemaphore(value: 0)
        private var value: Value?
        private var closed = false

        func put(_ new: Value) {
            lock.lock()
            if !closed { value = new }
            lock.unlock()
            arrived.signal()
        }

        /// The value if it arrived by the deadline, else nil for good.
        func take(until deadline: DispatchTime) -> Value? {
            let onTime = arrived.wait(timeout: deadline) == .success
            lock.lock()
            defer { lock.unlock() }
            if !onTime { value = nil }
            closed = true
            return value
        }
    }

    static func timed<Value: Sendable>(_ work: @escaping @Sendable () -> Value) -> Slot<Value> {
        let slot = Slot<Value>()
        DispatchQueue.global(qos: .userInitiated).async { slot.put(work()) }
        return slot
    }

    // MARK: Which program

    /// Hashes of program files, kept against the file's device, inode, size and time of last change.
    public final class HashCache: @unchecked Sendable {
        public static let shared = HashCache()

        private let lock = NSLock()
        private var known: [Stamp: String] = [:]

        public init() {}

        func hash(for stamp: Stamp) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return known[stamp]
        }

        func keep(_ hash: String, for stamp: Stamp) {
            lock.lock()
            defer { lock.unlock() }
            known[stamp] = hash
        }
    }

    /// Which file a program is, without its hash.
    struct Stamp: Hashable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var seconds: Int64
        var nanoseconds: Int64
    }

    /// The first four bytes of a native program file: one architecture or several, in either byte order.
    static let nativeStarts: Set<[UInt8]> = [
        [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE],
        [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF], [0xBE, 0xBA, 0xFE, 0xCA], [0xBF, 0xBA, 0xFE, 0xCA],
    ]

    /// Which program file a tool's CLI is. Nil when none was found or it can't be identified, and then in-app
    /// login isn't available for that CLI. The program is never run to find out.
    public static func cliIdentity(for tool: Identity.Tool, _ deps: Dependencies) -> CLIIdentity? {
        guard let located = deps.cli(tool) else { return nil }
        return cliIdentity(at: located, deps)
    }

    /// The located file is resolved to a real path and must be a regular native program file. Its hash comes
    /// from the cache when the file's device, inode, size and time are known, and is worked out otherwise.
    public static func cliIdentity(at located: URL, _ deps: Dependencies) -> CLIIdentity? {
        guard let real = programPath(located), let stamp = stamp(real) else { return nil }
        var sha = deps.hashes.hash(for: stamp)
        if sha == nil {
            // The file must be the same one after hashing as before, or the hash names something else.
            guard let fresh = deps.hash(URL(fileURLWithPath: real)), isSHA256(fresh), self.stamp(real) == stamp else {
                return nil
            }
            deps.hashes.keep(fresh, for: stamp)
            sha = fresh
        }
        guard let sha else { return nil }
        return CLIIdentity(realPath: real, device: stamp.device, inode: stamp.inode, size: stamp.size,
                           modifiedSeconds: stamp.seconds, modifiedNanoseconds: stamp.nanoseconds, sha256: sha)
    }

    /// The check to run immediately before a start: the CLI found now is still the file that was hashed.
    /// It compares the real path, device, inode, size and time, and hashes nothing.
    public static func cliUnchanged(_ identity: CLIIdentity, for tool: Identity.Tool, _ deps: Dependencies) -> Bool {
        guard let located = deps.cli(tool) else { return false }
        return cliUnchanged(identity, at: located)
    }

    public static func cliUnchanged(_ identity: CLIIdentity, at located: URL) -> Bool {
        guard let real = programPath(located), real == identity.realPath, let stamp = stamp(real) else { return false }
        return stamp == Stamp(device: identity.device, inode: identity.inode, size: identity.size,
                              seconds: identity.modifiedSeconds, nanoseconds: identity.modifiedNanoseconds)
    }

    /// The real path of a located program. Only an absolute file path is taken.
    static func programPath(_ located: URL) -> String? {
        guard located.isFileURL, located.path.hasPrefix("/"), case .path(let real) = strictPath(located.path) else {
            return nil
        }
        return real
    }

    /// Examines a program file through one handle. Nil unless it is a regular file that may be run and that
    /// starts the way a native program does.
    static func stamp(_ realPath: String) -> Stamp? {
        let file = open(realPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var st = stat()
        guard fstat(file, &st) == 0, kind(st) == S_IFREG, st.st_mode & 0o111 != 0,
              let start = bytes(file, limit: 4, stopAtLimit: true), nativeStarts.contains([UInt8](start))
        else { return nil }
        let id = identity(st)
        return Stamp(device: id.device, inode: id.inode, size: Int64(st.st_size),
                     seconds: Int64(st.st_mtimespec.tv_sec), nanoseconds: Int64(st.st_mtimespec.tv_nsec))
    }

    static func isSHA256(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    // MARK: The machine

    /// What asking about one path gave.
    enum Seen {
        case found(stat)
        /// Exactly "no such file".
        case missing
        /// Any other error.
        case failed
    }

    /// A path with every link resolved.
    enum Resolved {
        case path(String)
        /// Exactly "no such file".
        case missing
        case failed
    }

    static func strictPath(_ path: String) -> Resolved {
        path.withCString { p in
            guard let real = realpath(p, nil) else { return errno == ENOENT ? .missing : .failed }
            defer { free(real) }
            return .path(String(cString: real))
        }
    }

    /// Asks about a path, following a link in its last part or not.
    static func seen(_ path: String, follow: Bool) -> Seen {
        path.withCString { p in
            var st = stat()
            if (follow ? stat(p, &st) : lstat(p, &st)) == 0 { return .found(st) }
            return errno == ENOENT ? .missing : .failed
        }
    }

    /// Asks about a name inside an open folder, without following a link.
    static func seen(_ name: String, in folder: Int32) -> Seen {
        name.withCString { p in
            var st = stat()
            if fstatat(folder, p, &st, AT_SYMLINK_NOFOLLOW) == 0 { return .found(st) }
            return errno == ENOENT ? .missing : .failed
        }
    }

    /// Opens a folder as a directory, without following a link in its last part. The handle, or the system's
    /// error number.
    static func openDirectory(_ path: String) -> (fd: Int32, error: Int32) {
        path.withCString { p in
            let fd = open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            return (fd, fd < 0 ? errno : 0)
        }
    }

    /// Opens the folder a reference names and checks, through the handle, that it is still that folder.
    static func openFolder(_ ref: AccountRef) -> Int32? {
        let opened = openDirectory(ref.realPath)
        guard opened.fd >= 0 else { return nil }
        var st = stat()
        guard fstat(opened.fd, &st) == 0, kind(st) == S_IFDIR, identity(st) == ref.folder else {
            close(opened.fd)
            return nil
        }
        return opened.fd
    }

    /// Reads an open file. Nil when it can't be read or is longer than the limit; with `stopAtLimit`, the
    /// first `limit` bytes are enough and a shorter file is nil.
    static func bytes(_ file: Int32, limit: Int, stopAtLimit: Bool = false) -> Data? {
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: stopAtLimit ? limit : 64 * 1024)
        while true {
            let want = stopAtLimit ? limit - out.count : buffer.count
            if want == 0 { return out }
            let got = buffer.withUnsafeMutableBytes { read(file, $0.baseAddress, want) }
            if got < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if got == 0 { return stopAtLimit ? nil : out }
            out.append(contentsOf: buffer[0..<got])
            if out.count > limit { return nil }
        }
    }

    static func kind(_ st: stat) -> mode_t { st.st_mode & S_IFMT }

    /// Which file or folder this is: device and inode.
    static func identity(_ st: stat) -> DirIdentity {
        DirIdentity(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
    }
}
