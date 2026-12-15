import Foundation
import CryptoKit
import Security
import Darwin

public enum GatewayDisk {
    public static var liveRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ProfileDeck/Gateway", isDirectory: true) }
    public static func privateDirectory(_ u: URL) throws {
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var s = stat()
        guard lstat(u.path, &s) == 0, s.st_uid == geteuid(), (s.st_mode & S_IFMT) == S_IFDIR, s.st_mode & 0o077 == 0 else { throw GatewayError.locked }
    }
    public static func syncDir(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW); guard fd >= 0 else { throw GatewayError.locked }; defer { close(fd) }
        guard fsync(fd) == 0 else { throw GatewayError.locked }
    }
    public static func write(_ bytes: Data, to file: URL) throws {
        let dir = file.deletingLastPathComponent(), tmp = dir.appendingPathComponent(".write-" + UUID().uuidString)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw GatewayError.locked }
        defer { close(fd); unlink(tmp.path) }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw GatewayError.locked }; offset += n
            }
        }
        guard fsync(fd) == 0, rename(tmp.path, file.path) == 0 else { throw GatewayError.locked }
        try syncDir(dir)
    }
    public static func read(_ file: URL, max: Int = 16 << 20) throws -> Data {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw errno == ENOENT ? GatewayError.unconfigured : GatewayError.locked }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_size <= max, let data = try handle.read(upToCount: max + 1), data.count <= max else { throw GatewayError.corrupt }
        return data
    }
}
public final class GatewayFileLock {
    private let fd: Int32
    public init(_ file: URL, wait: Bool, exclusive: Bool = true) throws {
        let d = open(file.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard d >= 0 else { throw GatewayError.locked }
        guard flock(d, (exclusive ? LOCK_EX : LOCK_SH) | (wait ? 0 : LOCK_NB)) == 0 else { close(d); throw GatewayError.busy }; fd = d
    }
    deinit { flock(fd, LOCK_UN); close(fd) }
}
public struct GatewayVault: Sendable {
    public let root: URL
    private let isolated: Bool
    private var suppliedKey: SymmetricKey? = nil
    public static func live() -> Self { Self(root: GatewayDisk.liveRoot, isolated: false) }
    public static func rehearsal(_ root: URL) throws -> Self {
        let u = root.resolvingSymlinksInPath().standardizedFileURL
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        guard u.path.hasPrefix(tmp.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty ? "/never/" : (tmp.hasSuffix("/") ? tmp : tmp + "/")),
              u.lastPathComponent.hasPrefix("ornetic-") else { throw GatewayError.invalid }
        return Self(root: u, isolated: true)
    }
    public var isRehearsal: Bool { isolated }
    // Only the signed supervisor opens the Keychain item. Pass this key to its
    // verified child through an anonymous pipe; never through argv or the environment.
    public func workerKey() throws -> Data { try key(create:false).withUnsafeBytes { Data($0) } }
    public static func liveWorker(_ k: Data) throws -> Self {
        guard k.count == 32 else { throw GatewayError.locked }
        return Self(root: GatewayDisk.liveRoot, isolated:false, suppliedKey:SymmetricKey(data:k))
    }
    public var exists: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("state.sealed").path) }
    public var quotaCacheURL: URL { root.appendingPathComponent("quota-cache.sealed") }
    public func saveQuotas(_ quotas: [AccountQuota]) {
        guard exists, let raw = try? JSONEncoder().encode(quotas),
              let sealed = try? seal(raw, purpose: "gateway-quotas-v1") else { return }
        try? GatewayDisk.write(sealed, to: quotaCacheURL)
    }
    public func loadQuotas() -> [AccountQuota] {
        guard exists, let data = try? GatewayDisk.read(quotaCacheURL, max: 2 << 20),
              let raw = try? unseal(data, purpose: "gateway-quotas-v1"),
              let quotas = try? JSONDecoder().decode([AccountQuota].self, from: raw) else { return [] }
        return quotas
    }

    /// Suppress legacy file-based Keychain password dialogs in headless helper processes.
    public static func disallowKeychainInteraction() {
        _ = SecKeychainSetUserInteractionAllowed(false)
    }

    private static func loginKeychainUnlocked() -> Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
        var ref: SecKeychain?
        if SecKeychainOpen(path, &ref) != errSecSuccess || ref == nil {
            guard SecKeychainCopyDefault(&ref) == errSecSuccess else { return true }
        }
        guard let keychain = ref else { return true }
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &status) == errSecSuccess else { return true }
        return (status & kSecUnlockStateStatus) != 0
    }

    private func key(create: Bool) throws -> SymmetricKey {
        if let suppliedKey { return suppliedKey }
        if isolated {
            let f = root.appendingPathComponent("fixture.key")
            if let d = try? GatewayDisk.read(f), d.count == 32 { return SymmetricKey(data: d) }
            guard create && !FileManager.default.fileExists(atPath: f.path) else { throw GatewayError.locked }
            let k = SymmetricKey(size: .bits256); try GatewayDisk.write(k.withUnsafeBytes { Data($0) }, to:f); return k
        }
        // File-based login.keychain-db ignores kSecUseAuthenticationUIFail and blocks on a GUI prompt when locked.
        guard Self.loginKeychainUnlocked() else { throw GatewayError.locked }
        let q: [String: Any] = [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"dev.local.profiledeck.gateway.v1", kSecAttrAccount as String:"vault"]
        var find = q; find[kSecReturnData as String] = true; find[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?; let code = SecItemCopyMatching(find as CFDictionary, &item)
        if code == errSecSuccess, let raw = item as? Data, raw.count == 32 { return SymmetricKey(data: raw) }
        guard code == errSecItemNotFound && create else { throw GatewayError.locked }
        let k = SymmetricKey(size: .bits256); var add = q; add[kSecValueData as String] = k.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw GatewayError.locked }; return k
    }
    public func seal(_ data: Data, purpose: String, create: Bool = false) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key(create: create), authenticating: Data(purpose.utf8)).combined else { throw GatewayError.locked }; return combined
    }
    public func unseal(_ data: Data, purpose: String) throws -> Data {
        let k = try key(create:false)
        do { return try AES.GCM.open(AES.GCM.SealedBox(combined:data), using:k, authenticating:Data(purpose.utf8)) } catch { throw GatewayError.corrupt }
    }
    public func fingerprint(_ data: Data) throws -> String { Data(HMAC<SHA256>.authenticationCode(for:data, using:try key(create:false))).base64EncodedString() }
    public func read() throws -> GatewayImage {
        let data = try GatewayDisk.read(root.appendingPathComponent("state.sealed"))
        let img = try JSONDecoder().decode(GatewayImage.self, from: unseal(data, purpose:"gateway-state-v1")); try img.validate(); return img
    }
    public func bootstrap(port: Int = 8317) throws -> GatewayImage {
        try GatewayDisk.privateDirectory(root)
        return try withExtendedLifetime(GatewayFileLock(root.appendingPathComponent("state.lock"), wait:true)) {
            if exists { return try read() }
            var state = GatewayImage(); state.port = port
            let mgmt = KeyVerifier.issue(); state.displayManagementKey = mgmt; state.management = [KeyVerifier(mgmt)]
            try store(state, create:true); return state
        }
    }
    @discardableResult public func change(_ revision: Int? = nil, _ edit: (inout GatewayImage) throws -> Void) throws -> GatewayImage {
        guard exists else { throw GatewayError.unconfigured }
        return try GatewayHandoff(self).ordinary { try editState(revision,edit) }
    }
    @discardableResult func editState(_ revision: Int?, _ edit: (inout GatewayImage) throws -> Void) throws -> GatewayImage {
        try withExtendedLifetime(GatewayFileLock(root.appendingPathComponent("state.lock"), wait:true)) {
            var img = try read(); if let revision, img.revision != revision { throw GatewayError.conflict }
            try edit(&img); img.revision += 1; try store(img); return img
        }
    }
    private func store(_ img: GatewayImage, create: Bool = false) throws {
        try img.validate()
        let d = try seal(JSONEncoder().encode(img), purpose:"gateway-state-v1", create:create)
        try GatewayDisk.write(d, to:root.appendingPathComponent("state.sealed"))
    }
}
