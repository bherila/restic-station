import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
@testable import ResticStationCore

/// A config is written at the lowest schema version that covers what is in
/// it, whatever version it was read at (`docs/data-model.md` §Versioning &
/// migration). Literal version numbers on purpose: 5 is what every released
/// host reads, and 6 is retired.
@Suite struct ConfigVersionTests {
    private func makeStore(
        _ versions: ConfigStore.VersionPolicy = .current
    ) throws -> (store: ConfigStore, paths: AppPaths, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("restic-station-version-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(root: root)
        try paths.ensureDirectories()
        try MachineStore(paths: paths, environment: [:]).save(MachineConfig(machineId: "studio-mac"))
        return (ConfigStore(paths: paths, versions: versions), paths, {
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func config(version: Int, named name: String = "Projects") -> AppConfig {
        AppConfig(version: version, sets: [
            BackupSet(
                id: UUID(), name: name, sources: ["/src"], schedule: .daily(hour: 3, minute: 0),
                destinations: [Destination(id: UUID(), label: "Primary", repoURL: "/repo", isPrimary: true)]
            ),
        ])
    }

    /// A v6 file as a build from `main` wrote it, with a `syncFolders` key
    /// that no `AppConfig` field reads any more.
    private func v6Bytes(_ config: AppConfig, marker: String = "photos") throws -> Data {
        let encoded = try ConfigStore.makeEncoder().encode(config)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var sets = try #require(object["sets"] as? [[String: Any]])
        sets[0]["syncFolders"] = [["localPath": "/src/\(marker)"]]
        object["sets"] = sets
        object["version"] = 6
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
    }

    private func onDiskVersion(_ paths: AppPaths) throws -> Int {
        try ConfigStore.makeDecoder().decode(AppConfig.self, from: Data(contentsOf: paths.configFile)).version
    }

    private func versionBackups(_ paths: AppPaths) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: paths.root.path)
            .filter { $0.hasPrefix("config.v") }.sorted()
    }

    // MARK: - What is written

    @Test func everyConfigIsWrittenAsV5AndTheRetiredVersionNever() throws {
        #expect(AppConfig().version == 5)
        #expect(AppConfig.newestReadableVersion == 6)
        #expect(AppConfig.retiredVersions == [6])

        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        for version in 1...6 {
            try store.save(config(version: version))
            #expect(try onDiskVersion(paths) == 5)
        }
        #expect(try versionBackups(paths) == [], "no save changed the version of the file")
    }

    // MARK: - Retired v6

    @Test func noLoadRewritesAV6File() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let original = try v6Bytes(config(version: 6))
        try original.write(to: paths.configFile)

        #expect(try store.load(.migrating).version == 6)
        #expect(try store.load(.inspecting).version == 6)
        #expect(try store.snapshot().fingerprint == SHA256Digest.hex(original))
        let inspection = try store.inspect()
        #expect(!inspection.migrationPending)
        #expect(inspection.pendingMigrationWarning == nil)

        #expect(try Data(contentsOf: paths.configFile) == original)
        #expect(try versionBackups(paths) == [])
        #expect(StateStore(paths: paths).readConfigMigration() == nil)
    }

    @Test(arguments: [false, true])
    func theNextSaveWritesV5AndKeepsTheV6Bytes(comparingRevision: Bool) throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let original = try v6Bytes(config(version: 6))
        try original.write(to: paths.configFile)

        var edited = try store.load()
        edited.showMenuBarIcon.toggle()
        if comparingRevision {
            let installed = try store.save(edited, ifUnchangedFrom: SHA256Digest.hex(original))
            #expect(installed == (try store.currentFileFingerprint()))
        } else {
            try store.save(edited)
        }

        #expect(try onDiskVersion(paths) == 5)
        #expect(try store.load() == store.asWritten(edited))
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == original)
        #expect(try versionBackups(paths) == ["config.v6.backup.json"])
        #expect(StateStore(paths: paths).readConfigMigration() == nil, "no other host has to change")

        // The file is v5 now, so a later save leaves the backup as it is.
        edited.showMenuBarIcon.toggle()
        try store.save(edited)
        #expect(try versionBackups(paths) == ["config.v6.backup.json"])
    }

    @Test func rewritingAtTheRequiredVersionIsTheSameSaveWithoutAnEdit() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        #expect(try store.rewriteAtRequiredVersion()?.backup == nil, "an absent file is not created")
        #expect(!FileManager.default.fileExists(atPath: paths.configFile.path))

        let source = config(version: 6)
        let original = try v6Bytes(source)
        try original.write(to: paths.configFile)

        let replaced = try #require(try store.rewriteAtRequiredVersion())

        #expect(replaced.fromVersion == 6)
        #expect(replaced.backup == paths.configBackupFile(fromVersion: 6))
        #expect(try store.load() == store.asWritten(source))
        #expect(try onDiskVersion(paths) == 5)
        #expect(try store.rewriteAtRequiredVersion()?.backup == nil)
    }

    /// The path v0.1.1 and v0.1.2 configs take.
    @Test func upgradingAnOlderFileNamesTheBackupThatHoldsItsBytes() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let original = try ConfigStore.makeEncoder().encode(config(version: 4))
        try original.write(to: paths.configFile)
        try original.prefix(20).write(to: paths.configBackupFile(fromVersion: 4))

        let replaced = try #require(try store.rewriteAtRequiredVersion())

        #expect(replaced.fromVersion == 4)
        #expect(replaced.backup == paths.configBackupFile(fromVersion: 4, copy: 2))
        #expect(try Data(contentsOf: replaced.backup) == original)
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 4)) == original.prefix(20))
        #expect(try onDiskVersion(paths) == 5)
    }

    @Test func onlyAFileNewerThanItsContentsNeedIsNoted() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        #expect(try store.inspect().loweringNote == nil)
        for version in 1...6 {
            try ConfigStore.makeEncoder().encode(config(version: version)).write(to: paths.configFile)
            let note = try store.inspect().loweringNote
            #expect((note != nil) == (version == 6))
            #expect(note?.contains("config upgrade") ?? true)
        }
    }

    /// A build from `main` sharing the file turns v5 back into v6, so a
    /// second change of version can meet the first one's backup.
    @Test func anExistingBackupIsNeverOverwrittenNorTakenForOtherBytes() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let source = config(version: 6)
        let first = try v6Bytes(source, marker: "first")
        let second = try v6Bytes(source, marker: "second")

        for original in [first, second, first, second] {
            try original.write(to: paths.configFile)
            try store.save(source)
            #expect(try onDiskVersion(paths) == 5)
        }

        #expect(try versionBackups(paths) == ["config.v6.backup-2.json", "config.v6.backup.json"])
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == first)
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6, copy: 2)) == second)
    }

    /// Every sync of the v6 → v5 save in turn: backup, its directory, the
    /// temp file, the config's directory. What is on disk after a failure is
    /// what a crash there leaves.
    @Test(arguments: 1...4)
    func aFailureAtAnyStepLosesNothing(failingSync: Int) throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let source = config(version: 6)
        let original = try v6Bytes(source)
        try original.write(to: paths.configFile)
        let probe = DurableFileTests.SyncProbe(failing: [failingSync])

        let save = { try DurableFile.$sync.withValue(probe.hook) { try store.save(source) } }
        if failingSync < 4 {
            #expect(throws: LockFailure.self) { try save() }
            #expect(try Data(contentsOf: paths.configFile) == original)
        } else {
            // After the rename nothing throws (`DurableFile`).
            try save()
            #expect(try onDiskVersion(paths) == 5)
        }
        #expect(probe.calls == failingSync, "the save has exactly the four steps")

        try store.save(source)
        #expect(try onDiskVersion(paths) == 5)
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == original)
        #expect(try versionBackups(paths) == ["config.v6.backup.json"])
    }

    /// `config upgrade` run several times at once: one writes the file, and
    /// the others find it done rather than losing to the one that did.
    @Test func upgradesAtTheSameTimeAllSucceedAndOneWrites() async throws {
        for _ in 0..<5 {
            let (store, paths, cleanup) = try makeStore()
            defer { cleanup() }
            let original = try v6Bytes(config(version: 6))
            try original.write(to: paths.configFile)

            let wrote = await withTaskGroup(of: Result<Bool, any Error>.self) { group in
                for _ in 0..<4 {
                    group.addTask { Result { try store.rewriteAtRequiredVersion() != nil } }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }

            #expect(try wrote.map { try $0.get() }.filter { $0 }.count == 1)
            #expect(try onDiskVersion(paths) == 5)
            #expect(try versionBackups(paths) == ["config.v6.backup.json"])
            #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == original)
        }
    }

    /// A crash while the backup itself was being written leaves part of it
    /// under the final name.
    @Test func aBackupCutShortByACrashIsNotTrusted() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let source = config(version: 6)
        let original = try v6Bytes(source)
        try original.write(to: paths.configFile)
        try original.prefix(20).write(to: paths.configBackupFile(fromVersion: 6))

        try store.save(source)

        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6)) == original.prefix(20))
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 6, copy: 2)) == original)
    }

    @Test func aStaleEditIsRefusedAndBacksUpNothing() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let source = config(version: 6)
        try v6Bytes(source, marker: "reviewed").write(to: paths.configFile)
        let reviewed = try store.currentFileFingerprint()
        let replacement = try v6Bytes(source, marker: "replacement")
        try replacement.write(to: paths.configFile)

        #expect(throws: ConfigStoreError.changedOnDisk) {
            try store.save(source, ifUnchangedFrom: reviewed)
        }

        #expect(try Data(contentsOf: paths.configFile) == replacement)
        #expect(try versionBackups(paths) == [])
    }

    /// A confirmation binds the version along with everything else, so one
    /// given for the v6 file is refused, not reused, once it is written as v5.
    @Test func aPurgeConfirmationDoesNotOutliveTheChangeOfVersion() throws {
        let (store, _, cleanup) = try makeStore()
        defer { cleanup() }
        let reviewed = config(version: 6)
        #expect(
            try PreviewTokenStore.purgeFingerprint(reviewed, executableIdentity: "restic")
                != PreviewTokenStore.purgeFingerprint(store.asWritten(reviewed), executableIdentity: "restic")
        )
    }

    // MARK: - Newer than this build reads

    @Test func aNewerFileIsRefusedAndKept() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let newer = try ConfigStore.makeEncoder().encode(config(version: 7))
        try newer.write(to: paths.configFile)
        let refusal = ConfigError.newerVersion(found: 7, supported: 6)

        #expect(throws: refusal) { try store.load(.migrating) }
        #expect(throws: refusal) { try store.load(.inspecting) }
        #expect(throws: refusal) { try store.snapshot() }
        #expect(throws: refusal) { try store.reconciliationSnapshot() }
        #expect(throws: refusal) { try store.rewriteAtRequiredVersion() }

        #expect(try Data(contentsOf: paths.configFile) == newer)
        #expect(try versionBackups(paths) == [])
    }

    // MARK: - A future version, through the test seam

    /// A build in which a set named "needs 7" uses a feature v6 readers lack.
    private static let future = ConfigStore.VersionPolicy(
        newestReadable: 7,
        required: { $0.sets.contains { $0.name == "needs 7" } ? 7 : $0.requiredVersion }
    )

    @Test func onlyAConfigThatUsesTheFeatureIsWrittenAtItsVersion() throws {
        let (store, paths, cleanup) = try makeStore(Self.future)
        defer { cleanup() }
        let today = ConfigStore(paths: paths)
        let without = config(version: 5)

        try store.save(without)
        _ = try store.load()
        #expect(try onDiskVersion(paths) == 5)
        #expect(try today.load() == without, "updating changes nothing for hosts on today's build")
        #expect(StateStore(paths: paths).readConfigMigration() == nil)

        let v5Bytes = try Data(contentsOf: paths.configFile)
        let using = config(version: 5, named: "needs 7")
        let fingerprint = try store.save(using, ifUnchangedFrom: SHA256Digest.hex(v5Bytes))

        #expect(try onDiskVersion(paths) == 7)
        #expect(try store.load() == store.asWritten(using))
        #expect(try store.currentFileFingerprint() == fingerprint, "loading it rewrites nothing")
        #expect(try Data(contentsOf: paths.configBackupFile(fromVersion: 5)) == v5Bytes)
        #expect(throws: ConfigError.newerVersion(found: 7, supported: 6)) { try today.load() }
        // Now, and only now, every host has to be upgraded.
        let record = try #require(StateStore(paths: paths).readConfigMigration())
        #expect(record.fromVersion == 5)
        #expect(record.toVersion == 7)
        #expect(record.needsAcknowledgement)
        #expect(record.current(forFileAt: 7) == record)

        // Removing the feature lets those hosts back in, and ends the warning.
        try store.save(without)
        #expect(try today.load() == without)
        #expect(record.current(forFileAt: try onDiskVersion(paths)) == nil)
        #expect(StateStore(paths: paths).readConfigMigration() == record, "lowering records nothing")
    }

    // MARK: - The fleet warning

    /// A tick of a build from `main` raised a v4 file to v6. Written as v5, it
    /// still locks out the hosts that read only v4.
    @Test func aWarningFromV4HoldsWhileTheFileIsAboveV4() throws {
        let record = ConfigMigrationRecord(
            fromVersion: 4, toVersion: 6, migratedAt: Date(), process: "test", machineId: nil
        )
        #expect(record.current(forFileAt: nil) == record)
        #expect(record.current(forFileAt: 6) == record)
        #expect(record.current(forFileAt: 7)?.toVersion == 7)
        let lowered = try #require(record.current(forFileAt: 5))
        #expect(lowered.fromVersion == 4)
        #expect(lowered.toVersion == 5)
        #expect(record.current(forFileAt: 4) == nil)

        var acknowledged = record
        acknowledged.acknowledgedAt = Date()
        #expect(acknowledged.current(forFileAt: 7)?.toVersion == 6, "nobody acknowledged v7")
        #expect(acknowledged.current(forFileAt: 4) == nil)
    }

    /// v4 to v6, and since written as v5: what the operator is shown, and so
    /// acknowledges, is v5.
    @Test func anAcknowledgementIsOfTheVersionTheFileHas() throws {
        let (_, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let state = StateStore(paths: paths)
        #expect(try state.acknowledgeConfigMigration(forFileAt: 5) == nil)
        let record = ConfigMigrationRecord(
            fromVersion: 4, toVersion: 6, migratedAt: Date(timeIntervalSince1970: 0), process: "test", machineId: nil
        )
        try state.writeConfigMigration(record)

        #expect(try state.acknowledgeConfigMigration(forFileAt: 4) == nil, "the record no longer holds")
        #expect(state.readConfigMigration() == record)

        let date = Date(timeIntervalSince1970: 1)
        let acknowledged = try #require(try state.acknowledgeConfigMigration(forFileAt: 5, at: date))
        #expect(acknowledged.fromVersion == 4)
        #expect(acknowledged.toVersion == 5)
        #expect(acknowledged.acknowledgedAt == date)
        #expect(state.readConfigMigration() == acknowledged)
        #expect(state.readConfigMigration()?.current(forFileAt: 5) == acknowledged)

        // The version is not known: the record as it was written.
        try state.writeConfigMigration(record)
        #expect(try state.acknowledgeConfigMigration(forFileAt: nil)?.toVersion == 6)
    }

    /// The banner says v5 to v7. By the time it is answered, another process
    /// has written something else.
    @Test func onlyTheWarningThatWasShownIsAcknowledged() throws {
        let (store, paths, cleanup) = try makeStore(Self.future)
        defer { cleanup() }
        let state = StateStore(paths: paths)
        try store.save(config(version: 5, named: "needs 7"))
        func record(from: Int = 5, to: Int = 7, at seconds: TimeInterval = 0) -> ConfigMigrationRecord {
            ConfigMigrationRecord(
                fromVersion: from, toVersion: to, migratedAt: Date(timeIntervalSince1970: seconds),
                process: "test", machineId: nil
            )
        }
        try state.writeConfigMigration(record())
        for (what, shown) in [
            ("a later raise", record(at: 1)),
            ("other hosts", record(from: 6)),
            ("a newer version than the one shown", record(to: 6)),
        ] {
            #expect(throws: ConfigStoreError.migrationWarningChanged, "\(what)") {
                try store.acknowledgeMigration(shown: shown)
            }
            #expect(state.readConfigMigration() == record(), "\(what)")
        }

        let date = Date(timeIntervalSince1970: 2)
        #expect(try store.acknowledgeMigration(shown: record(), at: date)?.acknowledgedAt == date)
        #expect(state.readConfigMigration()?.needsAcknowledgement == false)

        // Written lower since it was shown: that asks nothing more of a host.
        try state.writeConfigMigration(record(from: 4))
        try store.save(config(version: 5))
        #expect(try store.acknowledgeMigration(shown: record(from: 4))?.toVersion == 5)
        #expect(state.readConfigMigration()?.toVersion == 5)

        // The app reads a missing file as an empty v5 config, so that is
        // what it shows, and what it must be able to clear.
        try state.writeConfigMigration(record(from: 4))
        try FileManager.default.removeItem(at: paths.configFile)
        let shown = try #require(record(from: 4).current(forFileAt: AppConfig().version))
        #expect(shown.toVersion == 5)
        #expect(try store.acknowledgeMigration(shown: shown)?.needsAcknowledgement == false)
        #expect(state.readConfigMigration()?.needsAcknowledgement == false)
    }

    /// The command shows nothing first, so it answers what was there when it
    /// started, not what arrives while it waits for the lock.
    @Test func aRaiseDuringTheWaitIsNotAcknowledged() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let state = StateStore(paths: paths)
        try store.save(config(version: 5))
        func record(at seconds: TimeInterval) -> ConfigMigrationRecord {
            ConfigMigrationRecord(
                fromVersion: 4, toVersion: 5, migratedAt: Date(timeIntervalSince1970: seconds),
                process: "test", machineId: nil
            )
        }
        try state.writeConfigMigration(record(at: 0))
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root)
        guard case .acquired = lock.acquire() else {
            Issue.record("could not take the config lock")
            return
        }
        var pauses = 0
        #expect(throws: ConfigStoreError.migrationWarningChanged) {
            try store.acknowledgeMigration(shown: nil, waitingUpTo: .seconds(600), at: Date()) {
                pauses += 1
                try state.writeConfigMigration(record(at: 1))
                lock.release()
            }
        }
        #expect(pauses == 1)
        #expect(state.readConfigMigration() == record(at: 1))
    }

    /// Without the lock, an acknowledgement could read the old record, wait
    /// while a raise writes a new one, and put the old one back over it.
    @Test func anAcknowledgementWaitsForWhoeverIsChangingTheConfig() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let state = StateStore(paths: paths)
        try store.save(config(version: 5))
        let record = ConfigMigrationRecord(
            fromVersion: 4, toVersion: 5, migratedAt: Date(timeIntervalSince1970: 0), process: "test", machineId: nil
        )
        try state.writeConfigMigration(record)
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root)
        guard case .acquired = lock.acquire() else {
            Issue.record("could not take the config lock")
            return
        }

        let busy = ConfigStoreError.writeLockBusy(path: paths.configLockFile.path)
        #expect(throws: busy) { try store.acknowledgeMigration() }
        let clock = ContinuousClock()
        let started = clock.now
        #expect(throws: busy) { try store.acknowledgeMigration(waitingUpTo: .milliseconds(200)) }
        #expect(clock.now - started >= .milliseconds(200), "it waits before it gives up")
        #expect(state.readConfigMigration() == record)

        lock.release()
        #expect(try store.acknowledgeMigration()?.needsAcknowledgement == false)
        // An unreadable config does not stop it.
        try state.writeConfigMigration(record)
        try Data("{".utf8).write(to: paths.configFile)
        #expect(try store.acknowledgeMigration()?.toVersion == 5)
    }

    @Test func anUpgradeWithoutAUsableLockSaysWhy() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let old = try ConfigStore.makeEncoder().encode(config(version: 4))
        try old.write(to: paths.configFile)
        try? FileManager.default.removeItem(at: paths.configLockFile)
        try FileManager.default.createDirectory(at: paths.configLockFile, withIntermediateDirectories: false)

        do {
            _ = try store.rewriteAtRequiredVersion()
            Issue.record("expected the lock to be the reason")
        } catch ConfigStoreError.writeLockUnusable {}
        let state = StateStore(paths: paths)
        let record = ConfigMigrationRecord(
            fromVersion: 3, toVersion: 4, migratedAt: Date(timeIntervalSince1970: 0), process: "test", machineId: nil
        )
        try state.writeConfigMigration(record)
        do {
            try store.acknowledgeMigration()
            Issue.record("acknowledged without the lock")
        } catch ConfigStoreError.writeLockUnusable {}
        #expect(state.readConfigMigration() == record)
        #expect(try Data(contentsOf: paths.configFile) == old)
        #expect(try store.load().version == 4, "backups still read it")
    }

    /// The other reason a load does not migrate: the lock is fine, and
    /// another data directory is not.
    @Test func anUpgradeWithAnUnusableDataDirectorySaysWhy() throws {
        let (store, paths, cleanup) = try makeStore()
        defer { cleanup() }
        let old = try ConfigStore.makeEncoder().encode(config(version: 4))
        try old.write(to: paths.configFile)
        try FileManager.default.removeItem(at: paths.stateDir)
        try Data().write(to: paths.stateDir)

        #expect(throws: (any Error).self) { try store.rewriteAtRequiredVersion() }
        #expect(try Data(contentsOf: paths.configFile) == old)
    }

    @Test func raisingAgainKeepsTheHostsAnUnacknowledgedWarningIsAbout() throws {
        let (store, paths, cleanup) = try makeStore(Self.future)
        defer { cleanup() }
        let state = StateStore(paths: paths)
        try ConfigStore.makeEncoder().encode(config(version: 4)).write(to: paths.configFile)

        _ = try store.load()
        #expect(state.readConfigMigration()?.fromVersion == 4)
        try store.save(config(version: 5, named: "needs 7"))
        #expect(state.readConfigMigration()?.fromVersion == 4)
        #expect(state.readConfigMigration()?.toVersion == 7)

        // Turning the feature off lets v5 hosts back in, not v4 ones.
        try store.save(config(version: 5))
        let left = try #require(state.readConfigMigration()?.current(forFileAt: try onDiskVersion(paths)))
        #expect(left.fromVersion == 4)
        #expect(left.toVersion == 5)

        // Once somebody says every host was upgraded, that is over.
        #expect(try state.acknowledgeConfigMigration(forFileAt: try onDiskVersion(paths))?.toVersion == 5)
        try store.save(config(version: 5, named: "needs 7"))
        #expect(state.readConfigMigration()?.fromVersion == 5)
        #expect(state.readConfigMigration()?.needsAcknowledgement == true)
    }

    /// The record has to be on disk before the file it is about: a crash
    /// between the two must not leave a raised file that nothing warns about.
    @Test(arguments: [false, true])
    func theWarningIsRecordedBeforeTheFileIsRaised(migrating: Bool) throws {
        let (store, paths, cleanup) = try makeStore(Self.future)
        defer { cleanup() }
        let from = migrating ? 4 : 5
        try ConfigStore.makeEncoder().encode(config(version: from)).write(to: paths.configFile)
        let recordedWhenRaised = Box<Bool?>(nil)

        try DurableFile.$sync.withValue({ descriptor in
            // The first sync that sees the raised file.
            if recordedWhenRaised.value == nil, (try? self.onDiskVersion(paths)) != from {
                let record = StateStore(paths: paths).readConfigMigration()
                recordedWhenRaised.value = record?.fromVersion == from
            }
            return fsync(descriptor)
        }) {
            if migrating {
                _ = try store.load()
            } else {
                try store.save(config(version: 5, named: "needs 7"))
            }
        }

        #expect(recordedWhenRaised.value == true)
    }

    /// Syncs of a raising save: backup, its directory, record, its directory,
    /// then the config.
    @Test func aRaiseThatNeverHappenedLeavesNoWarningAndNoLostOne() throws {
        let (store, paths, cleanup) = try makeStore(Self.future)
        defer { cleanup() }
        let state = StateStore(paths: paths)
        let original = try ConfigStore.makeEncoder().encode(config(version: 5))
        try original.write(to: paths.configFile)
        func failToRaise(atSync failing: Int) {
            #expect(throws: LockFailure.self) {
                try DurableFile.$sync.withValue(DurableFileTests.SyncProbe(failing: [failing]).hook) {
                    try store.save(config(version: 5, named: "needs 7"))
                }
            }
        }

        failToRaise(atSync: 5)
        #expect(try Data(contentsOf: paths.configFile) == original)
        #expect(state.readConfigMigration() == nil)

        let earlier = ConfigMigrationRecord(
            fromVersion: 3, toVersion: 5, migratedAt: Date(timeIntervalSince1970: 0), process: "test",
            machineId: nil, acknowledgedAt: Date(timeIntervalSince1970: 1)
        )
        try state.writeConfigMigration(earlier)
        failToRaise(atSync: 4) // the backup is there already, and only its directory is synced
        #expect(state.readConfigMigration() == earlier)
    }
}
