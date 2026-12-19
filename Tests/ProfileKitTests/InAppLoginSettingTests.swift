import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The Settings value that chooses where a first login happens: on unless the person turned it off, on for a
/// settings file that is older than the value, and kept through a save like every other value.
///
/// The settings file is written in a temporary folder, which is removed for good afterwards.
@Suite struct InAppLoginSettingTests {
    static let key = "inAppLogin"

    /// One test's data folder.
    final class Folder {
        let root: URL
        let env: PDEnvironment

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("pd-setting-\(UUID().uuidString.prefix(8))")
            let data = root.appendingPathComponent("data")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            env = PDEnvironment(home: root.appendingPathComponent("home"), appSupport: data)
        }

        /// Removes the folder for good.
        func remove() { try? FileManager.default.removeItem(at: root) }

        /// The settings file as it is on the disk, as its names and values.
        func written() throws -> [String: Any] {
            let data = try Data(contentsOf: env.settingsFile)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func write(_ values: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: values).write(to: env.settingsFile)
        }
    }

    /// Settings in which every other value differs from what a new install has.
    static func changed() -> AppSettings {
        var settings = AppSettings()
        settings.claudePathOverride = "/opt/tools/claude"
        settings.cachedClaudePath = "/usr/local/bin/claude"
        settings.cachedPATH = "/usr/local/bin:/usr/bin"
        settings.terminalApp = "iTerm"
        settings.recentFolders = ["/work/one", "/work/two"]
        settings.firstRunDone = true
        settings.loginItemEnabled = true
        settings.s4Result = "pass"
        settings.shimsInstalled = true
        settings.hiddenAccounts = ["one", "two"]
        settings.showHidden = true
        settings.ignored = ["work/server"]
        settings.lastAccount = "work"
        settings.codexAdded = true
        settings.codexCommands = true
        settings.keptSeparate = ["home"]
        settings.showInMenuBar = false
        settings.notifyOutside = false
        return settings
    }

    @Test func itIsOnInANewInstall() throws {
        #expect(AppSettings().inAppLogin)
        // With no settings file at all, what is loaded is a new install's settings.
        let folder = try Folder()
        defer { folder.remove() }
        #expect(!FileManager.default.fileExists(atPath: folder.env.settingsFile.path))
        #expect(AppSettings.load(folder.env).inAppLogin)
        #expect(AppSettings.load(folder.env) == AppSettings())
    }

    @Test func aFileWrittenBeforeTheValueExistedReadsAsOn() throws {
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).inAppLogin)

        // A file as an earlier version wrote it: every value of that time, and no word of this one.
        let folder = try Folder()
        defer { folder.remove() }
        let earlier = Self.changed()
        try earlier.save(folder.env)
        var values = try folder.written()
        #expect(values.removeValue(forKey: Self.key) != nil)
        #expect(values.count >= 15)
        try folder.write(values)
        #expect(try folder.written()[Self.key] == nil)

        let loaded = AppSettings.load(folder.env)
        #expect(loaded.inAppLogin)
        // Everything the earlier version did write is read as it was.
        #expect(loaded == earlier)
        #expect(loaded.terminalApp == "iTerm")
        #expect(!loaded.showInMenuBar)
    }

    @Test func aFileThatNamesItWithoutAValueReadsAsOn() throws {
        let empty = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"inAppLogin": null}"#.utf8))
        #expect(empty.inAppLogin)
        #expect(empty == AppSettings())
    }

    @Test func whatTheFileSaysIsWhatIsRead() throws {
        let off = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"inAppLogin": false}"#.utf8))
        #expect(!off.inAppLogin)
        let on = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"inAppLogin": true}"#.utf8))
        #expect(on.inAppLogin)
        // A value that is neither yes nor no is not taken for either.
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(AppSettings.self, from: Data(#"{"inAppLogin": "off"}"#.utf8))
        }
    }

    @Test func offSurvivesASaveAndALoad() throws {
        let folder = try Folder()
        defer { folder.remove() }
        var settings = AppSettings()
        settings.inAppLogin = false
        try settings.save(folder.env)
        #expect(try folder.written()[Self.key] as? Bool == false)
        let loaded = AppSettings.load(folder.env)
        #expect(!loaded.inAppLogin)
        #expect(loaded == settings)

        // Turned on again, it is on again.
        var again = loaded
        again.inAppLogin = true
        try again.save(folder.env)
        #expect(try folder.written()[Self.key] as? Bool == true)
        #expect(AppSettings.load(folder.env).inAppLogin)
        #expect(AppSettings.load(folder.env) == AppSettings())

        // The same through the plain coding, without a file.
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(!back.inAppLogin)
    }

    @Test func turningItOffChangesNothingElse() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let before = Self.changed()
        #expect(before.inAppLogin)
        try before.save(folder.env)
        let written = try folder.written()

        var after = before
        after.inAppLogin = false
        #expect(after != before)
        try after.save(folder.env)
        var loaded = AppSettings.load(folder.env)
        #expect(!loaded.inAppLogin)
        #expect(loaded == after)

        // The file differs in this one value only.
        var now = try folder.written()
        #expect(now[Self.key] as? Bool == false)
        #expect(Set(now.keys) == Set(written.keys))
        now[Self.key] = true
        #expect(NSDictionary(dictionary: now) == NSDictionary(dictionary: written))

        // And so do the settings: with the value put back, they are what they were.
        loaded.inAppLogin = true
        #expect(loaded == before)
    }

    @Test func aNewInstallsOtherValuesAreWhatTheyWere() throws {
        // The new value moved none of its neighbours' answers for a new install.
        let settings = AppSettings()
        #expect(settings.terminalApp == "Terminal")
        #expect(settings.hiddenAccounts == ["claude-explicit"])
        #expect(settings.showInMenuBar)
        #expect(settings.notifyOutside)
        #expect(!settings.codexCommands)
        #expect(!settings.showHidden)
        var off = settings
        off.inAppLogin = false
        #expect(off != settings)
        off.inAppLogin = true
        #expect(off == settings)
    }
}
