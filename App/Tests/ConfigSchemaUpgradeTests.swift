import Foundation
import ResticStationCore
import Testing
@testable import Restic_Station

/// #161: the app never rewrites an older-schema `config.json` without the
/// user confirming it, and any migration this host writes stays visible
/// until acknowledged.
@Suite("Config schema upgrade is explicit in the app", .serialized)
@MainActor
struct ConfigSchemaUpgradeTests {
    private func legacyPaths(version: Int) throws -> (AppPaths, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("restic-station-schema-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root)
        try ConfigStore.makeEncoder().encode(AppConfig(version: version))
            .write(to: paths.configFile, options: .atomic)
        return (paths, root)
    }

    @Test("an older schema is read-only, and a plain reload does not rewrite it")
    func legacyIsReadOnlyUntilConfirmed() async throws {
        let (paths, root) = try legacyPaths(version: AppConfig.baselineVersion - 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: paths.configFile)

        let model = AppModel(paths: paths)
        await model.reloadConfigFromDisk()

        let offer = try #require(model.pendingSchemaUpgrade)
        #expect(offer.fromVersion == AppConfig.baselineVersion - 1)
        #expect(offer.toVersion == AppConfig.baselineVersion)
        #expect(try Data(contentsOf: paths.configFile) == before)
        #expect(!model.configChangedOnDisk)
        do {
            _ = try model.saveConfig(AppConfig(), ifUnchangedFrom: model.configFingerprint)
            Issue.record("saving an older-schema config must wait for the upgrade")
        } catch AppModelError.configUnreadable(let message) {
            #expect(message == offer.readOnlyReason)
        }
    }

    @Test("confirming upgrades the file, records it, and acknowledging clears the warning")
    func confirmRecordsAndAcknowledges() async throws {
        let from = AppConfig.baselineVersion - 1
        let (paths, root) = try legacyPaths(version: from)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = AppModel(paths: paths)
        await model.upgradeConfigSchema()

        #expect(model.pendingSchemaUpgrade == nil)
        #expect(try ConfigStore(paths: paths).reconciliationSnapshot().config.version == AppConfig.baselineVersion)
        #expect(FileManager.default.fileExists(atPath: paths.configBackupFile(fromVersion: from).path))
        let record = try #require(StateStore(paths: paths).readConfigMigration())
        #expect(record.fromVersion == from)
        #expect(record.toVersion == AppConfig.baselineVersion)
        #expect(record.needsAcknowledgement)

        model.stateWatcher.reloadNow()
        model.refresh()
        #expect(model.unacknowledgedConfigMigration?.fromVersion == from)
        #expect(model.appHealth == .warning || model.appHealth == .critical)

        model.acknowledgeConfigMigration()
        #expect(model.unacknowledgedConfigMigration == nil)
        #expect(StateStore(paths: paths).readConfigMigration()?.needsAcknowledgement == false)
    }

    @Test("a migration written by another process on this host is picked up")
    func helperMigrationIsNoticed() async throws {
        let (paths, root) = try legacyPaths(version: AppConfig.baselineVersion - 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(paths: paths)
        #expect(model.unacknowledgedConfigMigration == nil)

        // What a scheduled tick does: ConfigStore.load() migrates and records.
        _ = try ConfigStore(paths: paths).load()
        // The model follows the file on its own while an upgrade is pending.
        for _ in 0..<200 where model.pendingSchemaUpgrade != nil || model.unacknowledgedConfigMigration == nil {
            model.refresh()
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(model.unacknowledgedConfigMigration != nil)
        #expect(model.pendingSchemaUpgrade == nil)
        #expect(model.config.version == AppConfig.baselineVersion)
    }

    @Test("a pending offer follows the file when the helper migrates it in the background")
    func pendingOfferFollowsBackgroundMigration() async throws {
        let (paths, root) = try legacyPaths(version: AppConfig.baselineVersion - 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(paths: paths)
        model.start()
        defer { model.stop() }
        // Let start()'s own reload finish first, so only following the file
        // can clear the offer below.
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.pendingSchemaUpgrade != nil)

        _ = try ConfigStore(paths: paths).load()   // what a scheduled tick does
        for _ in 0..<200 where model.pendingSchemaUpgrade != nil {
            model.refresh()
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(model.pendingSchemaUpgrade == nil)
        #expect(model.config.version == AppConfig.baselineVersion)
        #expect(!model.configChangedOnDisk)
        #expect(model.unacknowledgedConfigMigration != nil)
    }

    @Test("a v6 config is editable without an upgrade, and a save writes it as v5")
    func retiredVersionIsEditable() async throws {
        let (paths, root) = try legacyPaths(version: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: paths.configFile)

        let model = AppModel(paths: paths)
        await model.reloadConfigFromDisk()
        #expect(model.pendingSchemaUpgrade == nil)
        #expect(!model.configChangedOnDisk)
        #expect(try Data(contentsOf: paths.configFile) == original)

        try model.updateConfig { $0.showMenuBarIcon.toggle() }

        #expect(model.config.version == 5)
        let saved = try ConfigStore(paths: paths).reconciliationSnapshot()
        #expect(saved.config == model.config)
        #expect(saved.fingerprint == model.configFingerprint)
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == original)
        #expect(StateStore(paths: paths).readConfigMigration() == nil)
    }

    @Test("a v6 migration warning ends once the file is written as v5")
    func warningEndsWhenTheVersionIsLowered() async throws {
        let (paths, root) = try legacyPaths(version: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        // What a build from `main` left on this Mac.
        try StateStore(paths: paths).writeConfigMigration(ConfigMigrationRecord(
            fromVersion: 5, toVersion: 6, migratedAt: Date(), process: "test", machineId: nil
        ))

        let model = AppModel(paths: paths)
        #expect(model.unacknowledgedConfigMigration != nil)

        try model.updateConfig { $0.showMenuBarIcon.toggle() }
        model.refresh()
        #expect(model.unacknowledgedConfigMigration == nil)
    }

    @Test("a warning raised from v4 stays, naming v5, when v6 is written as v5")
    func warningStaysForHostsThatReadOnlyV4() async throws {
        let (paths, root) = try legacyPaths(version: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        try StateStore(paths: paths).writeConfigMigration(ConfigMigrationRecord(
            fromVersion: 4, toVersion: 6, migratedAt: Date(), process: "test", machineId: nil
        ))

        let model = AppModel(paths: paths)
        try model.updateConfig { $0.showMenuBarIcon.toggle() }
        model.refresh()

        #expect(model.unacknowledgedConfigMigration?.fromVersion == 4)
        #expect(model.unacknowledgedConfigMigration?.toVersion == 5)

        model.acknowledgeConfigMigration()
        #expect(model.unacknowledgedConfigMigration == nil)
        let acknowledged = try #require(StateStore(paths: paths).readConfigMigration())
        #expect(!acknowledged.needsAcknowledgement)
        #expect(acknowledged.toVersion == 5, "the version the banner named, not the stored one")
    }

    @Test("a warning raised after the banner was drawn is not acknowledged with it")
    func newerWarningIsNotAcknowledged() async throws {
        let (paths, root) = try legacyPaths(version: 5)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = StateStore(paths: paths)
        func raise(at seconds: TimeInterval) throws {
            try state.writeConfigMigration(ConfigMigrationRecord(
                fromVersion: 4, toVersion: 5, migratedAt: Date(timeIntervalSince1970: seconds),
                process: "test", machineId: nil
            ))
        }
        try raise(at: 0)
        let model = AppModel(paths: paths)
        #expect(model.unacknowledgedConfigMigration != nil)

        try raise(at: 1)
        model.acknowledgeConfigMigration()
        #expect(state.readConfigMigration()?.needsAcknowledgement == true)
        #expect(model.unacknowledgedConfigMigration?.migratedAt == Date(timeIntervalSince1970: 1))
        #expect(model.migrationAcknowledgementError != nil, "the banner says why it is still there")

        model.acknowledgeConfigMigration()
        #expect(state.readConfigMigration()?.needsAcknowledgement == false)
        #expect(model.unacknowledgedConfigMigration == nil)
        #expect(model.migrationAcknowledgementError == nil)
    }

    @Test("a warning can be acknowledged while config.json is missing")
    func warningWithoutAConfigFile() async throws {
        let (paths, root) = try legacyPaths(version: 5)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: paths.configFile)
        try StateStore(paths: paths).writeConfigMigration(ConfigMigrationRecord(
            fromVersion: 4, toVersion: 6, migratedAt: Date(), process: "test", machineId: nil
        ))
        let model = AppModel(paths: paths)
        #expect(model.unacknowledgedConfigMigration != nil)

        model.acknowledgeConfigMigration()
        #expect(model.unacknowledgedConfigMigration == nil)
        #expect(model.migrationAcknowledgementError == nil)
    }

    @Test("the offer only exists for an older schema")
    func offerOnlyForOlderSchema() {
        #expect(SchemaUpgradeOffer(fileVersion: AppConfig.baselineVersion) == nil)
        #expect(SchemaUpgradeOffer(fileVersion: AppConfig.newestReadableVersion) == nil)
        let offer = SchemaUpgradeOffer(fileVersion: 3, current: 4)
        #expect(offer?.confirmationMessage.contains("backups stop") == true)
        #expect(offer?.confirmationMessage.contains("config.v3.backup.json") == true)
    }
}
