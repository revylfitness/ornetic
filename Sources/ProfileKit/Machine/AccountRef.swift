import Foundation

/// Which account a Log In press is about.
///
/// Every Log In control captures one when it is drawn, or when the account is created, and it travels with the
/// press through every step. A slug alone never identifies an account for a login: between the press and the
/// start, the slug could have come to mean another folder.
///
/// This is a plain value. Reading one from the machine, and comparing it with a fresh one, comes with the probe.
public struct AccountRef: Hashable, Sendable, Codable {
    public var slug: String
    public var tool: Identity.Tool
    public var isDefault: Bool
    /// The folder as Ornetic's list of accounts records it.
    public var recordedPath: String
    /// The same folder with every link resolved, strictly.
    public var realPath: String
    /// The folder's device and inode numbers, read through the folder opened as a directory.
    public var folder: DirIdentity

    public init(slug: String, tool: Identity.Tool, isDefault: Bool, recordedPath: String, realPath: String,
                folder: DirIdentity) {
        self.slug = slug
        self.tool = tool
        self.isDefault = isDefault
        self.recordedPath = recordedPath
        self.realPath = realPath
        self.folder = folder
    }
}

/// What Ornetic could find out about an account's login, as one of four answers.
///
/// It lives here, below the app's rules, because the check that runs in Terminal just before a CLI starts has to
/// compare the answer the app saw with a fresh one. The raw values are what that check is handed, so they stay as
/// they are.
///
/// The cases are in priority order: the first one that applies is the answer.
public enum AccountLoginState: String, Hashable, Sendable, Codable, CaseIterable {
    /// One of the account's stores holds an entry.
    case hasLogin = "has-login"
    /// A store or the settings gave an answer that isn't exact.
    case cantTell = "cant-tell"
    /// The account's settings change how it logs in.
    case specialSettings = "special-settings"
    /// Every store answered "not there", the settings were read exactly, and nothing above applies.
    case noLogin = "no-login"
}

/// Which program file a CLI is, and which build.
///
/// The hash names the build. The other fields say which file was hashed, so a later check can tell cheaply
/// whether it is still that file: the path with every link resolved, the device and inode numbers, the size and
/// the time it was last changed.
///
/// A plain value, like `AccountRef`. Reading one from the machine comes with the probe, which never runs the
/// program to find out.
public struct CLIIdentity: Hashable, Sendable, Codable {
    public var realPath: String
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    /// When the file was last changed, in whole seconds and the nanoseconds past them.
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: Int64
    /// SHA-256 of the whole file, as 64 lower-case hex digits.
    public var sha256: String

    public init(realPath: String, device: UInt64, inode: UInt64, size: Int64, modifiedSeconds: Int64,
                modifiedNanoseconds: Int64, sha256: String) {
        self.realPath = realPath
        self.device = device
        self.inode = inode
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
        self.sha256 = sha256
    }
}
