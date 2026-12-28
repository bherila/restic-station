import AppKit
import Combine
import Foundation
import ResticStationCore

enum UncertainConfigCommitOutcome: Equatable {
    case candidateInstalled(fingerprint: String)
    case differentRevisionInstalled
    case unreadable
}

/// The object every screen builds on (`docs/ui-spec.md` §Shell): it owns the
/// loaded `AppConfig`, the live on-disk state (`StateWatcher`), the launchd
/// registration (`LaunchdManager`), helper invocation (`HelperInvoker`), and
/// the derived health values the menu bar and the set list render.
///
/// Two rules it exists to enforce:
///
/// 1. **All mutations go config-edit → save → (if schedule-relevant)
///    kickstart tick.** `saveConfig(_:)` is the only writer of `config.json`;
///    it validates first (so an invalid draft can never reach disk) and asks
///    `ConfigDiff` whether launchd needs to hear about the change.
/// 2. **The app never computes schedules** (`docs/scheduling.md` §What the
///    app does). `SetHealth.nextDue` is display-only; the helper's `tick`
///    remains the sole decider of what actually runs.
///
/// Derived state is recomputed on demand — when config changes, when
/// `StateWatcher` publishes, when the launchd status is refreshed, and
/// whenever a window or the menu appears (`refresh()`). There is no timer:
/// per T12, the app must be idle when nothing is happening, and the only
/// purely time-driven transition (a destination crossing its staleness
/// threshold) is a day-scale event that `refresh()` picks up.
@MainActor
final class AppModel: ObservableObject {

    // MARK: - Published state

    /// The loaded configuration, **as written** — every per-machine
    /// `machines` override still on it. This is the value the editors read
    /// and `saveConfig(_:)` writes back, which is what keeps round-tripping
    /// safe: machine-aware editors mutate only the selected sparse override,
    /// and ordinary edits must never drop overrides they do not touch.
    /// Read-only to views; edits go through `saveConfig(_:)` /
    /// `updateConfig(_:)`.
    @Published private(set) var config: AppConfig
    /// Byte revision of `config.json` from which ``config`` was decoded.
    /// Every editor carries this token back to its save; it advances only
    /// after a successful save or an explicit reload.
    @Published private(set) var configFingerprint: String
    /// A watcher observed a different on-disk revision. The in-memory value
    /// is deliberately retained until the operator reloads, so an open draft
    /// cannot silently change underneath them and its old token still fails
    /// compare-and-swap.
    @Published private(set) var configChangedOnDisk = false
    /// **What this machine backs up** (`ResolvedConfig.Scope.scheduling`):
    /// overrides applied, sets and destinations this machine does not run
    /// removed, `resticPath` filled in from `machine.json`.
    ///
    /// Health, staleness and the menu bar read this one, so the app shows
    /// what this machine actually does. Anything that *names a repository*
    /// reads ``addressableConfig`` instead; anything *edited* reads `config`.
    @Published private(set) var resolvedConfig: AppConfig
    /// **Every repository this machine can address**
    /// (`ResolvedConfig.Scope.addressable`): the same overrides applied, but
    /// nothing dropped.
    ///
    /// Every read-only query and utility that names a repository goes
    /// through this — the restore browser, maintenance sizes and
    /// `forget --dry-run`, "Initialize repository". Using `config` there
    /// would address the *shared* `repoURL` instead of this machine's, and
    /// using `resolvedConfig` would hide repositories on a host that
    /// disables its sets.
    @Published private(set) var addressableConfig: ResolvedConfig
    /// This host's `machine.json`. Never shared between machines.
    @Published private(set) var machine: MachineConfig
    /// Non-`nil` when `config.json` exists but could not be loaded (corrupt,
    /// invalid, or written by a newer build). While set, saving is refused —
    /// overwriting a config we failed to understand would destroy the user's
    /// backup definitions.
    @Published private(set) var configLoadError: String?
    /// Why `config.json` itself failed its last load or reload (`nil` once
    /// it loads). Unlike `configLoadError`, never set by a `machine.json`
    /// failure — this is what tells the set list and the menu bar that the
    /// sets they show are missing or stale, not absent.
    @Published private(set) var configFileProblem: ConfigFileProblem?
    /// `config.json` is at an older schema and this app has not been told
    /// it may rewrite it (#161). Settings stay read-only until the user
    /// confirms `upgradeConfigSchema()`; the helper may still migrate the
    /// file on its own, which `stateWatcher.configMigration` then reports.
    @Published private(set) var pendingSchemaUpgrade: SchemaUpgradeOffer?
    /// The last migration this host wrote, while it still needs
    /// acknowledging. Mirrored from `stateWatcher` so views observing only
    /// this model redraw when it appears or clears.
    @Published private(set) var unacknowledgedConfigMigration: ConfigMigrationRecord?
    /// Why the last answer to that warning was not recorded. Shown in its
    /// banner.
    @Published private(set) var migrationAcknowledgementError: String?
    /// Set by `upgradeConfigSchema()`: from then on a reload may migrate.
    private var schemaUpgradeConfirmed = false
    /// True only when config.json itself failed to load or reload. Kept
    /// separate from the combined operator-facing error, which can also
    /// contain a machine.json failure that Reload Settings cannot repair.
    private var configReloadRequired: Bool
    /// Non-`nil` when `machine.json` exists but could not be read. Tracked
    /// separately from `configLoadError` because it blocks a *different*
    /// write: `machine` is only a generated fallback while this is set, so
    /// persisting it — which restic discovery in Settings would otherwise do
    /// on its own — would overwrite the user's real `machineId` with a guess.
    @Published private(set) var machineLoadError: String?
    /// Last save/validation failure, for surfacing in the UI.
    @Published private(set) var lastConfigError: String?

    /// A set editor can disappear because the window closed or the sidebar
    /// changed, without getting an opportunity to await its secret rollback.
    /// The model takes ownership of those tokens before the view is torn
    /// down and surfaces any failed retry in every surviving app scene.
    @Published var pendingSecretRollbackError: String? {
        didSet {
            guard oldValue != pendingSecretRollbackError else { return }
            recomputeDerivedState()
        }
    }

    /// Each inner array is one editor session and must be unwound in reverse
    /// order. Keeping batches separate lets a failed older session remain
    /// queued while a later disappearing editor is unwound first.
    var pendingSecretRollbackBatches: [[DestinationSecretsRollback]] = []
    var pendingSecretRollbackTask: Task<Void, Never>?
    /// Rollbacks produced by an async destination save are parked here before
    /// control returns to SwiftUI. The view claims them synchronously only if
    /// its parent editor session is still alive.
    var activeSecretEditorSessions: Set<UUID> = []
    var unclaimedSecretEditorRollbacks: [UUID: [DestinationSecretsRollback]] = [:]
    /// Claimed tokens remain indexed here while SwiftUI owns the matching
    /// value copies, so one editor can detect a newer live mutation before
    /// attempting an out-of-order explicit Revert.
    var claimedSecretEditorRollbacks: [UUID: [DestinationSecretsRollback]] = [:]
    /// Field ownership registered before an editor awaits the secret backend.
    /// This closes the interval before a completed transaction can be parked
    /// as a rollback token; explicit older Reverts must wait for these too.
    var inFlightSecretEditorMutations: [UUID: [UUID: SecretEditorMutationIntent]] = [:]
    /// Rollbacks removed from the pending queue for targeted/explicit
    /// restoration remain visible here across the backend await. Without
    /// this ownership, another editor could overtake the dequeued link while
    /// both operations contend for secrets.lock.
    var inFlightSecretRollbackRestorations: [UInt64: DestinationSecretsRollback] = [:]
    var inFlightSecretRollbackWaiters: [CheckedContinuation<Void, Never>] = []
    /// Global mutation order, independent of which SwiftUI editor happens to
    /// disappear first. Rollback and commit cutoffs use these sequence values
    /// to preserve cross-window credential causality.
    var nextSecretRollbackSequence: UInt64 = 0
    var committedPasswordRollbackSequence: [UUID: UInt64] = [:]
    var committedSecretEnvRollbackSequence: [UUID: UInt64] = [:]
    /// Monotonic request identity for reloads that leave the main actor while
    /// waiting on config.lock. Only the newest request may publish state.
    private var configReloadGeneration: UInt64 = 0

    /// One entry per configured set, in config order.
    @Published private(set) var setHealths: [SetHealth] = []
    @Published private(set) var overdueSetIDs: Set<UUID> = []

    var scheduleWarning: String? {
        guard !resolvedConfig.sets.isEmpty, scheduleStateFailure == nil, configLoadError == nil else { return nil }
        if !launchd.isEnabled { return launchd.diagnostic ?? "Check background agent registration." }
        if launchd.loadState == .legacyConflict { return "The older agent is blocking the calendar. Choose Recover Calendar in Schedules." }
        if let error = launchd.calendarError { return error }
        if launchd.loadState == .outdated { return "The loaded calendar does not match your schedules. Repair it in Schedules." }
        if launchd.loadState == .launchFailed { return LaunchctlCommand.launchFailureMessage }
        if launchd.loadState.needsAttention {
            return launchd.loadState == .missing
                ? "The background agent is enabled but macOS hasn’t loaded it."
                : "Couldn’t verify the background agent. Check the schedule again."
        }
        if !overdueSetIDs.isEmpty { return "One or more backups are overdue on this Mac." }
        return nil
    }

    /// Drives the menu bar icon (`docs/ui-spec.md` §Menu bar).
    @Published private(set) var appHealth: AppHealth = .idle

    /// restic binary status for the Settings pane. Discovery itself (probing
    /// `/opt/homebrew/bin` etc.) is T18's `ResticDiscovery`; this only
    /// validates the path already recorded in `AppModel.resticPath`.
    @Published private(set) var resticStatus: ResticStatus = .unknown

    /// Result of the most recent helper invocation started from the UI, so a
    /// "Back Up Now" that comes back `.busy` or `.failed` can be surfaced.
    @Published private(set) var lastHelperMessage: HelperMessage?

    /// Sets with a helper invocation started from this app that has not yet
    /// returned. Union'd with the live `current-run-*.json` state to decide
    /// whether an action is available: there is a short window between
    /// spawning the helper and the run's state file appearing, and a second
    /// click in that window would just collide on the per-set lock.
    @Published private(set) var pendingActionSetIds: Set<UUID> = []

    // MARK: - Collaborators

    let paths: AppPaths
    let configStore: ConfigStore
    let machineStore: MachineStore
    let stateStore: StateStore
    let runStore: RunStore
    let stateWatcher: StateWatcher
    let launchd: LaunchdManager
    let helper: HelperInvoker
    /// Kept here and not in its pane: connecting goes on while the person is
    /// in the browser, also when the Settings window is closed meanwhile.
    let console = ConsoleModel()
    let remoteChanges = RemoteChangesModel()
    let configSnapshotLoader: @Sendable () async throws -> ConfigSnapshot
    let configRevisionLoader: @Sendable () async throws -> String
    /// Injectable only so transaction tests can deterministically race a
    /// secret mutation with a raw fleet replacement. Production builds use
    /// the same factory as the helper.
    let secretStoreFactory: () throws -> any SecretStore

    /// The minimum restic the docs require (`docs/restic-cli.md` §version).
    static let minimumResticVersion = "0.17.0"

    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private var cancellables: Set<AnyCancellable> = []
    private var hasStarted = false
    private var healthRefreshTask: Task<Void, Never>?
    /// A stopped heartbeat creates no filesystem event. Re-evaluate against
    /// uptime often enough for the menu bar to turn yellow at the same bound
    /// as the CLI without polling or rewriting any state.
    private static let healthRefreshIntervalNanoseconds: UInt64 = 30_000_000_000

    // MARK: - Init

    init(
        paths: AppPaths = .default(),
        launchd: LaunchdManager? = nil,
        helper: HelperInvoker = HelperInvoker(),
        secretStoreFactory: (() throws -> any SecretStore)? = nil,
        configSnapshotLoader: (@Sendable () async throws -> ConfigSnapshot)? = nil,
        configRevisionLoader: (@Sendable () async throws -> String)? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        let configStore = ConfigStore(paths: paths)
        self.configStore = configStore
        self.machineStore = MachineStore(paths: paths)
        self.stateStore = StateStore(paths: paths)
        self.runStore = RunStore(paths: paths)
        self.stateWatcher = StateWatcher(
            paths: paths,
            runStore: RunStore(paths: paths),
            stateStore: StateStore(paths: paths)
        )
        self.launchd = launchd ?? LaunchdManager()
        self.helper = helper
        self.configSnapshotLoader = configSnapshotLoader ?? {
            try await configStore.snapshotAsync()
        }
        self.configRevisionLoader = configRevisionLoader ?? {
            try await configStore.currentFileFingerprintAsync()
        }
        self.secretStoreFactory = secretStoreFactory ?? {
            try SecretStoreFactory.make(
                paths: paths,
                runner: DefaultProcessRunner(),
                helperExecutablePath: HelperInvoker.helperURL.path
            )
        }
        self.calendar = calendar
        self.now = now

        // **Config first, machine second.** `ConfigStore.load()` may run the
        // schema migration, which moves `resticPath` out of `config.json`
        // and into `machine.json`. Reading the machine identity beforehand
        // would capture it without that path, so the first session after an
        // upgrade would resolve `resticPath == nil` and report restic as
        // missing until the app was restarted.
        //
        // Failures are accumulated locally: `self.configLoadError` cannot be
        // *read* until every stored property is initialized, and the machine
        // branch below needs to append to whatever the config branch found.
        var loadFailures: [String] = []
        var configReloadRequired = false
        var configFileProblem: ConfigFileProblem?

        let loadedConfig: AppConfig
        let loadedConfigFingerprint: String
        do {
            // Startup is main-actor isolated, so it must never enter the
            // config lock's bounded polling loop. Atomic replacement makes
            // this immediate whole-file read safe as an initial view; a
            // legacy schema is migrated asynchronously from start().
            let snapshot = try configStore.reconciliationSnapshot()
            loadedConfig = snapshot.config
            loadedConfigFingerprint = snapshot.fingerprint
            configReloadRequired = snapshot.config.version < AppConfig.baselineVersion
        } catch {
            // A default, empty config keeps the UI alive and explainable;
            // `configLoadError` blocks writes so nothing is clobbered.
            loadedConfig = AppConfig()
            loadedConfigFingerprint = configStore.fileFingerprint()
            configReloadRequired = true
            configFileProblem = ConfigFileProblem(error)
            loadFailures.append(Self.describe(configLoadFailure: error, path: paths.configFile.path))
        }

        // A machine identity we cannot read is not fatal — the app still
        // shows and edits the shared config — but no overrides can apply, so
        // it blocks writes to both files for the same reason a bad config
        // does. `machineLoadError` is what stops `updateMachine(_:)` from
        // overwriting the unreadable file with the generated fallback below.
        let loadedMachine: MachineConfig
        do {
            loadedMachine = try machineStore.load()
        } catch {
            loadedMachine = MachineConfig(machineId: MachineIdentity.generate())
            let description = Self.describe(machineLoadFailure: error, path: paths.machineFile.path)
            self.machineLoadError = description
            // Appended, not assigned: when *both* files failed, the config
            // diagnosis is the one that explains why the user's backup sets
            // have vanished from the UI, and overwriting it would leave them
            // reading about machine.json instead.
            loadFailures.append(description)
        }

        self.configLoadError = loadFailures.isEmpty ? nil : loadFailures.joined(separator: "\n\n")
        self.configReloadRequired = configReloadRequired
        self.configFileProblem = configFileProblem
        self.pendingSchemaUpgrade = configFileProblem == nil
            ? SchemaUpgradeOffer(fileVersion: loadedConfig.version)
            : nil

        self.machine = loadedMachine
        self.config = loadedConfig
        self.configFingerprint = loadedConfigFingerprint
        self.resolvedConfig = loadedConfig.resolved(for: loadedMachine).config
        self.addressableConfig = loadedConfig.addressable(for: loadedMachine)
        stateWatcher.updateConfiguredSetIds(Set(resolvedConfig.sets.map(\.id)))

        observeCollaborators()

        // Derive once before the first render: the menu bar icon is drawn
        // from `appHealth` and can be the only visible part of the app at
        // launch. Reading state before `start()` is safe — every
        // `StateStore`/`RunStore` read tolerates missing files.
        stateWatcher.reloadNow()
        recomputeDerivedState()
    }

    // MARK: - Lifecycle

    /// Starts the state watcher and performs the first derivation. Idempotent
    /// — SwiftUI can call it from more than one `onAppear`.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        stateWatcher.start()
        launchd.refreshStatus()
        recomputeDerivedState()
        healthRefreshTask = Task { @MainActor [weak self] in
            var intervals = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.healthRefreshIntervalNanoseconds)
                guard !Task.isCancelled else { return }
                guard let self else { return }
                intervals += 1
                if intervals.isMultiple(of: 4) { self.launchd.refreshStatus() }
                await self.stateWatcher.refreshAuditHealthOffMain()
                self.recomputeDerivedState()
            }
        }
        if configReloadRequired {
            Task { await reloadConfigFromDisk() }
        }
        Task { await refreshResticInfo() }
    }

    func stop() {
        guard hasStarted else { return }
        hasStarted = false
        healthRefreshTask?.cancel()
        healthRefreshTask = nil
        stateWatcher.stop()
    }

    /// Cheap re-read of everything that has no change notification of its own
    /// (the launchd status can be flipped behind our back in System
    /// Settings), plus a re-derivation against the current clock. Call it
    /// when a window or the menu becomes visible.
    func refresh() {
        launchd.refreshStatus()
        stateWatcher.reloadNow()
        recomputeDerivedState()
    }

    // MARK: - Config schema (#161)

    /// The user confirmed rewriting `config.json` at this build's schema.
    /// The migration itself is `ConfigStore`'s, reached through the normal
    /// migrating reload, so it keeps its backup-before-overwrite ordering
    /// and records `state/config-migration.json` like any other.
    func upgradeConfigSchema() async {
        schemaUpgradeConfirmed = true
        await reloadConfigFromDisk()
    }

    /// Clears the post-migration warning once every machine sharing the
    /// config runs a build that reads it.
    ///
    /// Only the warning the banner showed. One that another process has
    /// replaced since stays, and the banner says why.
    func acknowledgeConfigMigration() {
        guard let shown = unacknowledgedConfigMigration else { return }
        var failure: String?
        do {
            try configStore.acknowledgeMigration(shown: shown)
        } catch ConfigStoreError.writeLockBusy {
            failure = "Another process is changing config.json, so this was not recorded. Try again."
        } catch ConfigStoreError.migrationWarningChanged {
            failure = "config.json changed after this warning was shown, so your answer was not recorded. "
                + "Read the warning again. If it still says the same, reload settings first."
        } catch {
            failure = "Could not record the acknowledgement in \(paths.configMigrationFile.path): \(error)"
        }
        stateWatcher.reloadNow()
        recomputeDerivedState()
        // Last, because a changed warning clears it.
        migrationAcknowledgementError = failure
    }

    // MARK: - Config

    /// Validates, persists, and — when the change can affect what the next
    /// tick does — asks launchd to run one now instead of within
    /// `StartInterval`.
    @discardableResult
    func saveConfig(
        _ newConfig: AppConfig,
        ifUnchangedFrom expectedFingerprint: String? = nil
    ) throws -> String {
        if let configLoadError {
            throw AppModelError.configUnreadable(configLoadError)
        }
        if let pendingSchemaUpgrade {
            throw AppModelError.configUnreadable(pendingSchemaUpgrade.readOnlyReason)
        }
        if configReloadRequired {
            throw AppModelError.configUnreadable(
                "Settings are still being migrated. Wait for Reload Settings to finish before saving."
            )
        }
        // The model has to hold what the save writes: a v6 file is saved as v5.
        let newConfig = configStore.asWritten(newConfig)
        let editFingerprint = expectedFingerprint ?? configFingerprint
        let installedFingerprint: String
        do {
            try newConfig.validate()
            installedFingerprint = try configStore.save(
                newConfig,
                ifUnchangedFrom: editFingerprint
            )
        } catch {
            if let storeError = error as? ConfigStoreError,
               storeError.commitMayBeUncertain {
                switch reconcileUncertainConfigCommit(candidate: newConfig) {
                case .candidateInstalled(let fingerprint):
                    // Recovery failed noisily, but the exact candidate is
                    // live. Adopt it so callers commit their paired secret
                    // mutations instead of rolling them back underneath it.
                    installedFingerprint = fingerprint
                case .differentRevisionInstalled:
                    configChangedOnDisk = true
                    lastConfigError = "\(ConfigStoreError.changedOnDisk)"
                    throw ConfigStoreError.changedOnDisk
                case .unreadable:
                    lastConfigError = "\(error)"
                    throw error
                }
            } else {
                if let storeError = error as? ConfigStoreError,
                   storeError.isRevisionConflict {
                    configChangedOnDisk = true
                }
                lastConfigError = "\(error)"
                throw error
            }
        }

        let previous = config
        let previousResticPath = resticPath
        // Any reload that left the main actor before this successful save
        // began is now stale, even if its snapshot and disk revalidation
        // matched each other. It must not publish over this newer model state.
        configReloadGeneration &+= 1
        config = newConfig
        configFingerprint = installedFingerprint
        configChangedOnDisk = false
        resolvedConfig = newConfig.resolved(for: machine).config
        addressableConfig = newConfig.addressable(for: machine)
        stateWatcher.updateConfiguredSetIds(Set(resolvedConfig.sets.map(\.id)))
        lastConfigError = nil
        recomputeDerivedState()

        if ConfigDiff.isScheduleRelevantChange(from: previous, to: newConfig) {
            launchd.scheduleChanged()
        }
        if previousResticPath != resticPath {
            Task { await refreshResticInfo() }
        }
        return installedFingerprint
    }

    /// Read back the live bytes after a failed atomic-replacement recovery
    /// without waiting on config.lock on the main actor.
    /// A semantic candidate match is enough: ConfigStore's encoder is stable,
    /// while an external writer may have serialized equivalent JSON bytes.
    func reconcileUncertainConfigCommit(candidate: AppConfig) -> UncertainConfigCommitOutcome {
        do {
            let snapshot = try configStore.reconciliationSnapshot()
            if snapshot.config == candidate {
                return .candidateInstalled(fingerprint: snapshot.fingerprint)
            }
            return .differentRevisionInstalled
        } catch {
            return .unreadable
        }
    }

    /// Adopts the latest valid on-disk configuration after the watcher has
    /// surfaced a replacement. A failed reload retains the last understood
    /// config and blocks every save, so corrupt fleet-sync output cannot be
    /// overwritten by an open window.
    func reloadConfigFromDisk() async {
        configReloadGeneration &+= 1
        let requestGeneration = configReloadGeneration
        let watcherRevisionAtStart = stateWatcher.configFileRevision
        do {
            // Until the user confirms the upgrade, read an older-schema file
            // as it is (no lock, no migration) instead of through the
            // migrating loader — the app never rewrites the shared config
            // without asking (#161).
            let snapshot: ConfigSnapshot
            if !schemaUpgradeConfirmed,
               let unmigrated = try? configStore.reconciliationSnapshot(),
               unmigrated.config.version < AppConfig.baselineVersion {
                snapshot = unmigrated
            } else {
                snapshot = try await configSnapshotLoader()
            }
            guard requestGeneration == configReloadGeneration else { return }
            let liveFingerprint = try await configRevisionLoader()
            guard requestGeneration == configReloadGeneration else { return }
            guard liveFingerprint == snapshot.fingerprint,
                  stateWatcher.configFileRevision == watcherRevisionAtStart else {
                configChangedOnDisk = true
                lastConfigError = "Settings changed again while Reload Settings was reading them. Reload again."
                return
            }
            let previous = config
            let previousResticPath = resticPath

            // snapshot() may migrate a legacy top-level resticPath into
            // machine.json. Resolve the migrated config against the machine
            // bytes *after* that write, while retaining an in-memory machine
            // and an explicit diagnostic if the refreshed file is invalid.
            let refreshedMachine: MachineConfig
            do {
                refreshedMachine = try machineStore.load()
                machineLoadError = nil
            } catch {
                refreshedMachine = machine
                machineLoadError = Self.describe(
                    machineLoadFailure: error,
                    path: paths.machineFile.path
                )
            }

            machine = refreshedMachine
            let oldResolved = resolvedConfig
            config = snapshot.config
            configFingerprint = snapshot.fingerprint
            // snapshot() intentionally returns an unmigrated legacy config
            // when config.lock is structurally unavailable. Keep writes
            // blocked until a later reload can actually install the current
            // schema; repairing the lock alone need not change the file hash.
            configReloadRequired = snapshot.config.version < AppConfig.baselineVersion
            pendingSchemaUpgrade = schemaUpgradeConfirmed
                ? nil
                : SchemaUpgradeOffer(fileVersion: snapshot.config.version)
            // A pending upgrade has its own banner; "changed on disk" is for
            // the lock-unavailable case below, where Reload is the remedy.
            configChangedOnDisk = configReloadRequired && pendingSchemaUpgrade == nil
            configLoadError = machineLoadError
            configFileProblem = nil
            resolvedConfig = snapshot.config.resolved(for: refreshedMachine).config
            addressableConfig = snapshot.config.addressable(for: refreshedMachine)
            stateWatcher.updateConfiguredSetIds(Set(resolvedConfig.sets.map(\.id)))
            lastConfigError = configReloadRequired && pendingSchemaUpgrade == nil
                ? "Settings still use an older schema because config.lock could not be used. Repair the lock, then reload settings."
                : nil
            recomputeDerivedState()

            if ConfigDiff.isScheduleRelevantChange(from: previous, to: snapshot.config)
                || ConfigDiff.isScheduleRelevantChange(from: oldResolved, to: resolvedConfig) {
                launchd.scheduleChanged()
            }
            if previousResticPath != resticPath {
                Task { await refreshResticInfo() }
            }
        } catch {
            guard requestGeneration == configReloadGeneration else { return }
            let detail = Self.describe(configLoadFailure: error, path: paths.configFile.path)
            configLoadError = [detail, machineLoadError].compactMap { $0 }.joined(separator: "\n\n")
            configFileProblem = ConfigFileProblem(error)
            recomputeDerivedState()
            configReloadRequired = true
            configChangedOnDisk = true
            lastConfigError = "Reload failed: \(error)"
        }
    }

    /// Makes the global reload affordance visible when an editor's stale
    /// preflight notices a replacement before the watcher publishes it.
    func noteConfigChangedOnDisk() {
        configChangedOnDisk = true
    }

    /// Persists an edit to `machine.json` — the host-local half of the
    /// configuration (`docs/data-model.md` §machine.json). Kept separate
    /// from `saveConfig(_:)` because the two files have different lifetimes:
    /// `config.json` is shared across every machine, this one never leaves
    /// the host.
    ///
    /// **This method never writes an identity.** `machine.machineId` here may
    /// be `RESTIC_STATION_MACHINE_ID`'s temporary value — the two-profiles
    /// feature — and this path is reached *automatically* by restic
    /// discovery, not by a user asking to save anything, so persisting it
    /// would silently and permanently rebind the host to a profile it was
    /// only visiting. `savePreservingIdentity(_:)` writes every other field
    /// and keeps the id that is already on disk; the override keeps applying
    /// in memory, which is the whole point of it.
    func updateMachine(_ mutate: (inout MachineConfig) -> Void) throws {
        // While `machine.json` is unreadable, `machine` is a *generated
        // fallback*, not the user's identity. Writing it back would replace
        // a `machineId` we merely failed to parse with one we invented, and
        // every per-machine override keyed to the real id would silently
        // stop applying. Restic discovery in Settings reaches this path on
        // its own, without the user asking to save anything, so the guard
        // has to live here rather than in the callers.
        if let machineLoadError {
            throw AppModelError.machineUnreadable(machineLoadError)
        }

        var draft = machine
        mutate(&draft)
        guard draft != machine else { return }

        let persisted: MachineConfig
        do {
            persisted = try machineStore.savePreservingIdentity(draft)
        } catch {
            lastConfigError = "\(error)"
            throw error
        }

        // Take every field from what was actually written, then restore the
        // in-memory (possibly overridden) id — so this machine keeps
        // resolving against the profile it was launched with.
        var updated = persisted
        updated.machineId = machine.machineId

        let previousResticPath = resticPath
        let oldResolved = resolvedConfig
        machine = updated
        resolvedConfig = config.resolved(for: updated).config
        addressableConfig = config.addressable(for: updated)
        stateWatcher.updateConfiguredSetIds(Set(resolvedConfig.sets.map(\.id)))
        lastConfigError = nil
        recomputeDerivedState()

        if previousResticPath != resticPath || ConfigDiff.isScheduleRelevantChange(from: oldResolved, to: resolvedConfig) {
            launchd.scheduleChanged()
        }
        if previousResticPath != resticPath {
            Task { await refreshResticInfo() }
        }
    }

    /// The restic binary this machine will actually use: `machine.json`'s
    /// path, else the deprecated `AppModel.resticPath` fallback. Always read
    /// this rather than either field directly.
    var resticPath: String? {
        resolvedConfig.resticPath
    }

    /// The preserved fail-closed schedule-state diagnosis, surfaced by both
    /// window and menu-bar UI. `nil` also covers a legitimately absent file.
    var scheduleStateFailure: ScheduleStateReadFailure? {
        stateWatcher.scheduleStateFailure
    }

    /// `saveConfig` over an inout draft, for call sites that only want to
    /// flip one field.
    func updateConfig(_ mutate: (inout AppConfig) -> Void) throws {
        var draft = config
        mutate(&draft)
        guard draft != config else { return }
        try saveConfig(draft)
    }

    /// Bound to `MenuBarExtra(isInserted:)` and the General settings toggle.
    /// A failed save (only possible when the on-disk config is unreadable) is
    /// recorded in `lastConfigError` rather than thrown — a toggle binding
    /// has nowhere to throw to.
    var showMenuBarIcon: Bool {
        get { config.showMenuBarIcon }
        set {
            do {
                try updateConfig { $0.showMenuBarIcon = newValue }
            } catch {
                lastConfigError = "\(error)"
                objectWillChange.send()
            }
        }
    }

    // MARK: - Health

    func setHealth(for setId: UUID) -> SetHealth? {
        setHealths.first { $0.setId == setId }
    }

    /// `true` when an operation for this set is (or is about to be) in
    /// flight — the disabled condition for per-set actions.
    func isBusy(setId: UUID) -> Bool {
        pendingActionSetIds.contains(setId) || stateWatcher.currentRuns[setId] != nil
    }

    private func recomputeDerivedState() {
        // A check-in in the background may have found a change that waits for a yes.
        console.reload(load: { [paths] in try ConsoleStore(paths: paths).load() })
        // The file's version is known only while the loaded config is what is
        // on disk; otherwise the warning stays.
        let onDiskVersion = configFileProblem == nil && stateWatcher.configFileFingerprint == configFingerprint
            ? config.version
            : nil
        let migration = stateWatcher.configMigration
            .flatMap { $0.needsAcknowledgement ? $0.current(forFileAt: onDiskVersion) : nil }
        if unacknowledgedConfigMigration != migration {
            unacknowledgedConfigMigration = migration
            migrationAcknowledgementError = nil
        }
        let currentDate = now()
        // Resolved, not raw: a set this machine does not run has no health
        // to report here, and a destination disabled on this machine must
        // not raise a staleness warning for a repo it never writes to.
        // A `current-run-*.json` whose process is gone or whose heartbeat is
        // stale is not healthy in-flight work. The menu bar and CLI share
        // this predicate, so they cannot disagree about whether the machine
        // is busy.
        let runLiveness: (CurrentRunState) -> CurrentRunLiveness = { [runStore] in
            runStore.liveness(ofCurrentRun: $0)
        }
        setHealths = HealthDerivation.setHealths(
            config: resolvedConfig,
            recentRuns: stateWatcher.recentRuns,
            currentRuns: stateWatcher.currentRuns,
            repoStatuses: stateWatcher.repoStatuses,
            scheduleState: stateWatcher.scheduleState,
            now: currentDate,
            calendar: calendar,
            visibleSince: paths.configurationVisibleSince(),
            secretAttention: stateWatcher.secretAttention,
            runLiveness: runLiveness
        )
        overdueSetIDs = Set(setHealths.filter {
            Self.scheduleOverdue(nextDue: $0.nextDue, firstBackupOverdue: $0.firstBackupOverdue,
                                 busy: $0.isRunning || pendingActionSetIds.contains($0.setId), now: currentDate)
        }.map(\.setId))
        let derivedHealth = HealthDerivation.appHealth(
            setHealths: setHealths,
            runsInFlight: Array(stateWatcher.currentRuns.values),
            // Only a *definite* denial is a warning: a missing
            // `fda-check.json` means the probe has never run (or does not
            // apply on this platform), which the Permissions pane reports as
            // "unknown" (T18) rather than as a problem. The rule lives in
            // Core so the Linux build is held to it too (T25).
            fullDiskAccessDenied: HealthDerivation.fullDiskAccessDenied(from: stateWatcher.fdaCheck),
            backgroundAgentEnabled: launchd.isEnabled && !launchd.loadState.needsAttention,
            // Probed by `StateWatcher`, not just by `status --json`, and
            // refreshed by a dedicated `locks/` watch. A lock failure can
            // prevent the state/run writes that drive every other refresh,
            // so the menu bar must not depend on those writes to turn red.
            lockingBroken: stateWatcher.lockingFailure != nil,
            // Schedule state includes destructive purge watermarks. Losing
            // or distrusting it is the same critical safety class as an
            // unresolved destructive run audit, and outranks active work.
            destructiveAuditFailure: !stateWatcher.auditFailures.isEmpty
                || stateWatcher.auditVerificationFailed
                || stateWatcher.scheduleStateFailure != nil,
            configMigrationUnacknowledged: migration != nil,
            runLiveness: runLiveness
        )
        // A failed abandoned-edit rollback can leave scheduled backups using
        // credentials that do not match config. Keep the menu-bar glyph red
        // only for destructive-audit failures, otherwise make this warning
        // visible even when no app window survives.
        appHealth = Self.health(
            derivedHealth == .idle && scheduleWarning != nil ? .warning : derivedHealth,
            pendingSecretRollbackError: pendingSecretRollbackError,
            configFileProblem: configFileProblem
        )
    }

    /// Display only. Give launchd two ticks for catch-up. A new set has a
    /// sentinel due date and uses Core’s separate first-backup grace period.
    nonisolated static func scheduleOverdue(nextDue: Date, firstBackupOverdue: Bool, busy: Bool, now: Date) -> Bool {
        guard !busy else { return false }
        if nextDue == .distantPast { return firstBackupOverdue }
        return now.timeIntervalSince(nextDue) >= 240
    }

    /// A config this app cannot read means scheduled backups on this
    /// machine have stopped (the helper refuses it too), so it is a warning
    /// even though every set-level signal looks quiet.
    static func health(
        _ derivedHealth: AppHealth,
        pendingSecretRollbackError: String?,
        configFileProblem: ConfigFileProblem? = nil
    ) -> AppHealth {
        guard derivedHealth != .critical else { return derivedHealth }
        return pendingSecretRollbackError == nil && configFileProblem == nil
            ? derivedHealth
            : .warning
    }

    /// `StateWatcher` and `LaunchdManager` are nested `ObservableObject`s;
    /// SwiftUI does not propagate their changes through this one, and their
    /// values feed every derived property here. The `DispatchQueue.main` hop
    /// is what makes this correct rather than off-by-one:
    /// `objectWillChange` fires *before* the new value is stored, so
    /// recomputing synchronously would read the old state. (Main queue, not
    /// `RunLoop.main`: run-loop scheduling stalls while a menu is tracking
    /// events.)
    private func observeCollaborators() {
        for publisher in [stateWatcher.objectWillChange, launchd.objectWillChange] {
            publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    // Delivered on the main queue, i.e. the main actor's
                    // executor — same reasoning as `StateWatcher`'s handlers.
                    MainActor.assumeIsolated {
                        self?.recomputeDerivedState()
                    }
                }
                .store(in: &cancellables)
        }

        stateWatcher.$configFileFingerprint
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] observedFingerprint in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Settings are read-only while an upgrade is pending, so
                    // no draft can be overwritten by following the file.
                    // Following it matters: the background helper may have
                    // just migrated it, and the offer must not outlive that.
                    if self.pendingSchemaUpgrade != nil {
                        if observedFingerprint != self.configFingerprint {
                            Task { await self.reloadConfigFromDisk() }
                        }
                        return
                    }
                    // A failed reload must retain the only production reload
                    // affordance even if fleet sync restores the exact bytes
                    // already represented by `configFingerprint`.
                    self.configChangedOnDisk = self.configReloadRequired
                        || observedFingerprint != self.configFingerprint
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Actions

    /// "Back Up Now" for one set (`docs/scheduling.md`: the app invokes
    /// `restic-station-helper run-set`, it never runs restic itself).
    /// Fire-and-forget: progress arrives through `StateWatcher`, and only the
    /// final outcome line is recorded here.
    func backUpNow(setId: UUID) {
        // This is the process-wide guard, not merely presentation state: any
        // current or future UI entry point must fail closed while destructive
        // schedule bookkeeping needs recovery.
        guard backUpNowUnavailableReason(setId: setId) == nil else { return }
        let setName = config.sets.first { $0.id == setId }?.name ?? "backup set"
        pendingActionSetIds.insert(setId)
        Task { [helper] in
            let result = await helper.backUpNow(setId: setId)
            pendingActionSetIds.remove(setId)
            lastHelperMessage = HelperMessage(setId: setId, setName: setName, result: result, at: now())
            // The helper writes state as it goes, but the final write may
            // land while the watcher's debounce is idle — re-read once.
            refresh()
        }
    }

    func retryMirror(setId: UUID, destId: UUID, expectedConfig: String) async -> HelperResult {
        if let reason = backUpNowUnavailableReason(setId: setId) { return .failed(output: reason) }
        pendingActionSetIds.insert(setId)
        defer {
            pendingActionSetIds.remove(setId)
            refresh()
        }
        return await helper.run(.retryMirror(setId: setId, destId: destId, expectedConfig: expectedConfig))
    }

    func clearLastHelperMessage() {
        lastHelperMessage = nil
    }

    // MARK: - restic

    /// Validates the binary this machine resolves to (`machine.json`'s
    /// `resticPath`, else the deprecated `AppModel.resticPath`) by running
    /// `restic version --json` (`docs/restic-cli.md` §version). Full
    /// discovery — candidate paths, manual locate — is T18.
    func refreshResticInfo() async {
        guard let path = resticPath, !path.isEmpty else {
            resticStatus = .notConfigured
            return
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            resticStatus = .unavailable(path: path, reason: "No executable at \(path).")
            return
        }

        let runner = DefaultProcessRunner()
        do {
            let result = try await runner.run(
                [path, "version", "--json"],
                env: nil,
                currentDirectory: nil,
                onStdoutLine: nil,
                onStderrLine: nil,
                timeout: 10
            )
            guard result.exitCode == 0 else {
                let stderr = String(decoding: result.stderr, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                resticStatus = .unavailable(
                    path: path,
                    reason: stderr.isEmpty ? "restic version exited \(result.exitCode)." : stderr
                )
                return
            }
            let info = try parseVersion(result.stdout)
            resticStatus = info.meetsMinimum(Self.minimumResticVersion)
                ? .ok(path: path, version: info.version)
                : .tooOld(path: path, version: info.version, minimum: Self.minimumResticVersion)
        } catch {
            resticStatus = .unavailable(path: path, reason: error.localizedDescription)
        }
    }

    // MARK: - Errors

    private static func describe(configLoadFailure error: Error, path: String) -> String {
        "Could not read \(path): \(error). Restic Station will not change this file until it is "
            + "valid again — fix or move it, then reopen Restic Station."
    }

    private static func describe(machineLoadFailure error: Error, path: String) -> String {
        "Could not read \(path): \(error). Restic Station cannot tell which machine it is running on, "
            + "so per-machine settings do not apply and saving is disabled — fix or delete that file "
            + "(it is re-created automatically), then reopen Restic Station."
    }
}

struct SecretEditorMutationIntent {
    let destId: UUID
    let changesPassword: Bool
    let changesSecretEnv: Bool
}

// MARK: - ResticStatus

/// The four states `docs/ui-spec.md` §Settings asks the restic chip to show.
enum ResticStatus: Equatable, Sendable {
    /// Not probed yet.
    case unknown
    /// No path in `AppModel.resticPath` (first launch, before T18's discovery).
    case notConfigured
    case ok(path: String, version: String)
    case tooOld(path: String, version: String, minimum: String)
    case unavailable(path: String, reason: String)
}

// MARK: - HelperMessage

/// The outcome of a UI-initiated helper invocation, with enough context to
/// name the set it belongs to.
struct HelperMessage: Equatable, Sendable, Identifiable {
    let id = UUID()
    let setId: UUID
    let setName: String
    let result: HelperResult
    let at: Date

    var isError: Bool { !result.isSuccess }

    /// "What failed (set), the mapped reason, one next step"
    /// (`docs/ui-spec.md` §Copy/tone rules).
    var text: String {
        switch result {
        case .ok:
            return "\(setName): backup started."
        case .busy:
            return "\(setName): another operation for this backup set is already running. "
                + "Wait for it to finish, then try again."
        case .offline(let output), .failed(let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "\(setName): the backup could not be started. See Runs for the log."
                : "\(setName): \(detail)"
        }
    }
}

// MARK: - AppModelError

enum AppModelError: LocalizedError {
    case configUnreadable(String)
    case machineUnreadable(String)
    case secretRollbackFailed(original: String, rollback: String)
    case newerSecretEditorMutation

    var errorDescription: String? {
        switch self {
        case .configUnreadable(let detail):
            return "Restic Station cannot save changes while the existing configuration is unreadable.\n\n\(detail)"
        case .machineUnreadable(let detail):
            return "Restic Station cannot save this machine's settings while machine.json is unreadable — "
                + "writing it now would replace this machine's identity with a generated one.\n\n\(detail)"
        case .secretRollbackFailed(let original, let rollback):
            return "The destination save failed (\(original)), and its previous keychain values could not "
                + "be restored (\(rollback)). Re-open the destination and verify its credentials before "
                + "running a backup."
        case .newerSecretEditorMutation:
            return "A newer credential edit is still open or awaiting restoration. Finish or close the "
                + "newer edit, or close this editor so Restic Station can restore credentials in order."
        }
    }
}


// MARK: - SchemaUpgradeOffer

/// `config.json` is at `fromVersion`, older than any version this build
/// writes, so opening it for editing means migrating it. A retired version is
/// newer, not older: it stays editable and the next save writes it at the
/// version its contents require.
struct SchemaUpgradeOffer: Equatable {
    let fromVersion: Int
    let toVersion: Int

    /// `nil` unless `fileVersion` is older than this build's schema.
    init?(fileVersion: Int, current: Int = AppConfig.baselineVersion) {
        guard fileVersion < current else { return nil }
        fromVersion = fileVersion
        toVersion = current
    }

    var bannerText: String {
        "config.json uses schema v\(fromVersion); this version of Restic Station writes v\(toVersion). "
            + "Settings are read-only until you upgrade the file."
    }

    var readOnlyReason: String {
        "config.json is still at schema v\(fromVersion). Upgrade it (the banner at the top of the window) "
            + "before changing settings."
    }

    var confirmationTitle: String {
        "Upgrade config.json to schema v\(toVersion)?"
    }

    var confirmationMessage: String {
        "Restic Station rewrites config.json at schema v\(toVersion) and keeps the current file as "
            + "config.v\(fromVersion).backup.json (numbered if that name is taken). Every machine that shares this config, including Linux "
            + "hosts, must run a Restic Station that reads v\(toVersion), or backups stop there. "
            + "The background helper on this Mac may upgrade it on its next run even if you don't."
    }
}
