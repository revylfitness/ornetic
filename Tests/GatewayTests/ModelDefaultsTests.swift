import XCTest
import GatewayCore
@testable import GatewayControl

final class ModelDefaultsTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-models-" + UUID().uuidString)
    private var store: ModelDefaults { ModelDefaults(home: home) }
    private var claude: URL { home.appendingPathComponent(".claude/settings.json") }
    private var t3: URL { home.appendingPathComponent(".t3/userdata/settings.json") }
    private var manifest: URL { home.appendingPathComponent(".t3/userdata/model-manifest.json") }
    private var backups: URL { home.appendingPathComponent("Library/Application Support/ProfileDeck/Model Backups") }
    private let models = ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-6"]
    private let env = ["ANTHROPIC_BASE_URL": "http://127.0.0.1:8317",
                       "ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-5",
                       "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME": "Old name",
                       "ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION": "Old description",
                       "ANTHROPIC_DEFAULT_SONNET_MODEL": "custom",
                       "ANTHROPIC_AUTH_TOKEN": "fixture"]
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) }
    }
    private func write(_ doc: [String: Any], _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: doc).write(to: url)
    }
    private func document(_ url: URL) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
    }

    func testLatestRemovesOnlyOneAliasAndCanPinAgain() throws {
        try write(["env": env, "model": "claude-opus-5-5", "hooks": ["untouched"]], claude)
        let before = try Data(contentsOf: claude)
        try store.selectClaude(family: "opus", version: nil, expected: models[0], port: 8317, models: models)
        let after = try document(claude)
        XCTAssertEqual(after["model"] as? String, models[0])
        XCTAssertEqual(after["hooks"] as? [String], ["untouched"])
        XCTAssertEqual(after["env"] as? [String: String], env.filter { !$0.key.hasPrefix("ANTHROPIC_DEFAULT_OPUS_MODEL") })
        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        XCTAssertEqual(files.count, 1)
        let backup = try XCTUnwrap(files.first)
        XCTAssertEqual(try Data(contentsOf: backup), before)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int, 0o600)
        try store.selectClaude(family: "opus", version: models[1], expected: nil, port: 8317, models: models)
        XCTAssertEqual(try store.claudePins(port: 8317)["opus"], models[1])
    }

    func testCustomAliasUnlistedVersionOtherGatewayAndChangedPinAreProtected() throws {
        try write(["env": env], claude)
        let before = try Data(contentsOf: claude)
        XCTAssertThrowsError(try store.selectClaude(family: "sonnet", version: nil, expected: "custom", port: 8317, models: models))
        XCTAssertThrowsError(try store.selectClaude(family: "opus", version: models[2], expected: models[0], port: 8317, models: models))
        XCTAssertThrowsError(try store.selectClaude(family: "opus", version: "claude-opus-9", expected: models[0], port: 8317, models: models))
        XCTAssertThrowsError(try store.selectClaude(family: "opus", version: nil, expected: models[0], port: 9000, models: models))
        XCTAssertThrowsError(try store.selectClaude(family: "opus", version: nil, expected: nil, port: 8317, models: models))
        XCTAssertEqual(try Data(contentsOf: claude), before)
    }

    func testMalformedAndRedirectedSettingsRefused() throws {
        try write(["env": env], claude)
        let other = home.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: claude, to: other)
        try FileManager.default.createSymbolicLink(at: claude, withDestinationURL: other)
        XCTAssertThrowsError(try store.claudePins(port: 8317))
        try FileManager.default.removeItem(at: claude)
        try Data("{bad".utf8).write(to: claude)
        XCTAssertThrowsError(try store.claudePins(port: 8317))
    }

    func testT3SelectsOnlySharedStableSameFamilyAndPreservesOtherSettings() throws {
        let versions = ["claude-opus-5-9", "claude-opus-5-10", "claude-opus-6-preview", "claude-sonnet-7",
                        "claude-opus-5-7-20261229", "claude-opus-7", "claude-opus-8"]
        try write(["manifest": ["currentModels": ["claudeAgent": versions]]], manifest)
        var selection = ["instanceId": "claudeAgent", "model": models[0], "effort": "high"]
        var original: [String: Any] = ["defaultModelSelection": selection, "favorites": [["model": models[0]]],
            "providerModelPreferences": ["claudeAgent": ["hiddenModels": ["claude-opus-7"]]],
            "projectSettingsOverrides": ["existing": ["model": "pinned"]]]
        try write(original, t3)
        let live = ["claude": Array(versions.dropLast()) + ["claude-opus-9"]]
        _ = try store.updateT3(expected: models[0], fresh: live)
        selection["model"] = "claude-opus-5-10"
        original["defaultModelSelection"] = selection
        XCTAssertEqual(try document(t3), original as NSDictionary)
        let after = try Data(contentsOf: t3)
        _ = try store.updateT3(expected: "claude-opus-5-10", fresh: live)
        XCTAssertEqual(try Data(contentsOf: t3), after)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path).filter { $0.hasSuffix(".json") }.count, 1)
    }

    func testT3RefusesDowngradeMissingProviderAndStaleChoice() throws {
        try write(["manifest": ["currentModels": ["claudeAgent": models]]], manifest)
        try write(["defaultModelSelection": ["instanceId": "claudeAgent", "model": models[1]]], t3)
        let before = try Data(contentsOf: t3)
        XCTAssertThrowsError(try store.updateT3(expected: models[1], fresh: ["claude": [models[0]]]))
        XCTAssertThrowsError(try store.updateT3(expected: models[1], fresh: ["codex": ["gpt-6.3-astra"]]))
        XCTAssertThrowsError(try store.updateT3(expected: models[0], fresh: ["claude": models]))
        XCTAssertEqual(try Data(contentsOf: t3), before)
    }

    func testT3CodexPreservesFamily() throws {
        let ids = ["gpt-6.3-astra", "gpt-6.5-sol"]
        try write(["manifest": ["currentModels": ["codex": ids]]], manifest)
        try write(["defaultModelSelection": ["instanceId": "codex", "model": "gpt-6.2-astra"]], t3)
        _ = try store.updateT3(expected: "gpt-6.2-astra", fresh: ["codex": ids])
        XCTAssertEqual(try store.t3Default(), ids[0])
    }

    func testFavoritesUpgradeInPlaceAndReuseExistingTargetWithoutDuplicates() throws {
        let current = ["claudeAgent": ["claude-opus-5-9", "claude-opus-5-10", "claude-sonnet-5-6", "claude-haiku-5-5"],
                       "codex": ["gpt-6.3-astra", "gpt-6.2-sol"]]
        try write(["manifest": ["currentModels": current]], manifest)
        let live = ["claude": current["claudeAgent"]!, "codex": current["codex"]!]
        let unrelated = ["provider": "opencode", "model": "claude-opus-5-5"]
        let pinned = ["provider": "claudeAgent", "model": "claude-haiku-4-5-20251001"]
        let existing = ["provider": "codex", "model": "gpt-6.3-astra", "effort": "high"]
        let items = [["provider": "claudeAgent", "model": "claude-sonnet-5"], unrelated,
                     ["provider": "claudeAgent", "model": "claude-opus-5-5", "option": "keep"],
                     ["provider": "codex", "model": "gpt-6.2-astra"],
                     ["provider": "claudeAgent", "model": "claude-sonnet-5-5"], pinned, existing]
        var doc: [String: Any] = ["favorites": items, "defaultModelSelection": ["model": "claude-opus-5-5"],
                                  "providerModelPreferences": ["claudeAgent": ["modelOrder": ["claude-sonnet-5"]]]]
        try write(doc, t3)
        let before = try Data(contentsOf: t3)
        _ = try store.updateT3Favorites(fresh: live, includeNewFamilies: false)
        doc["favorites"] = [unrelated, ["provider": "claudeAgent", "model": "claude-opus-5-10", "option": "keep"],
                            ["provider": "claudeAgent", "model": "claude-sonnet-5-6"], pinned, existing]
        XCTAssertEqual(try document(t3), doc as NSDictionary)
        let updated = try Data(contentsOf: t3)
        _ = try store.updateT3Favorites(fresh: live, includeNewFamilies: false)
        XCTAssertEqual(try Data(contentsOf: t3), updated)
        let copies = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(copies.first)), before)
    }

    func testFavoritesCanAppendVerifiedNewFamiliesWithNoDefault() throws {
        let supported = ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5",
                         "claude-opus-6-preview", "claude-fable-5-2"]
        try write(["manifest": ["currentModels": ["claudeAgent": supported, "codex": ["gpt-6.3-astra"]]]], manifest)
        try write(["providerModelPreferences": ["claudeAgent": ["hiddenModels": ["claude-haiku-5-5"]]]], t3)
        let fresh = ["claude": Array(supported.dropLast()) + ["claude-opus-7"]]
        _ = try store.updateT3Favorites(fresh: fresh, includeNewFamilies: false)
        XCTAssertNil(try document(t3)["favorites"])
        _ = try store.updateT3Favorites(fresh: fresh, includeNewFamilies: true)
        XCTAssertEqual(try document(t3)["favorites"] as? [[String: String]],
                       [["provider": "claudeAgent", "model": "claude-opus-5-6"],
                        ["provider": "claudeAgent", "model": "claude-sonnet-5-6"]])
    }

    func testFavoritesProtectNewerVersionsOfflineProvidersAndCustomEntries() throws {
        let stale = ["claude-opus-5-5", "claude-sonnet-5-6"]
        try write(["manifest": ["currentModels": ["claudeAgent": stale, "codex": ["gpt-6.3-astra"]]]], manifest)
        let saved = [["provider": "codex", "model": "gpt-6.2-astra"],
                     ["provider": "claudeAgent", "model": "claude-opus-5-6"],
                     ["provider": "claudeAgent", "model": "my-custom-model"],
                     ["provider": "claudeAgent_work", "model": "claude-sonnet-5-5"]]
        try write(["favorites": saved], t3)
        let before = try Data(contentsOf: t3)
        XCTAssertThrowsError(try store.updateT3Favorites(fresh: [:], includeNewFamilies: true))
        let summary = try store.updateT3Favorites(fresh: ["claude": stale], includeNewFamilies: false)
        XCTAssertTrue(summary.contains("Skipped Codex"))
        XCTAssertEqual(try Data(contentsOf: t3), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        try write(["favorites": ["unrecognized"]], t3)
        XCTAssertThrowsError(try store.updateT3Favorites(fresh: ["claude": stale], includeNewFamilies: true))
    }

    func testAutomaticUpdatesWaitForNewVerifiedReleaseAndNeverAddUnstarredFamilies() throws {
        let newest = "claude-opus-5-7"
        let hidden = "claude-opus-5-8"
        let saved = [["provider": "claudeAgent", "model": models[0]],
                     ["provider": "claudeAgent", "model": models[1], "effort": "high"],
                     ["provider": "codex", "model": "gpt-6.2-astra"]]
        let prefs = ["claudeAgent": ["hiddenModels": [hidden]]]
        let initial: [String: Any] = ["favorites": saved, "providerModelPreferences": prefs,
                                      "defaultModelSelection": ["instanceId": "claudeAgent", "model": models[0]]]
        try write(initial, t3)
        try write(["manifest": ["currentModels": ["claudeAgent": models]]], manifest)
        let live = ["claude": models + [newest, hidden]]
        let before = try Data(contentsOf: t3)
        _ = try store.upgradeT3Favorites(fresh: live)
        XCTAssertEqual(try Data(contentsOf: t3), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        try write(["manifest": ["currentModels": ["claudeAgent": models + [newest, hidden]]]], manifest)
        _ = try store.upgradeT3Favorites(fresh: live)
        var expected = initial
        expected["favorites"] = [["provider": "claudeAgent", "model": newest, "effort": "high"], saved[2]]
        XCTAssertEqual(try document(t3), expected as NSDictionary)
        _ = try store.upgradeT3Favorites(fresh: live)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path).filter { $0.hasSuffix(".json") }.count, 1)
        try write(["favorites": []], t3)
        _ = try store.upgradeT3Favorites(fresh: live)
        XCTAssertEqual(try document(t3)["favorites"] as? [String], [])
    }

    func testExistingGatewaysDoNotOptInAndBadConfigurationIsRejected() throws {
        let old = try JSONDecoder().decode(ControlSnapshot.self, from: Data("{}".utf8))
        XCTAssertFalse(old.autoUpdateT3Favorites)
        let vault = try GatewayVault.rehearsal(home)
        let state = try vault.bootstrap(port: 0)
        XCTAssertFalse(ControlSnapshot(image: state).autoUpdateT3Favorites)
        XCTAssertThrowsError(try GatewayEditor.edit(.init(.configure, revision: state.revision,
                                                         fields: ["autoUpdateT3Favorites": "maybe"]), vault: vault))
        _ = try GatewayEditor.edit(.init(.configure, revision: state.revision, fields: ["autoUpdateT3Favorites": "true"]), vault: vault)
        XCTAssertTrue(ControlSnapshot(image: try vault.read()).autoUpdateT3Favorites)
        XCTAssertThrowsError(try GatewayEditor.edit(.init(.configure, revision: state.revision,
                                                         fields: ["autoUpdateT3Favorites": "false"]), vault: vault))
        XCTAssertTrue(try vault.read().autoUpdateT3Favorites == true)
    }

    func testCatalogRespectsAccountListsEvenAfterRefresh() throws {
        var image = GatewayImage()
        image.catalogModels = ["claude": models]
        image.accounts = [.init(id: "one", index: "1", name: "test", provider: .claude, models: [models[0]]),
                          .init(id: "two", index: "2", name: "test", provider: .claude, models: nil)]
        image.accounts[1].enabled = false
        let snapshot = ControlSnapshot(image: image)
        XCTAssertEqual(snapshot.claudeModels, [models[0]])
        XCTAssertEqual(try JSONDecoder().decode(ControlSnapshot.self, from: JSONEncoder().encode(snapshot)).claudeModels, [models[0]])
        image.accounts[1].enabled = true
        XCTAssertEqual(ControlSnapshot(image: image).claudeModels, models)
    }

    func testCatalogStartsImmediatelyRepeatsAndStopsOnCancellation() async {
        XCTAssertEqual(CatalogSchedule.interval, .seconds(21600))
        let task = Task {
            var count = 0
            await CatalogSchedule.run(interval: .milliseconds(2)) {
                count += 1
                if count == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return count
        }
        let count = await task.value
        XCTAssertEqual(count, 3)
    }
}
