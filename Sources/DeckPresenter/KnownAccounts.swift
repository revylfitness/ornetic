import Foundation
import ProfileKit

/// The accounts that were there the first time Ornetic 9 ran. Only an account added after that can be "new"
/// in the menu bar. Kept in the `state` folder, written only by the app: nil until then, so `pdctl` and a first
/// read never ask about accounts that were always there.
public enum KnownAccounts {
    public static func file(_ env: PDEnvironment) -> URL { env.stateDir.appendingPathComponent("known-accounts.json") }

    public static func load(_ env: PDEnvironment) -> Set<String>? {
        (try? FileOps.readJSON([String].self, from: file(env))).map(Set.init)
    }

    public static func save(_ slugs: Set<String>, _ env: PDEnvironment) throws {
        try env.ensureAppDirs()
        try FileOps.writeJSON(slugs.sorted(), to: file(env))
    }
}
