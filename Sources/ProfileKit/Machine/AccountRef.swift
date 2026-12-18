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
