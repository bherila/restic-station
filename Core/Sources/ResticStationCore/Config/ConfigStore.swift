import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Loads and atomically persists `config.json` at the location described by
/// an `AppPaths`. No caching — callers hold the decoded `AppConfig` value
/// and pass it back in to `save(_:)`.
public struct ConfigStore: Sendable {
    public let paths: AppPaths

    /// Collaborator for the migration step that leaves
    /// `config.json`: relocating `resticPath` into `machine.json`. Held
    /// rather than constructed per call so the store stays a value with a
    /// single `paths` source of truth.
    ///
    /// Deliberately the **persistent-identity** store: migration does a
    /// load-mutate-save round trip on `machine.json`, and going through the
    /// override-aware store would write back whatever
    /// `RESTIC_STATION_MACHINE_ID` happened to say, permanently rebinding
    /// the host to a temporary profile. Migration only cares about
    /// `resticPath`; the id it round-trips must be the one already on disk.
    private let machineStore: MachineStore

    /// Which versions this store reads, and which one it writes a config at.
    /// Only tests pass anything but `.current`, to prove that a feature that
    /// needs a newer version works before there is one.
    struct VersionPolicy: Sendable {
        var newestReadable: Int
        var required: @Sendable (AppConfig) -> Int

        static let current = VersionPolicy(
            newestReadable: AppConfig.newestReadableVersion,
            required: { $0.requiredVersion }
        )
    }

    private let versions: VersionPolicy

    public init(paths: AppPaths) {
        self.init(paths: paths, versions: .current)
    }

    init(paths: AppPaths, versions: VersionPolicy) {
        self.paths = paths
        self.machineStore = MachineStore.persistentIdentity(paths: paths)
        self.versions = versions
    }

    /// `config` with the version a save writes it at, whatever version it was
    /// read with.
    public func asWritten(_ config: AppConfig) -> AppConfig {
        var written = config
        written.version = versions.required(config)
        return written
    }

    private func requireReadable(_ config: AppConfig) throws {
        guard config.version <= versions.newestReadable else {
            throw ConfigError.newerVersion(found: config.version, supported: versions.newestReadable)
        }
    }

    /// The temp file `save(_:)` writes before `rename(2)`-ing it over
    /// `configFile`. Fixed (not randomized) so a crash between the write
    /// and the rename leaves a deterministic, recognizable leftover that
    /// the next `save(_:)` simply overwrites.
    var tempConfigFile: URL {
        paths.configFile.deletingLastPathComponent()
            .appendingPathComponent(paths.configFile.lastPathComponent + ".tmp", isDirectory: false)
    }

    /// One read of `config.json`: the bytes, their fingerprint, and the
    /// configuration decoded **from those same bytes**.
    ///
    /// `load()` followed by `fileFingerprint()` is two reads, so the decoded
    /// value and the hashed value are not guaranteed to be the same snapshot
    /// — a file replaced between them yields a configuration that does not
    /// correspond to the fingerprint a destructive confirmation is checked
    /// against. This closes that window.
    ///
    /// A migration rewrites the file, so when one happens the snapshot is
    /// retaken over the post-migration bytes. Migration is one-way and
    /// terminates, so the retry cannot loop.
    public func snapshot() throws -> ConfigSnapshot {
        try withConfigReadLock { migrationAllowed in
            try snapshotLocked(migrationAllowed: migrationAllowed)
        }
    }

    /// ``snapshot()`` for a reader that must not upgrade an older file.
    func snapshotWithoutMigrating() throws -> ConfigSnapshot {
        try withConfigReadLock { _ in try snapshotLocked(migrationAllowed: false) }
    }

    /// Main-actor clients use this form so lock contention waits on a worker
    /// rather than freezing the UI for the read lock's bounded retry period.
    public func snapshotAsync() async throws -> ConfigSnapshot {
        try await Task.detached { try snapshot() }.value
    }

    /// Re-reads the live revision away from an actor that must remain
    /// responsive. Unlike ``fileFingerprint()``, failures are preserved;
    /// unlike calling ``currentFileFingerprint()`` on the caller, ordinary
    /// writer contention cannot block that caller's executor.
    public func currentFileFingerprintAsync() async throws -> String {
        try await Task.detached { try currentFileFingerprint() }.value
    }

    /// Recovery-only read after an atomic replacement has already reported
    /// an uncertain outcome. It deliberately does not acquire config.lock:
    /// callers need an immediate best-effort classification, never a
    /// 60-second wait on the UI actor. Atomic replacement means one read sees
    /// one whole file; a concurrent raw/invalid write simply decodes as
    /// unreadable and remains uncertain.
    public func reconciliationSnapshot() throws -> ConfigSnapshot {
        try snapshotLocked(migrationAllowed: false)
    }

    private func snapshotLocked(migrationAllowed: Bool) throws -> ConfigSnapshot {
        guard let bytes = try readConfigBytes() else {
            return ConfigSnapshot(bytes: Data(), fingerprint: "absent", config: AppConfig())
        }
        let decoded = try Self.makeDecoder().decode(AppConfig.self, from: bytes)
        try requireReadable(decoded)
        try decoded.validate()
        guard decoded.version >= AppConfig.baselineVersion else {
            guard migrationAllowed else {
                return ConfigSnapshot(
                    bytes: bytes,
                    fingerprint: SHA256Digest.hex(bytes),
                    config: decoded
                )
            }
            _ = try loadLocked(migrationAllowed: true)   // migrates and rewrites under this lock
            return try snapshotAfterMigration()
        }
        return ConfigSnapshot(bytes: bytes, fingerprint: SHA256Digest.hex(bytes), config: decoded)
    }

    private func snapshotAfterMigration() throws -> ConfigSnapshot {
        guard let bytes = try readConfigBytes() else {
            return ConfigSnapshot(bytes: Data(), fingerprint: "absent", config: AppConfig())
        }
        let decoded = try Self.makeDecoder().decode(AppConfig.self, from: bytes)
        try decoded.validate()
        return ConfigSnapshot(bytes: bytes, fingerprint: SHA256Digest.hex(bytes), config: decoded)
    }

    /// Fingerprint of `machine.json`'s bytes. It is not part of
    /// `config.json`, but it decides machine identity, which overrides apply,
    /// which destinations are enabled here, and the restic path — so a
    /// destructive confirmation that binds only the shared config can still
    /// be honoured against a materially different effective set.
    public func machineFileFingerprint() -> String {
        guard let data = try? Data(contentsOf: paths.machineFile) else { return "absent" }
        return SHA256Digest.hex(data)
    }

    /// A fingerprint of `config.json` **as bytes on disk**, for binding a
    /// destructive confirmation to the configuration the operator reviewed.
    ///
    /// Deliberately hashes the file rather than a decoded `AppConfig`: the
    /// app and the helper are separate processes that resolve and migrate
    /// config differently, so hashing decoded objects would make them
    /// disagree and refuse legitimate operations. The bytes are the one
    /// thing both sides see identically.
    ///
    /// A missing file is a valid, empty configuration (see ``load()``), so
    /// it fingerprints as a fixed sentinel rather than failing.
    public func fileFingerprint() -> String {
        (try? currentFileFingerprint()) ?? "unreadable"
    }

    /// The exact on-disk revision used by compare-and-swap saves. Unlike the
    /// convenience ``fileFingerprint()``, an unreadable existing file throws
    /// rather than being collapsed into the same sentinel as absence.
    public func currentFileFingerprint() throws -> String {
        guard let data = try readConfigBytes() else { return "absent" }
        return SHA256Digest.hex(data)
    }

    /// Missing file → default empty config. Version newer than this build
    /// supports → `ConfigError.newerVersion`. Otherwise decodes, validates
    /// (`AppConfig.validate()` is called on every load) and, for a file below
    /// the baseline version, migrates — see ``migrateToCurrentVersion(_:original:)``.
    ///
    /// The returned config still carries every `machines` override key: it
    /// is the *shared*, machine-agnostic view. Call
    /// `AppConfig.resolved(for:)` to get the effective one for this host.
    public func load() throws -> AppConfig {
        try withConfigReadLock { migrationAllowed in
            try loadLocked(migrationAllowed: migrationAllowed).config
        }
    }

    /// How a load treats a `config.json` written by an older schema (#191).
    public enum Access: Sendable {
        /// Migrate the file and rewrite it, after backing it up. What every
        /// load did before #191; still right for anything that runs backups
        /// or changes configuration.
        case migrating
        /// Convert an older file in memory only, with nothing written: not
        /// `config.json`, its migration backup, `machine.json` or the
        /// migration record. For commands that only inspect. In a shared
        /// config, the rewrite is a fleet event (`docs/data-model.md`
        /// §Versioning), and looking must not cause it.
        case inspecting
    }

    /// ``load()`` for `.migrating`; ``inspect()``'s configuration for
    /// `.inspecting`.
    public func load(_ access: Access) throws -> AppConfig {
        switch access {
        case .migrating: return try load()
        case .inspecting: return try inspect().config
        }
    }

    /// The configuration as an inspecting command sees it, and the schema
    /// version the file on disk was written with.
    ///
    /// The same checks as ``load()``: a newer schema is
    /// `ConfigError.newerVersion`, and the file is validated at its own
    /// version. A file below the baseline version is then converted with
    /// ``asWritten(_:)``. That is the whole in-memory effect of every
    /// migration step so far, since each is a pure version bump. The one
    /// value a real migration moves, a deprecated top-level `resticPath`, is
    /// left in place, where it is still read as the fallback when
    /// `machine.json` has none.
    ///
    /// Taken under the config read lock, like ``load()``, so it never sees
    /// a Darwin exchange candidate between swap and rollback.
    public func inspect() throws -> ConfigInspection {
        try withConfigReadLock { _ in
            guard let bytes = try readConfigBytes() else {
                return ConfigInspection(config: AppConfig(), onDiskVersion: nil)
            }
            let decoded = try Self.makeDecoder().decode(AppConfig.self, from: bytes)
            try requireReadable(decoded)
            try decoded.validate()
            guard decoded.version < AppConfig.baselineVersion else {
                return ConfigInspection(config: decoded, onDiskVersion: decoded.version)
            }
            return ConfigInspection(config: asWritten(decoded), onDiskVersion: decoded.version)
        }
    }

    /// The read/validate/migrate body. A usable `config.lock` lets the caller
    /// pass `migrationAllowed: true`; otherwise this remains a read-only load
    /// of the original schema. Keeping migrations and ordinary readers on the
    /// same lock as writers means a rejected Darwin exchange can never expose
    /// its candidate to a helper between swap and rollback.
    ///
    /// `replaced` is what a persisted migration replaced; `nil` when the file
    /// was left as it is.
    private func loadLocked(migrationAllowed: Bool) throws -> (config: AppConfig, replaced: ReplacedVersion?) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: paths.configFile.path) else {
            return (AppConfig(), nil)
        }

        let data = try Data(contentsOf: paths.configFile)
        let config = try Self.makeDecoder().decode(AppConfig.self, from: data)

        try requireReadable(config)

        // Validate the file as it was written, before migrating: a config
        // that is not valid at its own version is a hard error, and must not
        // cause a backup file or a rewritten config.json to be produced.
        try config.validate()

        // A file at or above the baseline version is never rewritten by a
        // load, a retired version included; the next save writes it at the
        // version it requires.
        guard config.version < AppConfig.baselineVersion else {
            return (config, nil)
        }
        guard migrationAllowed else { return (config, nil) }
        let migration = migrateToCurrentVersion(config, originalBytes: data)
        // Mirrors the original single-function behavior exactly: config.json
        // is never overwritten unless its backup is confirmed on disk —
        // see the ordering note on `migrateToCurrentVersion`.
        guard let backup = migration.backup else {
            return (migration.config, nil)
        }
        let replaced = ReplacedVersion(version: config.version, bytes: data, backup: backup)
        do {
            try migration.config.validate()
            let migrated = try Self.makeEncoder().encode(migration.config)
            try recordingRaise(from: replaced, to: migration.config.version) { try persist(migrated) }
        } catch {
            Self.warn("could not write the migrated config.json: \(error)")
            return (migration.config, nil)
        }
        return (migration.config, replaced)
    }

    // MARK: - Migration

    /// Any version below the baseline → the version its contents require
    /// (`docs/data-model.md` §Versioning & migration).
    ///
    /// Neither step so far needs a data change, because both new keys have a
    /// meaning when absent:
    ///
    /// - **v1 → v2.** An absent `machines` key already means "this
    ///   set/destination runs everywhere", so a v1 config *is* a valid v2
    ///   config once the version number is bumped. The only value that moves
    ///   is `resticPath`, which is inherently host-local and belongs in
    ///   `machine.json`.
    /// - **v2 → v3.** An absent `purgeExcludes` decodes as `[]` (see
    ///   `BackupSet.init(from:)`), which is "no patterns are purged" — the
    ///   behaviour every pre-v3 config already had. A pure version bump.
    /// - **v3 → v4.** An absent `onlineOnlyFiles` decodes as `.skip`. Unlike
    ///   the steps before it, that is *not* the pre-v4 behaviour: a v3 build
    ///   let restic download online-only cloud files. It is still a pure
    ///   version bump — no value is written — and the change is deliberate
    ///   (`docs/data-model.md` §v3 → v4).
    /// - **v4 → v5.** An absent `usesGlobalExcludes` decodes as `true`.
    ///   Like v3 → v4 that is *not* the pre-v5 behaviour — a v4 build had no
    ///   global exclusion list at all — and it is deliberate: the list
    ///   exists precisely so a cache directory does not have to be named in
    ///   every set on every machine (`docs/data-model.md` §v4 → v5). Still a
    ///   pure version bump; no value is written.
    ///
    /// The pre-migration bytes are copied to `config.v<from>.backup.json`,
    /// keyed by the version being migrated *from*, so each step of the chain
    /// leaves its own recoverable copy.
    ///
    /// Performs the migration's persistence side effects — in this order:
    /// 1. Adopt `resticPath` into `machine.json` (only if it has none), and
    ///    clear it from the returned config **only once that write
    ///    succeeded**.
    /// 2. Copy `originalBytes` to the source-versioned
    ///    `config.v<from>.backup.json` (``preserve(_:version:)``) — never
    ///    overwriting an existing backup, so a second migration cannot
    ///    clobber the first one's copy, and never taking one that holds other
    ///    bytes for this copy.
    ///
    /// Every step is best-effort: a data directory that cannot be written
    /// must not stop the helper from *running* backups, and the in-memory
    /// result is correct either way (the migration is a pure function of the
    /// file, so an unwritten migration simply reruns next load).
    ///
    /// **Deliberately stops short of installing the result as this store's
    /// `config.json`.** `load()` does that itself, immediately, and only
    /// when there is a `backup` — mirroring exactly what the
    /// pre-refactor single function did (see below). `config import` (T27)
    /// is the other caller: it needs to back up any config already
    /// installed *before* overwriting it, and `--dry-run` must not install
    /// at all — both of which require the install step to stay under the
    /// caller's control. That is also why this is `public`: it is the
    /// sanctioned way to reuse this migration outside `ConfigStore` itself,
    /// per `docs/data-model.md` §Versioning — "do not reimplement it".
    ///
    /// - Returns: the migrated value, and the file confirmed on disk to hold
    ///   exactly `originalBytes` (already existing, or just written). **Every
    ///   caller must skip installing `config` as `config.json` when this is
    ///   `nil`** — that is the property "the source file is never overwritten
    ///   unless a backup of it exists" (`docs/data-model.md` §Versioning)
    ///   actually rests on. `nil` leaves `machine.json` however far the
    ///   `resticPath` adoption above got (best-effort, already durable if it
    ///   happened); only the final config.json install is gated.
    public func migrateToCurrentVersion(
        _ loaded: AppConfig,
        originalBytes: Data
    ) -> (config: AppConfig, backup: URL?) {
        var migrated = asWritten(loaded)

        if let configResticPath = loaded.resticPath, !configResticPath.isEmpty {
            do {
                var machine = try machineStore.load()
                if machine.resticPath?.isEmpty ?? true {
                    machine.resticPath = configResticPath
                    // `savePreservingIdentity`, not `save`: relocating a
                    // restic path is not an identity change, so it goes
                    // through the one write path that cannot alter the
                    // host's `machineId` — the same rule the app's
                    // `updateMachine(_:)` follows. `machineStore` is already
                    // the persistent-identity store, so this is belt and
                    // braces; the point is that no reader has to check which
                    // store it is to know the write is safe.
                    try machineStore.savePreservingIdentity(machine)
                }
                // Recorded host-locally (either just now, or by an earlier
                // run / the user) — the deprecated top-level field can go.
                migrated.resticPath = nil
            } catch {
                // Leave `resticPath` where it is: as a v2 field it is still
                // read as the fallback when `machine.json` has none, so the
                // config keeps working exactly as it did.
                Self.warn("could not move resticPath into machine.json: \(error)")
            }
        }

        do {
            return (migrated, try preserve(originalBytes, version: loaded.version))
        } catch {
            Self.warn("could not back up the version \(loaded.version) file: \(error). "
                + "Leaving config.json at version \(loaded.version).")
            return (migrated, nil)
        }
    }

    /// A pure, side-effect-free **preview** of what
    /// ``migrateToCurrentVersion(_:originalBytes:)`` would produce: only the
    /// version number is bumped. No `machine.json` read or write, no
    /// source-versioned migration-backup write — nothing touches disk.
    ///
    /// For `config import --dry-run` (T27), which must not write anything at
    /// all. The real migration additionally relocates a deprecated
    /// `resticPath` into `machine.json` and clears it from the config; that
    /// step is intentionally not simulated here; a dry run is a preview; the
    /// exact `resticPath` handling is only guaranteed by actually installing.
    public static func previewMigration(_ loaded: AppConfig) -> AppConfig {
        var migrated = loaded
        migrated.version = loaded.requiredVersion
        return migrated
    }

    /// The file a change of version replaces, and the copy kept of it.
    private struct ReplacedVersion {
        let version: Int
        let bytes: Data
        let backup: URL
    }

    /// Runs `install`, which replaces `config.json`, and when that raises the
    /// file's version tells the fleet (#161): on stderr, which reaches the
    /// terminal for a CLI edit and the log for a scheduled tick, and in
    /// `state/config-migration.json`, so app health and `status --json` keep
    /// saying it until someone acknowledges it. Only a raised version needs
    /// anything of the other hosts. What reads the replaced version also reads
    /// a lower one.
    ///
    /// The record is written **first**. A crash after it leaves a record that
    /// says nothing while the file is still at the old version
    /// (`ConfigMigrationRecord.current(forFileAt:)`); the other order would
    /// leave a raised file that nothing warns about, and no later load would
    /// raise it again. It replaces an unacknowledged record without losing
    /// the hosts that one is about. Best-effort: a record that cannot be
    /// written does not stop the change.
    private func recordingRaise<T>(
        from replaced: ReplacedVersion?,
        to version: Int,
        install: () throws -> T
    ) throws -> T {
        guard let replaced, replaced.version < version else { return try install() }
        let state = StateStore(paths: paths)
        let previous = state.readConfigMigration()
        let record = ConfigMigrationRecord(
            fromVersion: previous.map {
                $0.needsAcknowledgement ? min($0.fromVersion, replaced.version) : replaced.version
            } ?? replaced.version,
            toVersion: version,
            migratedAt: Date(),
            process: ProcessInfo.processInfo.processName,
            machineId: (try? machineStore.load())?.machineId
        )
        do {
            try state.writeConfigMigration(record)
        } catch {
            Self.warn("could not record the migration in \(paths.configMigrationFile.path): \(error)")
        }
        let result: T
        do {
            result = try install()
        } catch {
            // Only when the file is known not to have changed.
            if (try? readConfigBytes()) == replaced.bytes {
                if let previous {
                    try? state.writeConfigMigration(previous)
                } else {
                    try? state.removeConfigMigration()
                }
            }
            throw error
        }
        Self.warn(ConfigMigrationRecord.fleetWarning(from: replaced.version, to: version))
        return result
    }

    /// Clears the warning ``recordingRaise(from:to:install:)`` left, because
    /// somebody says every host was upgraded.
    ///
    /// The file's version and the record are read, and the record written,
    /// under one hold of the config lock. So a raise by another process is
    /// either seen here or warns afterwards; it is never lost.
    ///
    /// - Parameters:
    ///   - shown: the warning the operator answered. `nil` for a command,
    ///     which answers the warning there is when it starts.
    ///   - patience: how long to wait for another process to let go of the
    ///     lock. None by default, for a caller that must not block.
    /// - Returns: the acknowledged record, or `nil` when there was nothing to
    ///   acknowledge.
    /// - Throws: with nothing changed,
    ///   ``ConfigStoreError/migrationWarningChanged`` when the warning has
    ///   since been replaced or names a newer version,
    ///   ``ConfigStoreError/writeLockBusy(path:)`` or
    ///   ``ConfigStoreError/writeLockUnusable(_:)``. Otherwise the failure to
    ///   write the record.
    @discardableResult
    public func acknowledgeMigration(
        shown: ConfigMigrationRecord? = nil,
        waitingUpTo patience: Duration = .zero,
        at date: Date = Date()
    ) throws -> ConfigMigrationRecord? {
        try acknowledgeMigration(shown: shown, waitingUpTo: patience, at: date) { usleep(20_000) }
    }

    /// `pause` runs each time the lock is found taken, before the next try.
    /// Tests use it to do what another process does meanwhile.
    func acknowledgeMigration(
        shown: ConfigMigrationRecord?,
        waitingUpTo patience: Duration,
        at date: Date,
        pause: () throws -> Void
    ) throws -> ConfigMigrationRecord? {
        let state = StateStore(paths: paths)
        // Before any wait, so that a raise which arrives during it is not
        // acknowledged by somebody who never saw it.
        guard let shown = shown ?? state.readConfigMigration()?
            .current(forFileAt: versionForAcknowledgement(ifAbsent: nil)) else { return nil }
        try paths.ensureDirectories()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: patience)
        while true {
            do {
                return try withConfigWriteLock {
                    try state.acknowledgeConfigMigration(
                        forFileAt: versionForAcknowledgement(ifAbsent: shown.toVersion), shown: shown, at: date
                    )
                }
            } catch ConfigStoreError.writeLockBusy where clock.now < deadline {
                try pause()
            }
        }
    }

    /// The version of the file on disk. An unreadable one has none, and does
    /// not stop an acknowledgement: the record is then taken as written.
    ///
    /// - Parameter absent: for a missing file. It cannot say more than what
    ///   was shown, which need not be what the record holds: the app reads a
    ///   missing file as an empty config at the baseline version.
    private func versionForAcknowledgement(ifAbsent absent: Int?) -> Int? {
        guard let onDisk = try? reconciliationSnapshot() else { return nil }
        return onDisk.fingerprint == "absent" ? absent : onDisk.config.version
    }

    private static func warn(_ message: String) {
        StandardStream.write(Data("restic-station: config migration: \(message)\n".utf8), to: .standardError)
    }

    /// Validates, encodes (`.sortedKeys` + `.prettyPrinted` + ISO 8601 with
    /// fractional seconds), writes to a temp file in the same directory,
    /// then `rename(2)`s it over `configFile` — atomic even if a previous
    /// write crashed and left a stale temp file behind.
    ///
    /// Written at the version ``asWritten(_:)`` gives it. When that is not
    /// the version on disk, the replaced bytes are backed up first.
    public func save(_ config: AppConfig) throws {
        let written = asWritten(config)
        try written.validate()
        try paths.ensureDirectories()

        let data = try Self.makeEncoder().encode(written)
        try withConfigWriteLock {
            let replaced = try backUpIfVersionChanges(try readConfigBytes(), to: written.version)
            try recordingRaise(from: replaced, to: written.version) { try persist(data) }
        }
    }

    /// Writes a readable file at the version its contents require: an older
    /// one by migrating it, a retired v6 one as the next save would. For
    /// `config upgrade`.
    ///
    /// Checked and written under one hold of the config lock, which is waited
    /// for as in any load, so of several at once the first writes the file
    /// and the others find nothing to do.
    ///
    /// - Returns: the version replaced and the backup of its bytes, or `nil`
    ///   when nothing was written: the file already has that version, or it
    ///   is an older one whose migration could not be written, which is
    ///   reported on stderr as for any load.
    /// - Throws: also when the lock cannot be used and the file needs writing.
    public func rewriteAtRequiredVersion() throws -> (fromVersion: Int, backup: URL)? {
        try withConfigReadLock { locked in
            if let migrated = try loadLocked(migrationAllowed: locked).replaced {
                return (migrated.version, migrated.backup)
            }
            let onDisk = try reconciliationSnapshot()
            if !locked, onDisk.config.version < AppConfig.baselineVersion {
                // The load above did not try to migrate. One of these says
                // why.
                try paths.ensureDirectories()
                try withConfigWriteLock {}
            }
            guard onDisk.config.version >= AppConfig.baselineVersion,
                  onDisk.config.version != asWritten(onDisk.config).version
            else { return nil }
            // Without the lock, the save that takes it says why it cannot.
            let saved = locked
                ? try saveIfUnchangedLocked(onDisk.config, from: onDisk.fingerprint)
                : try saveIfUnchanged(onDisk.config, from: onDisk.fingerprint)
            return saved.replaced.map { ($0.version, $0.backup) }
        }
    }

    /// A save that changes the file's version keeps the replaced bytes, for
    /// the same reason a migration does: they are the only copy of anything
    /// this build does not read, such as the `syncFolders` of a v6 file.
    /// Throws, with `config.json` untouched, when they cannot be kept.
    ///
    /// Bytes with no readable version have no versioned backup. The only
    /// caller that replaces such a file is `config import`, which has already
    /// copied it.
    private func backUpIfVersionChanges(_ bytes: Data?, to version: Int) throws -> ReplacedVersion? {
        struct Versioned: Decodable { let version: Int }
        guard let bytes,
              let onDisk = try? Self.makeDecoder().decode(Versioned.self, from: bytes).version,
              onDisk != version
        else { return nil }
        return ReplacedVersion(version: onDisk, bytes: bytes, backup: try preserve(bytes, version: onDisk))
    }

    /// Copies `bytes` to `config.v<version>.backup.json`, or to the first free
    /// `config.v<version>.backup-<n>.json` when that name holds something
    /// else. Never overwrites: the existing backup may be from an earlier
    /// change of version (a `main` build sharing the file writes v6 again), or
    /// be one that a crash cut short.
    ///
    /// Durable before the source is overwritten (#159): a crash must not leave
    /// a rewritten `config.json` whose backup never reached the disk.
    private func preserve(_ bytes: Data, version: Int) throws -> URL {
        try paths.ensureDirectories()
        var copy = 1
        while true {
            let backup = paths.configBackupFile(fromVersion: version, copy: copy)
            if try DurableFile.createExclusive(bytes, at: backup) { return backup }
            if (try? Data(contentsOf: backup)) == bytes {
                try DurableFile.syncDirectory(of: backup)
                return backup
            }
            copy += 1
        }
    }

    /// Saves only when `config.json` is still the exact byte revision the
    /// caller began editing. Every Restic Station writer is serialized by
    /// `locks/config.lock`. On Darwin, where the app runs, the candidate is
    /// atomically exchanged with `config.json` and the displaced bytes are
    /// checked, so even a non-cooperating fleet replacement cannot land in
    /// the old check-to-rename window. Other platforms rely on the shared
    /// lock used by the helper's supported config writers.
    ///
    /// The version is handled as in ``save(_:)``. The backup is taken only of
    /// bytes that match `expectedFingerprint`, so it is of the revision this
    /// save replaces.
    ///
    /// - Returns: the fingerprint of the bytes installed by this save.
    @discardableResult
    public func save(_ config: AppConfig, ifUnchangedFrom expectedFingerprint: String) throws -> String {
        try saveIfUnchanged(config, from: expectedFingerprint).fingerprint
    }

    private func saveIfUnchanged(
        _ config: AppConfig,
        from expectedFingerprint: String
    ) throws -> (fingerprint: String, replaced: ReplacedVersion?) {
        try asWritten(config).validate()
        try paths.ensureDirectories()
        return try withConfigWriteLock { try saveIfUnchangedLocked(config, from: expectedFingerprint) }
    }

    /// The caller holds the config lock.
    private func saveIfUnchangedLocked(
        _ config: AppConfig,
        from expectedFingerprint: String
    ) throws -> (fingerprint: String, replaced: ReplacedVersion?) {
        let written = asWritten(config)
        try written.validate()
        let data = try Self.makeEncoder().encode(written)
        let current = try readConfigBytes()
        guard (current.map { SHA256Digest.hex($0) } ?? "absent") == expectedFingerprint else {
            throw ConfigStoreError.changedOnDisk
        }
        let replaced = try backUpIfVersionChanges(current, to: written.version)
        // The candidate's bytes reach the disk before it can become
        // visible, and the directory after, as in `persist` (#159).
        try DurableFile.writeSynced(data, to: tempConfigFile, exclusive: false)
        try recordingRaise(from: replaced, to: written.version) {
            let installed = try AtomicFile.replaceIfMatches(
                from: tempConfigFile,
                to: paths.configFile,
                expectedFingerprint: expectedFingerprint,
                candidateFingerprint: SHA256Digest.hex(data)
            )
            guard installed else {
                try? FileManager.default.removeItem(at: tempConfigFile)
                // A rollback restored some other revision; make that durable
                // too. Best-effort, like any post-install sync: reported, and
                // this save has failed either way.
                DurableFile.syncDirectoryAfterInstall(of: paths.configFile)
                throw ConfigStoreError.changedOnDisk
            }
            DurableFile.syncDirectoryAfterInstall(of: paths.configFile)
        }
        return (SHA256Digest.hex(data), replaced)
    }

    /// Refuses an edit before it performs a related side effect outside
    /// `config.json` (the destination editor's keychain write). The config
    /// save still performs the authoritative atomic compare-and-swap.
    public func assertUnchanged(from expectedFingerprint: String) throws {
        try withConfigWriteLock {
            guard try currentFileFingerprint() == expectedFingerprint else {
                throw ConfigStoreError.changedOnDisk
            }
        }
    }

    /// Runs a related asynchronous mutation while the exact edit-start
    /// revision remains protected by `config.lock`. A second fingerprint
    /// check catches a raw, non-cooperating filesystem replacement during
    /// the operation; the caller can then restore the related mutation.
    public func withUnchangedRevision<T>(
        from expectedFingerprint: String,
        operation: () async throws -> T
    ) async throws -> T {
        try paths.ensureDirectories()
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root)
        switch lock.acquire() {
        case .acquired:
            break
        case .busy:
            throw ConfigStoreError.writeLockBusy(path: paths.configLockFile.path)
        case .failed(let failure):
            throw ConfigStoreError.writeLockUnusable(failure)
        }
        defer { lock.release() }

        guard try unchangedRevisionFingerprint() == expectedFingerprint else {
            throw ConfigStoreError.changedOnDisk
        }
        let result = try await operation()
        guard try unchangedRevisionFingerprint() == expectedFingerprint else {
            throw ConfigStoreError.changedOnDisk
        }
        return result
    }

    /// Turns raw Foundation I/O failures into a configuration-domain error
    /// before callers enter their secret-backend fallback copy.
    private func unchangedRevisionFingerprint() throws -> String {
        do {
            return try currentFileFingerprint()
        } catch let error as ConfigStoreError {
            throw error
        } catch {
            throw ConfigStoreError.readFailed(path: paths.configFile.path, reason: "\(error)")
        }
    }

    /// Crash-durable replacement (#159): see `DurableFile`.
    private func persist(_ data: Data) throws {
        try DurableFile.write(data, to: paths.configFile, via: tempConfigFile)
    }

    private func readConfigBytes() throws -> Data? {
        guard FileManager.default.fileExists(atPath: paths.configFile.path) else {
            return nil
        }
        return try Data(contentsOf: paths.configFile)
    }

    private func withConfigWriteLock<T>(_ body: () throws -> T) throws -> T {
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root)
        switch lock.acquire() {
        case .acquired:
            defer { lock.release() }
            return try body()
        case .busy:
            throw ConfigStoreError.writeLockBusy(path: paths.configLockFile.path)
        case .failed(let failure):
            throw ConfigStoreError.writeLockUnusable(failure)
        }
    }

    /// Readers wait out ordinary writer contention, so a keychain-backed
    /// destination edit cannot turn a valid config into a transient helper
    /// outage and none can observe Darwin's exchange/rollback window. A
    /// structurally unusable lock falls back to a strictly non-migrating
    /// read: backups remain readable, but no schema side effect can run
    /// without the administrative lock.
    private func withConfigReadLock<T>(_ body: (Bool) throws -> T) throws -> T {
        // A pre-lock release legitimately has no locks/ directory yet. Give
        // the normal upgrade path a chance to establish it before deciding
        // that migration is unavailable. A real setup failure still falls
        // back to a strictly read-only load below.
        do {
            try paths.ensureDirectories()
        } catch {
            return try body(false)
        }
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        while true {
            switch lock.acquire() {
            case .acquired:
                defer { lock.release() }
                return try body(true)
            case .busy:
                guard clock.now < deadline else {
                    throw ConfigStoreError.writeLockBusy(path: paths.configLockFile.path)
                }
                usleep(20_000)
            case .failed:
                return try body(false)
            }
        }
    }

    // MARK: - Encoding

    /// The house JSON convention for every persisted file (`docs/data-model.md`
    /// preamble): `.sortedKeys` + `.prettyPrinted`, ISO 8601 dates with
    /// fractional seconds. `public` so callers outside this module — the
    /// helper's `--json` subcommands (T27) chief among them — encode their
    /// own output with the exact same conventions instead of reimplementing
    /// them, keeping every JSON surface in the app byte-for-byte consistent.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(makeISO8601Formatter().string(from: date))
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = makeISO8601Formatter().date(from: string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO 8601 date: \(string)"
                )
            }
            return date
        }
        return decoder
    }

    /// ISO 8601 with fractional seconds, per `docs/data-model.md`. `config.json`
    /// itself has no `Date` fields today, but this keeps the store consistent
    /// with the rest of the persisted-JSON policy for when it does. A fresh
    /// formatter is created per call — `ISO8601DateFormatter` is a mutable,
    /// non-`Sendable` class, and encode/decode can run concurrently.
    public static func makeISO8601Formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

// MARK: - AtomicFile

/// The `rename(2)` half of the "write a temp file in the same directory,
/// then rename over the target" convention every writer in this package
/// follows. Shared by `ConfigStore` and `MachineStore` so the two files get
/// byte-identical atomicity guarantees.
enum AtomicFile {
    /// Renames `from` over `to`, removing the temp file on failure so a
    /// half-written leftover cannot be mistaken for a valid file.
    static func rename(from source: URL, to destination: URL) throws {
        let fromPath = source.path
        let toPath = destination.path
        let renameResult = fromPath.withCString { fromC in
            toPath.withCString { toC in
                #if canImport(Darwin)
                Darwin.rename(fromC, toC)
                #elseif canImport(Glibc)
                Glibc.rename(fromC, toC)
                #elseif canImport(Musl)
                Musl.rename(fromC, toC)
                #endif
            }
        }
        if renameResult != 0 {
            let renameErrno = errno
            try? FileManager.default.removeItem(at: source)
            throw ConfigStoreError.renameFailed(errno: renameErrno, from: fromPath, to: toPath)
        }
    }

    /// Atomically installs `source` only when `destination` is the revision
    /// the caller edited. Darwin's `RENAME_SWAP` supplies the missing atomic
    /// boundary: the bytes displaced by the swap are the exact bytes that
    /// were present when the candidate became visible. A mismatch is rolled
    /// back with exclusive renames so a later raw replacement always wins.
    static func replaceIfMatches(
        from source: URL,
        to destination: URL,
        expectedFingerprint: String,
        candidateFingerprint: String
    ) throws -> Bool {
        #if canImport(Darwin)
        if expectedFingerprint == "absent" {
            let result = renameX(from: source, to: destination, flags: UInt32(RENAME_EXCL))
            if result == 0 { return true }
            let failure = errno
            if failure == EEXIST { return false }
            throw ConfigStoreError.renameFailed(
                errno: failure, from: source.path, to: destination.path
            )
        }

        let swap = renameX(from: source, to: destination, flags: UInt32(RENAME_SWAP))
        if swap != 0 {
            let failure = errno
            if failure == ENOENT { return false }
            throw ConfigStoreError.renameFailed(
                errno: failure, from: source.path, to: destination.path
            )
        }

        let displacedFingerprint: String
        do {
            displacedFingerprint = SHA256Digest.hex(try Data(contentsOf: source))
        } catch {
            _ = try rollbackCandidateIfCurrent(
                displaced: source,
                destination: destination,
                candidateFingerprint: candidateFingerprint
            )
            throw error
        }

        guard displacedFingerprint != expectedFingerprint else {
            try? FileManager.default.removeItem(at: source)
            return true
        }

        _ = try rollbackCandidateIfCurrent(
            displaced: source,
            destination: destination,
            candidateFingerprint: candidateFingerprint
        )
        return false
        #else
        // The Linux helper's supported writers all use `config.lock`.
        // Linux has renameat2(RENAME_EXCHANGE), but Swift's Glibc/Musl
        // overlays do not expose it consistently across supported builders.
        let actual = if FileManager.default.fileExists(atPath: destination.path) {
            SHA256Digest.hex(try Data(contentsOf: destination))
        } else {
            "absent"
        }
        guard actual == expectedFingerprint else { return false }
        try rename(from: source, to: destination)
        return true
        #endif
    }

    #if canImport(Darwin)
    private static func renameX(from source: URL, to destination: URL, flags: UInt32) -> Int32 {
        source.path.withCString { fromC in
            destination.path.withCString { toC in
                Darwin.renamex_np(fromC, toC, flags)
            }
        }
    }

    /// Refuses an exchanged candidate without ever swapping a newer raw
    /// replacement back out of `config.json`. The live name is first moved
    /// to a private sibling. If it is our candidate, the displaced revision
    /// is restored with `RENAME_EXCL`; if it is an external replacement,
    /// that exact newer file is restored instead. A writer that lands in the
    /// short name-vacant interval wins because every restore is exclusive.
    ///
    /// Internal for the Darwin race regression: tests can begin from the
    /// exact post-exchange state without a timing-dependent syscall hook.
    @discardableResult
    static func rollbackCandidateIfCurrent(
        displaced source: URL,
        destination: URL,
        candidateFingerprint: String
    ) throws -> Bool {
        let evacuated = destination.deletingLastPathComponent().appendingPathComponent(
            destination.lastPathComponent + ".rollback-live-" + UUID().uuidString + ".json",
            isDirectory: false
        )
        let evacuate = renameX(from: destination, to: evacuated, flags: UInt32(RENAME_EXCL))
        guard evacuate == 0 else {
            let evacuateErrno = errno
            if evacuateErrno == ENOENT {
                // A raw writer removed the candidate. Absence is itself a
                // valid external revision; never resurrect displaced bytes
                // over that later deletion.
                try? FileManager.default.removeItem(at: source)
                return false
            }
            throw ConfigStoreError.replacementRollbackFailed(
                errno: evacuateErrno, candidateMayBeInstalledAt: destination.path
            )
        }

        let evacuatedIsCandidate: Bool
        do {
            evacuatedIsCandidate = SHA256Digest.hex(try Data(contentsOf: evacuated))
                == candidateFingerprint
        } catch {
            // We cannot classify these bytes, so put the exact file that was
            // live back without overwriting a writer that arrived meanwhile.
            let restore = renameX(from: evacuated, to: destination, flags: UInt32(RENAME_EXCL))
            if restore == 0 {
                let recovery = try preserveRollbackArtifact(from: source, beside: destination)
                throw ConfigStoreError.rollbackArtifactPreserved(path: recovery.path)
            }
            if errno == EEXIST {
                try? FileManager.default.removeItem(at: evacuated)
                try? FileManager.default.removeItem(at: source)
                return false
            }
            // config.json is still absent and the bytes that were live are
            // stranded at `evacuated`. The original read error no longer
            // describes the commit state; surface the preserved location as
            // uncertain so paired side effects are not rolled back blindly.
            throw ConfigStoreError.rollbackArtifactPreserved(path: evacuated.path)
        }

        let revisionToRestore = evacuatedIsCandidate ? source : evacuated
        let restore = renameX(
            from: revisionToRestore,
            to: destination,
            flags: UInt32(RENAME_EXCL)
        )
        if restore == 0 {
            if evacuatedIsCandidate {
                try? FileManager.default.removeItem(at: evacuated)
            } else {
                // The replacement that arrived before rollback is live
                // again; the older displaced revision is no longer needed.
                try? FileManager.default.removeItem(at: source)
            }
            return evacuatedIsCandidate
        }

        let restoreErrno = errno
        if restoreErrno == EEXIST {
            // A still-newer raw writer won the vacant-name race. Never
            // overwrite it with either the candidate or an older revision.
            try? FileManager.default.removeItem(at: evacuated)
            try? FileManager.default.removeItem(at: source)
            return false
        }

        // No safe live-name mutation remains. Preserve the non-candidate
        // bytes under a unique recovery name and report the exact path.
        if evacuatedIsCandidate {
            try? FileManager.default.removeItem(at: evacuated)
            let recovery = try preserveRollbackArtifact(from: source, beside: destination)
            throw ConfigStoreError.rollbackArtifactPreserved(path: recovery.path)
        }
        let recovery = evacuated
        if FileManager.default.fileExists(atPath: source.path) {
            _ = try? preserveRollbackArtifact(from: source, beside: destination)
        }
        throw ConfigStoreError.rollbackArtifactPreserved(path: recovery.path)
    }

    /// Moves an artifact out of the fixed `.tmp` path without replacing
    /// anything. The caller has already discovered that it cannot safely
    /// discard these bytes; a unique sibling survives this failed save and
    /// cannot be overwritten by the next ordinary attempt.
    private static func preserveRollbackArtifact(
        from source: URL,
        beside destination: URL
    ) throws -> URL {
        let recovery = destination.deletingLastPathComponent().appendingPathComponent(
            destination.lastPathComponent + ".rollback-" + UUID().uuidString + ".json",
            isDirectory: false
        )
        let preserve = renameX(from: source, to: recovery, flags: UInt32(RENAME_EXCL))
        guard preserve == 0 else {
            let preserveErrno = errno
            throw ConfigStoreError.rollbackArtifactPreservationFailed(
                errno: preserveErrno,
                artifactMayRemainAt: source.path
            )
        }
        return recovery
    }
    #endif
}

/// Low-level failures from `ConfigStore.save(_:)`'s atomic rename step.
public enum ConfigStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case renameFailed(errno: Int32, from: String, to: String)
    case readFailed(path: String, reason: String)
    case replacementRollbackFailed(errno: Int32, candidateMayBeInstalledAt: String)
    case rollbackArtifactPreserved(path: String)
    case rollbackArtifactPreservationFailed(errno: Int32, artifactMayRemainAt: String)
    case changedOnDisk
    case writeLockBusy(path: String)
    case writeLockUnusable(LockFailure)
    /// The upgrade warning somebody acknowledged is not the one there is now.
    case migrationWarningChanged

    public var description: String {
        switch self {
        case .renameFailed(let errno, let from, let to):
            return "rename(\(from), \(to)) failed: errno \(errno)"
        case .readFailed(let path, let reason):
            return "could not read \(path) while verifying its revision: \(reason)"
        case .replacementRollbackFailed(let errno, let path):
            return "could not roll back a refused config replacement (errno \(errno)); "
                + "the uncommitted candidate may be installed at \(path)"
        case .rollbackArtifactPreserved(let path):
            return "config.json save recovery could not determine or restore the live revision; "
                + "an uncertain rollback artifact "
                + "was preserved at \(path); reload settings and reconcile that file before saving"
        case .rollbackArtifactPreservationFailed(let errno, let path):
            return "config.json save recovery could not preserve a rollback artifact (errno \(errno)); "
                + "the commit state remains uncertain and an artifact may remain at \(path); "
                + "reload settings and reconcile before saving"
        case .changedOnDisk:
            return "config.json changed on disk; reload the latest settings before saving"
        case .writeLockBusy(let path):
            return "another process is changing config.json (lock busy: \(path)); reload and try again"
        case .writeLockUnusable(let failure):
            return "cannot safely lock config.json for writing: \(failure)"
        case .migrationWarningChanged:
            return "the config.json upgrade warning changed after it was shown, so it was not acknowledged"
        }
    }

    /// These cases mean the caller's edit revision lost to an external
    /// writer or recovery could not prove otherwise, and should expose the
    /// same reload affordance.
    public var isRevisionConflict: Bool {
        switch self {
        case .changedOnDisk, .rollbackArtifactPreserved, .rollbackArtifactPreservationFailed:
            return true
        default:
            return false
        }
    }

    /// The save failed after a Darwin exchange entered recovery, so callers
    /// must inspect the live config before undoing any related side effect.
    public var commitMayBeUncertain: Bool {
        switch self {
        case .replacementRollbackFailed, .rollbackArtifactPreserved,
             .rollbackArtifactPreservationFailed:
            return true
        default:
            return false
        }
    }
}

/// `config.json`'s bytes, their fingerprint, and the configuration decoded
/// from exactly those bytes — so a caller cannot bind a hash of one revision
/// while acting on another.
/// What ``ConfigStore/inspect()`` read: the configuration as a migrating load
/// would return it, and the version of the file it came from.
public struct ConfigInspection: Sendable {
    public let config: AppConfig
    /// The `version` written in `config.json`; `nil` when there is no file.
    public let onDiskVersion: Int?

    public init(config: AppConfig, onDiskVersion: Int?) {
        self.config = config
        self.onDiskVersion = onDiskVersion
    }

    /// The file is an older schema that this helper read without rewriting.
    /// A retired version is not pending: nothing rewrites it until a save.
    public var migrationPending: Bool {
        onDiskVersion.map { $0 < AppConfig.baselineVersion } ?? false
    }

    /// What `config validate` and `status` say about a pending migration, or
    /// `nil` when there is none. It names every kind of trigger, not just
    /// backups and configuration changes: `restore` and `unlock` migrate too,
    /// and an operator who believed otherwise could upgrade a shared config
    /// by accident.
    public var pendingMigrationWarning: String? {
        guard migrationPending, let from = onDiskVersion else { return nil }
        let to = config.version
        return "config.json is schema v\(from). It was read as v\(to) and not rewritten. "
            + "Any command above localStateWrite in `capabilities` (backups, restore, unlock, "
            + "purge apply, configuration and secret changes), and the next scheduled run, upgrades "
            + "the file to v\(to). Every machine that shares it must then run a Restic Station that "
            + "reads v\(to), or backups stop there."
    }

    /// What `config validate` and `status` note about a file at a newer
    /// version than its contents need (a retired v6), or `nil`. Not a
    /// warning: this host works, and an older host that does not may not
    /// exist. Nothing else would name the remedy once the migration warning
    /// is acknowledged, or on a host that never had one.
    public var loweringNote: String? {
        guard let version = onDiskVersion, version > config.requiredVersion else { return nil }
        let needed = config.requiredVersion
        return "config.json is at schema v\(version), but nothing in it needs more than v\(needed). "
            + "This machine reads it. A machine whose Restic Station reads only up to v\(needed) does not "
            + "back up with it. To let such a machine back in, run `restic-station-helper config upgrade`, "
            + "which writes the file as v\(needed) and keeps a copy of this one."
    }
}

public struct ConfigSnapshot: Sendable {
    public let bytes: Data
    public let fingerprint: String
    public let config: AppConfig

    public init(bytes: Data, fingerprint: String, config: AppConfig) {
        self.bytes = bytes
        self.fingerprint = fingerprint
        self.config = config
    }
}
