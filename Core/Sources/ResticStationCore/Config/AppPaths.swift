import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Single source of truth for every runtime path Restic Station reads or
/// writes. Never hard-code a path elsewhere — go through `AppPaths`.
///
/// `root` is platform-dependent:
/// - macOS: `~/Library/Application Support/ResticStation`
/// - Linux: `$XDG_STATE_HOME/restic-station`, falling back to
///   `~/.local/state/restic-station`
///
/// It is overridable via `init(root:)` and via the `RESTIC_STATION_DATA_DIR`
/// environment variable (used by tests and `scripts/integration-test.sh`),
/// which takes precedence on both platforms.
///
/// **Everything below `root` is byte-identical across platforms** — only
/// `root` and `resticCacheDir` branch on the OS. `config export`/`import`
/// and rsync-ing a data directory between hosts depend on this.
///
/// See `docs/architecture.md` §AppPaths for the full table this mirrors.
public struct AppPaths: Equatable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Resolves the root from `RESTIC_STATION_DATA_DIR` if set (non-empty),
    /// else the platform default: `~/Library/Application Support/ResticStation`
    /// on macOS, `$XDG_STATE_HOME/restic-station` (or
    /// `~/.local/state/restic-station`) on Linux.
    public static func `default`() -> AppPaths {
        `default`(environment: ProcessInfo.processInfo.environment)
    }

    /// Injected so tests do not have to change the process environment,
    /// which is not safe while other tests run (`docs/testing.md`).
    static func `default`(environment: [String: String]) -> AppPaths {
        if let override = environment["RESTIC_STATION_DATA_DIR"], !override.isEmpty {
            return AppPaths(root: URL(fileURLWithPath: override, isDirectory: true))
        }
        #if os(Linux)
        return AppPaths(root: xdgBaseDirectory(
            variable: "XDG_STATE_HOME",
            environment: environment,
            fallbackHomeRelativeComponents: [".local", "state"]
        ).appendingPathComponent("restic-station", isDirectory: true))
        #else
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("ResticStation", isDirectory: true)
        return AppPaths(root: appSupport)
        #endif
    }

    #if os(Linux)
    /// Resolves an XDG base directory per the XDG Base Directory Specification:
    /// the environment variable is honoured only when set, non-empty, **and**
    /// an absolute path; anything else falls back to the home-relative default
    /// as if the variable were unset.
    static func xdgBaseDirectory(
        variable: String,
        environment: [String: String],
        fallbackHomeRelativeComponents: [String]
    ) -> URL {
        if let value = environment[variable],
           !value.isEmpty,
           value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        var url = FileManager.default.homeDirectoryForCurrentUser
        for component in fallbackHomeRelativeComponents {
            url = url.appendingPathComponent(component, isDirectory: true)
        }
        return url
    }
    #endif

    // MARK: - config.json

    public var configFile: URL {
        root.appendingPathComponent("config.json", isDirectory: false)
    }

    /// Serializes Restic Station writers of ``configFile``. Readers wait
    /// for it only briefly; app saves additionally compare the exact
    /// fingerprint they began editing against while the lock is held.
    public var configLockFile: URL {
        locksDir.appendingPathComponent("config.lock", isDirectory: false)
    }

    /// `config.v<N>.backup.json` — the untouched copy of a `config.json` at
    /// schema version `N` that `ConfigStore` writes once, immediately before
    /// the first write at another version (`docs/data-model.md` §Versioning &
    /// migration). Never overwritten.
    ///
    /// **Keyed by the version being migrated *from*, not by a fixed name.**
    /// A single `config.v1.backup.json` was correct while v2 was the only
    /// destination, but it silently breaks the invariant as soon as a third
    /// version exists: a host that migrated v1→v2 long ago already has that
    /// file, so an `O_EXCL` write for a v2→v3 migration finds it present,
    /// reports the backup as confirmed, and lets `config.json` be overwritten
    /// with no copy of the v2 file anywhere. One file per source version
    /// keeps "never overwritten unless a backup of it exists" true for every
    /// step of the chain.
    ///
    /// A save that changes the version adds a `copy` number from 2 up when the
    /// first name already holds other bytes (`ConfigStore.save(_:)`).
    public func configBackupFile(fromVersion version: Int, copy: Int = 1) -> URL {
        let suffix = copy == 1 ? "" : "-\(copy)"
        return root.appendingPathComponent("config.v\(version).backup\(suffix).json", isDirectory: false)
    }

    /// `config.v1.backup.json` — the schema-v1 copy specifically.
    ///
    /// Retained because it names a file that exists on every host that has
    /// been through the v1→v2 migration; new code should prefer
    /// ``configBackupFile(fromVersion:)``.
    public var configV1BackupFile: URL {
        configBackupFile(fromVersion: 1)
    }

    /// `config.import-backup-<suffix>.json` — the verbatim copy `config
    /// import` (T27) writes of whatever `config.json` held immediately
    /// before an import overwrites it. Distinct from `configV1BackupFile`,
    /// which is a one-time, migration-only copy: this one is written before
    /// *every* import that finds an existing `config.json`, regardless of
    /// schema version, so an import can always be undone by hand.
    public func configImportBackupFile(suffix: String) -> URL {
        root.appendingPathComponent("config.import-backup-\(suffix).json", isDirectory: false)
    }

    // MARK: - machine.json

    /// `machine.json` — this host's `MachineConfig`. **Host-local: never
    /// copy or sync it between machines** (`docs/data-model.md`
    /// §machine.json). `config.json` is the shared file; this one is what
    /// makes a shared `config.json` mean the right thing here.
    public var machineFile: URL {
        root.appendingPathComponent("machine.json", isDirectory: false)
    }

    /// When this machine could first have seen its current configuration,
    /// approximated by the later mtime of the shared config and host-local
    /// machine files. Missing or unreadable mtimes are ignored; `nil` means
    /// callers must not derive an age-based warning from filesystem state
    /// they could not establish.
    public func configurationVisibleSince(fileManager: FileManager = .default) -> Date? {
        [configFile, machineFile].compactMap { file in
            guard let attributes = try? fileManager.attributesOfItem(atPath: file.path) else {
                return nil
            }
            return attributes[.modificationDate] as? Date
        }.max()
    }

    // MARK: - global-excludes.json

    /// `console.json` — the web console this computer reports to
    /// (`docs/web-console.md`). **Host-local**, absent when it isn't connected.
    public var consoleFile: URL {
        root.appendingPathComponent("console.json", isDirectory: false)
    }

    /// `remote-changes.json` — what a web console had changed here, and what
    /// was refused (`docs/web-console.md`). **Host-local.**
    public var remoteChangesFile: URL {
        root.appendingPathComponent("remote-changes.json", isDirectory: false)
    }

    /// `global-excludes.json` — this host's adjustments to the built-in
    /// exclusion catalogue (`docs/data-model.md` §global-excludes.json).
    ///
    /// **Host-local, like `machine.json` and for the same reason**: a cache
    /// path is a property of a machine and of how Restic Station was
    /// installed on it, not of the fleet. Because it is `root`-relative, a
    /// per-user install keeps it under that user's data directory while a
    /// system-wide one (`RESTIC_STATION_DATA_DIR` pointed at, say,
    /// `/var/lib/restic-station`) keeps it machine-wide — no second search
    /// path, and no way for the two to disagree. `config export` never
    /// includes it.
    ///
    /// Absent is a defined state, not an error: it means "the built-in
    /// defaults, unmodified".
    public var globalExcludesFile: URL {
        root.appendingPathComponent("global-excludes.json", isDirectory: false)
    }

    // MARK: - runs/

    public var runsDir: URL {
        root.appendingPathComponent("runs", isDirectory: true)
    }

    /// `runs/index.jsonl` — append-only, one summary JSON line per finished run.
    public var runsIndexFile: URL {
        runsDir.appendingPathComponent("index.jsonl", isDirectory: false)
    }

    /// Serializes appends to ``runsIndexFile`` across helper processes.
    public var runsIndexLockFile: URL {
        runsDir.appendingPathComponent("index.jsonl.lock", isDirectory: false)
    }

    /// Dedicated stable inode for testing `flock(2)` on the filesystem that
    /// stores the run index. It never serializes production work.
    public var runsHealthLockFile: URL {
        runsDir.appendingPathComponent("health.lock", isDirectory: false)
    }

    /// Health-only scratch below `runs/`. Activity inside it does not reach
    /// the app's non-recursive watcher for the run-index directory.
    public var runsHealthProbeDir: URL {
        runsDir.appendingPathComponent(".health", isDirectory: true)
    }

    public func runDir(runId: String) -> URL {
        runsDir.appendingPathComponent(runId, isDirectory: true)
    }

    /// `runs/<runId>/metadata.json` — one `RunMetadata` per run.
    public func runMetadataFile(runId: String) -> URL {
        runDir(runId: runId).appendingPathComponent("metadata.json", isDirectory: false)
    }

    /// `runs/<runId>/log.txt` — full streamed log of the run.
    public func runLogFile(runId: String) -> URL {
        runDir(runId: runId).appendingPathComponent("log.txt", isDirectory: false)
    }

    // MARK: - state/

    public var stateDir: URL {
        root.appendingPathComponent("state", isDirectory: true)
    }

    /// `state/schedule-state.json` — last-start times + check-slice cursors per set.
    public var scheduleStateFile: URL {
        stateDir.appendingPathComponent("schedule-state.json", isDirectory: false)
    }

    /// Monotonic evidence that this installation has published the
    /// checksummed schedule-state envelope. Once present, an unversioned
    /// canonical document is a downgrade/corruption, not legacy input.
    public var scheduleStateVersionMarkerFile: URL {
        stateDir.appendingPathComponent("schedule-state.version-1", isDirectory: false)
    }

    /// `state/current-run-<setId>.json` — live progress of an in-flight run
    /// (deleted on completion).
    public func currentRunFile(setId: UUID) -> URL {
        stateDir.appendingPathComponent("current-run-\(setId.uuidString).json", isDirectory: false)
    }

    /// `state/repo-status-<destId>.json` — reachability + last-synced info per destination.
    public func repoStatusFile(destId: UUID) -> URL {
        stateDir.appendingPathComponent("repo-status-\(destId.uuidString).json", isDirectory: false)
    }

    /// `state/secret-attention-<destId>.json` — the engine's secret pre-flight
    /// found a permanent reason this destination's secrets cannot be
    /// produced (#95). Present only while that is true.
    public func secretAttentionFile(destId: UUID) -> URL {
        stateDir.appendingPathComponent("secret-attention-\(destId.uuidString).json", isDirectory: false)
    }

    /// `state/fda-check.json` — result of the helper's Full Disk Access probe.
    public var fdaCheckFile: URL {
        stateDir.appendingPathComponent("fda-check.json", isDirectory: false)
    }

    /// `state/config-migration.json` — the last schema migration this host
    /// wrote to `config.json`, kept until someone acknowledges it
    /// (`docs/data-model.md` §Versioning & migration). Host-local state: the
    /// host that migrated a shared config is the one that must say so.
    public var configMigrationFile: URL {
        stateDir.appendingPathComponent("config-migration.json", isDirectory: false)
    }

    /// `state/preview-tokens.json` — the local, owner-only index behind
    /// short-lived destructive-operation preview tokens.  This is state,
    /// not shared configuration: a token is bound to one machine and must
    /// never be copied with `config.json`.
    public var previewTokensFile: URL {
        stateDir.appendingPathComponent("preview-tokens.json", isDirectory: false)
    }

    /// Serializes destructive-preview token index updates across backup sets.
    public var previewTokensLockFile: URL {
        stateDir.appendingPathComponent("preview-tokens.lock", isDirectory: false)
    }

    /// Serializes the read-modify-write of `schedule-state.json`, which is
    /// one file shared by every set. The per-set locks cannot cover it: two
    /// helper processes operating on *different* sets both rewrite the whole
    /// document, so without this one can clobber the other's entry.
    public var scheduleStateLockFile: URL {
        stateDir.appendingPathComponent("schedule-state.lock", isDirectory: false)
    }

    /// Dedicated stable inode for testing `flock(2)` on the filesystem that
    /// stores schedule state and preview capabilities.
    public var stateHealthLockFile: URL {
        stateDir.appendingPathComponent("health.lock", isDirectory: false)
    }

    /// Health-only scratch below `state/`. Activity inside it does not reach
    /// the app's non-recursive watcher for live state.
    public var stateHealthProbeDir: URL {
        stateDir.appendingPathComponent(".health", isDirectory: true)
    }

    // MARK: - locks/

    public var locksDir: URL {
        root.appendingPathComponent("locks", isDirectory: true)
    }

    /// Owner-only scratch directory used to prove that the lock filesystem
    /// can create and remove a new inode. `StateWatcher` watches `locks/`
    /// non-recursively, so activity inside this directory cannot trigger the
    /// health check that caused it.
    public var lockHealthProbeDir: URL {
        locksDir.appendingPathComponent(".health", isDirectory: true)
    }

    /// `locks/tick.lock` — flock file (see `docs/scheduling.md`).
    public var tickLockFile: URL {
        locksDir.appendingPathComponent("tick.lock", isDirectory: false)
    }

    /// Serializes the verify-launch-terminal-commit sequence for every
    /// destructive operation across all backup sets. Set locks alone cannot
    /// close the audit race because two helpers may own different sets.
    public var destructiveAuditLockFile: URL {
        locksDir.appendingPathComponent("destructive-audit.lock", isDirectory: false)
    }

    /// Serializes run-directory publication with destructive audit scans.
    /// This is distinct from ``destructiveAuditLockFile`` so contention from
    /// another read-only verifier is never mistaken for a live operation.
    public var runPublicationLockFile: URL {
        locksDir.appendingPathComponent("run-publication.lock", isDirectory: false)
    }

    /// Dedicated stable inode used only to verify that the backing
    /// filesystem implements `flock(2)`. It never serializes production
    /// work, so a status probe cannot make a tick skip.
    public var healthLockFile: URL {
        locksDir.appendingPathComponent("health.lock", isDirectory: false)
    }

    /// Serializes Linux file-secret read-modify-write operations.
    /// `locks/global-excludes.lock` — serialises the compare-and-swap in
    /// ``GlobalExcludeStore/save(_:ifUnchangedFrom:)`` with the rename it
    /// guards, and the fixed `.tmp` file both writers would otherwise share.
    ///
    /// Separate from ``configLockFile`` because contention on one must not
    /// be reported as the other: `global-excludes.json` is host-local state
    /// and nothing that edits it touches `config.json`.
    public var globalExcludesLockFile: URL {
        locksDir.appendingPathComponent("global-excludes.lock", isDirectory: false)
    }

    /// `locks/console.lock` — one connect, check-in or disconnect at a time.
    /// Nothing that backs up ever takes it.
    public var consoleLockFile: URL {
        locksDir.appendingPathComponent("console.lock", isDirectory: false)
    }

    public var secretsLockFile: URL {
        locksDir.appendingPathComponent("secrets.lock", isDirectory: false)
    }

    /// `locks/set-<setId>.lock` — flock file (see `docs/scheduling.md`).
    public func setLockFile(setId: UUID) -> URL {
        locksDir.appendingPathComponent("set-\(setId.uuidString).lock", isDirectory: false)
    }

    // MARK: - mounts/ (docs/restic-cli.md §mount)

    /// `mounts/<destId>/` — `restic mount` mountpoint for browsing a repo.
    ///
    /// The path is defined on every platform (it is `root`-relative like all
    /// the others), but mounting is macOS-only in practice: `restic mount`
    /// needs macFUSE there and FUSE on Linux, which a headless host generally
    /// does not have.
    public func mountsDir(destId: UUID) -> URL {
        root.appendingPathComponent("mounts", isDirectory: true)
            .appendingPathComponent(destId.uuidString, isDirectory: true)
    }

    // MARK: - restic cache

    /// restic's cache, redirected via `RESTIC_CACHE_DIR`. Per
    /// `docs/architecture.md` and `docs/restic-cli.md` this is deliberately
    /// **independent of `root`**, since it is a regenerable cache, not app
    /// state:
    /// - macOS: `~/Library/Caches/net.herila.ResticStation/restic`
    /// - Linux: `$XDG_CACHE_HOME/restic-station/restic`, falling back to
    ///   `~/.cache/restic-station/restic`
    public var resticCacheDir: URL {
        Self.resticCacheDir(environment: ProcessInfo.processInfo.environment)
    }

    static func resticCacheDir(environment: [String: String]) -> URL {
        #if os(Linux)
        xdgBaseDirectory(
            variable: "XDG_CACHE_HOME", environment: environment, fallbackHomeRelativeComponents: [".cache"]
        )
            .appendingPathComponent("restic-station", isDirectory: true)
            .appendingPathComponent("restic", isDirectory: true)
        #else
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("net.herila.ResticStation", isDirectory: true)
            .appendingPathComponent("restic", isDirectory: true)
        #endif
    }

    // MARK: - Directory creation

    /// Creates `root`, `runs/`, `state/`, and `locks/` if missing. The root
    /// and all internal lock-owning directories are owner-only regardless of
    /// umask. Missing ancestors are created separately with the process-default
    /// mode so `0700` is not imposed on shared XDG directories such as
    /// `~/.local` and `~/.local/state`. Idempotent.
    public func ensureDirectories() throws {
        try ensureDirectories(syncDirectory: Self.syncDirectory)
    }

    /// Internal seam keeps the ordering of directory durability operations
    /// directly testable without replacing process-wide POSIX functions.
    func ensureDirectories(syncDirectory: (URL) throws -> Void) throws {
        let fileManager = FileManager.default
        let parent = root.deletingLastPathComponent()
        if parent.path != root.path {
            // `createDirectory(..., withIntermediateDirectories: true)` can
            // create several ancestors at once, but does not make any of
            // their directory entries crash-durable. Create and sync each
            // missing component before moving to the next one so a later
            // successful scheduler setup cannot inherit an unsynced
            // `~/.local/state/...` chain from this call.
            try Self.createMissingDirectoriesDurably(
                to: parent,
                fileManager: fileManager,
                syncDirectory: syncDirectory
            )
            if let failure = FileLock.validateTrustedRootParent(for: root) {
                throw failure
            }
        }
        var rootIsDirectory: ObjCBool = false
        let rootExists = fileManager.fileExists(atPath: root.path, isDirectory: &rootIsDirectory)
        let rootWasMissing = !rootExists
        if rootWasMissing || !rootIsDirectory.boolValue {
            do {
                try fileManager.createDirectory(
                    at: root,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                var isDirectory: ObjCBool = false
                guard rootWasMissing,
                      fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    throw error
                }
            }
        }
        // Confirm this boundary on every successful call, not only after the
        // mkdir we happened to observe. A prior call may have made the entry
        // visible and then failed its fsync; visibility alone is not proof
        // that a destructive run's history root will survive power loss.
        try syncDirectory(root)
        if parent.path != root.path {
            try syncDirectory(parent)
        }
        // All three directories own flock inodes, so another uid must never
        // be able to create or replace entries in them. `state/` additionally
        // holds `preview-tokens.json`, which contains live destructive
        // capabilities. Create each child through verified parent descriptors
        // and pin a newly created inode to 0700 after umask. Existing unsafe
        // runs/ or locks/ directories remain untouched so FileLock and live
        // health fail closed rather than silently repairing operator state.
        //
        // `root` is deliberately NOT re-tightened here. An operator's chosen
        // data directory mode is theirs (`scripts/secret-cli-test.sh` pins a
        // pre-existing 755 dir staying 755), and the protection that matters
        // is per-file: the token index is 0600 and refuses to load if it is
        // not. This narrows the exposure without overriding that choice.
        // `state/` is the only directory here that is re-tightened when it
        // already exists, and setup runs *before* the safety-authoritative
        // schedule-state read — `Tick` calls this roughly fifty lines earlier.
        // Silently repairing a group/world-writable `state/` would therefore
        // destroy the very evidence that read fails closed on: by the time
        // anything could refuse, the exposure is gone and the tree looks
        // healthy. That is the check-not-atomic-with-its-use pattern
        // `AGENTS.md` §Safety rule 1 exists to rule out.
        //
        // The refusal lives inside `ensureDirectory`, on the same descriptor
        // it would otherwise tighten, rather than in a pathname check here:
        // a concurrent widen between an `lstat` here and the open there would
        // otherwise slip straight through into a silent repair.
        //
        // `state/` no longer auto-tightens an existing mode either. Refusing
        // cannot be made atomic with a later `fchmodat`, so a directory that
        // both refuses *and* repairs still has an interval in which a widen
        // lands after the check and is erased by the chmod. Not repairing at
        // all removes the interval rather than narrowing it. Benign widening
        // (`0755`) is therefore left in place, exactly as it is for `runs/`
        // and `locks/` — and, like theirs, *not* surfaced by live health
        // either, since `FileLock.verifyDirectory` rejects only group/world
        // write. It is accepted rather than reported: a listable directory
        // exposes nothing another uid can act on, and the protection that
        // matters inside `state/` is per-file. A newly created directory is
        // still pinned to `0700`.
        //
        // Because `Tick` exits at this call, the refusal must also carry the
        // trusted-copy guidance the schedule-state reader would have given;
        // an operator who only chmods and restarts could otherwise admit a
        // forged, checksum-valid watermark.
        let stateGuidance = "Repairing the mode does not make the contents trustworthy: "
            + "the schedule-state checksum is unkeyed, so a forged purge watermark verifies. "
            + "Inspect \(ShellQuoting.quoteIfNeeded(scheduleStateFile.path)) against a trusted "
            + "copy before resuming, and replace it if you cannot account for its current state."

        for (directory, tightenExisting, guidance) in [
            (runsDir, false, String?.none),
            (stateDir, false, String?.some(stateGuidance)),
            (locksDir, false, String?.none),
        ] {
            if let failure = FileLock.ensureDirectory(
                directory,
                parent: root,
                trustedRoot: root,
                mode: 0o700,
                tightenExisting: tightenExisting,
                unsafeExistingGuidance: guidance
            ) {
                throw failure
            }
            // Retry durability even when the entry was already visible: a
            // previous invocation may have failed between mkdir and fsync.
            try syncDirectory(directory)
        }
        try syncDirectory(root)
    }

    /// Creates a missing path one component at a time and commits both the
    /// new directory and its entry in the parent before continuing deeper.
    private static func createMissingDirectoriesDurably(
        to directory: URL,
        fileManager: FileManager,
        syncDirectory: (URL) throws -> Void
    ) throws {
        var missing: [URL] = []
        var cursor = directory.standardizedFileURL
        while !fileManager.fileExists(atPath: cursor.path) {
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { break }
            cursor = parent
        }

        // `cursor` is the first visible boundary. It may be a directory this
        // operation created before an fsync failure on an earlier call, so
        // confirm both its inode and the directory entry that owns it.
        try syncDirectory(cursor)
        let boundaryParent = cursor.deletingLastPathComponent()
        if boundaryParent.path != cursor.path {
            try syncDirectory(boundaryParent)
        }

        for component in missing.reversed() {
            do {
                try fileManager.createDirectory(at: component, withIntermediateDirectories: false)
            } catch {
                // Another Restic Station process may have won the mkdir race.
                // Accept only an actual directory, then provide the same
                // durability confirmation on its behalf.
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: component.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    throw error
                }
            }
            try syncDirectory(component)
            let parent = component.deletingLastPathComponent()
            if parent.path != component.path {
                try syncDirectory(parent)
            }
        }
    }

    private static func syncDirectory(_ directory: URL) throws {
        let descriptor = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw LockFailure(
                path: directory.path,
                operation: "open directory for fsync",
                errnoValue: errno
            )
        }
        defer { close(descriptor) }

        while fsync(descriptor) != 0 {
            let code = errno
            if code == EINTR { continue }
            throw LockFailure(
                path: directory.path,
                operation: "fsync directory",
                errnoValue: code
            )
        }
    }
}
