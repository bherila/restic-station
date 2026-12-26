import Foundation
import Dispatch

// MARK: - RestoreRequest

/// A single restore operation, as requested by the UI / helper CLI
/// (`docs/tasks/T09-backup-engine.md` §runRestore).
///
/// Only the destination id is carried: the engine resolves the owning
/// `BackupSet` from its `AppConfig` so the *set* lock (not a per-destination
/// one) is what serializes a restore against a backup of the same set —
/// safety invariant "restore never runs concurrently with a backup of the
/// same set".
public struct RestoreRequest: Equatable, Sendable {
    public let destId: UUID
    public let snapshotID: String
    /// **In-snapshot** path (`docs/restic-cli.md` §restore), not a filesystem
    /// path. `nil` restores the whole snapshot.
    public let subpath: String?
    public let targetPath: String
    public let includes: [String]
    /// `nil` = restic's default (`always`).
    public let overwriteMode: ResticCommand.OverwriteMode?

    public init(
        destId: UUID,
        snapshotID: String,
        subpath: String? = nil,
        targetPath: String,
        includes: [String] = [],
        overwriteMode: ResticCommand.OverwriteMode? = nil
    ) {
        self.destId = destId
        self.snapshotID = snapshotID
        self.subpath = subpath
        self.targetPath = targetPath
        self.includes = includes
        self.overwriteMode = overwriteMode
    }
}

// MARK: - SetRunOutcome

/// One run record produced by a set run — the projection of `RunIndexEntry`
/// the caller needs to report the group without re-reading `index.jsonl`.
public struct SetRunChild: Equatable, Sendable {
    public let runId: String
    public let kind: RunKind
    public let destId: UUID
    public let status: RunStatus

    public init(runId: String, kind: RunKind, destId: UUID, status: RunStatus) {
        self.runId = runId
        self.kind = kind
        self.destId = destId
        self.status = status
    }
}

/// The result of `BackupEngine.runSet(_:trigger:)`, shaped after the error
/// taxonomy in `docs/architecture.md`:
///
/// - ``completed(status:groupId:children:)`` — the sequence ran; `status` is
///   the worst child run status (success | warning | failed), leaving out a
///   mirror's child that its own secret read stopped before restic ran.
///   That child stays in `children` as `.failed`, but it skips the mirror as
///   its probe would, so it does not decide the group (#172).
/// - ``skipped`` — the set lock was busy; exactly one `.skipped` index
///   record was written and nothing else happened (**retryable**).
/// - ``retryable(reason:)`` — the secret store could not be read, so restic
///   never ran. At the pre-flight: NO run record, NO `lastBackupStart`
///   update, NO lock taken. At a later read (#152): the failed run record
///   stays, but `lastBackupStart` is put back (#170). Either way the next
///   tick simply tries again. If it cannot be put back, the run is an
///   ``infrastructureFailure(reason:)`` instead.
/// - ``misconfigured(reason:)`` — defensive only: the set has no primary
///   destination, which `AppConfig.validate()` rejects on load and save.
///   Nothing is written (there is no destination to attribute a record to).
public enum SetRunOutcome: Equatable, Sendable {
    case completed(status: RunStatus, groupId: String, children: [SetRunChild])
    case skipped
    case retryable(reason: String)
    case misconfigured(reason: String)
    /// The *machine* is broken rather than the backup — the set lock is
    /// unopenable, wrong-owner, or its directory uncreatable; schedule state
    /// or run history cannot be written (including taking an attempt stamp
    /// back, #170); or this host's global exclusion list cannot be read for
    /// a set that uses it (#158).
    ///
    /// Deliberately not `.misconfigured`, which describes a configuration the
    /// operator can fix by editing it, and emphatically not `.retryable`,
    /// which the helper renders as a benign deferral. A scheduled tick must
    /// exit non-zero on this so launchd/systemd sees a failing unit rather
    /// than a clean pass (#110).
    case infrastructureFailure(reason: String)
}

/// The result of `BackupEngine.runCheck(_:trigger:)`, keeping lock and local
/// state failures distinct from a repository check that ran and failed.
public enum CheckRunOutcome: Equatable, Sendable {
    case completed(RunStatus)
    /// A peer holds the set lock. Expected and retryable.
    case skipped
    /// Secrets were unavailable before locking or durable state mutation, so
    /// a later tick can retry cleanly.
    case retryable(reason: String)
    case misconfigured(reason: String)
    /// The set lock, schedule state, or run history is unusable. Scheduled
    /// callers must exit non-zero rather than flattening this to an ordinary
    /// failed check.
    case infrastructureFailure(reason: String)
}

/// The result of a directly requested set operation. Manual callers need to
/// distinguish a command that ran and failed from local process-control or
/// durable-state infrastructure that prevented a trustworthy run.
public enum ManualRunOutcome: Equatable, Sendable {
    case completed(RunStatus)
    /// Expected deferral: another operation owns the set lock, or secrets
    /// were temporarily unavailable before a run could begin.
    case skipped
    /// The set lock, run store, or terminal persistence was unusable.
    /// `operationMayHaveRun` prevents a caller from encouraging a blind
    /// retry after restic completed but its terminal state was not durable.
    case infrastructureFailure(reason: String, operationMayHaveRun: Bool)
    /// A secret this operation needs cannot be produced, and will not start
    /// working on a retry (#95): nothing is stored, or the store refuses to
    /// be read. Unlike ``skipped``, the caller must show the repair.
    case secretRefused(attention: DestinationAttention, destinationId: UUID, detail: String)
}

/// The standalone-prune result keeps non-destructive refusals distinct from
/// restic failures so the helper can preserve the published JSON taxonomy.
public enum PruneRepositoryResult: Equatable, Sendable {
    case completed(RunStatus)
    case skipped(PruneRepositorySkipReason)
    case failed(PruneRepositoryFailure)
}

public enum PruneRepositorySkipReason: Equatable, Sendable {
    case busy
    case secretUnavailable
    /// The secret pre-flight refused permanently. Split from
    /// ``secretUnavailable`` because that one publishes a retryable code
    /// and neither of these is retryable, and it carries the
    /// ``DestinationAttention`` rather than assuming one: a pre-flight that
    /// passed can still be overtaken by a concurrent `secret rm`, and
    /// answering "repair the store" to a destination that simply has no
    /// password sends automation at the wrong repair (#96 review).
    case secretRefused(DestinationAttention, String)
    /// The target is a mirror, and live listings of both repositories do
    /// not show it caught up to its primary (#111).
    case staleMirror(MirrorRefusal)
    /// Whether the mirror is caught up could not be established: the primary
    /// or the mirror could not be reached, opened, or read in full. The
    /// error names which destination needs attention, which is often the
    /// *primary*, not the mirror the caller asked to prune.
    case mirrorUnverified(RepositoryQueryError)
    case previewChanged
    /// The reclaim binding outlived `PreviewTokenStore.defaultLifetime`.
    /// Distinct from `previewChanged` so the caller can say so: an expired
    /// binding is the one refusal that is *not* evidence the destination was
    /// tampered with, and `purge apply` already reports it as such.
    case previewExpired
    /// The preview token could not be read because another helper briefly
    /// owns the machine-global token-store lock.  It remains valid to retry.
    case previewUnavailable
}

public enum PruneRepositoryFailure: Equatable, Sendable {
    case offline(String)
    case restic(ResticExitClass)
    case didNotRun
    /// Local process-control or durable-state infrastructure was unusable.
    /// Restic may have completed, failed, or never launched; none may report
    /// success without the required locking and bookkeeping invariants.
    case infrastructure(String)
    /// Run-history infrastructure failed for a specific destructive run.
    /// The helper publishes `runId` as structured error data so an operator
    /// can inspect the canonical record without parsing prose.
    case auditInfrastructure(reason: String, runId: String)
}

// MARK: - BackupEngine

/// The orchestration heart: scheduled/manual set runs (backup → mirror →
/// retention), purge, checks, prune, restore and secondary initialization, plus all
/// run-record and state bookkeeping.
///
/// Implements `docs/tasks/T09-backup-engine.md` (the numbered `runSet`
/// sequence and the safety invariants), `docs/architecture.md` (error
/// taxonomy, `RunStatus`, `groupId`), `docs/scheduling.md` (locking,
/// attempt-based `lastBackupStart`, check-slice rotation) and
/// `docs/restic-cli.md` (command semantics, exit codes, unlock-retry).
///
/// **Safety invariants** (this is the one component that can destroy data —
/// every one of these has a dedicated negative test in `BackupEngineTests`):
///
/// 1. `forget` has two call sites. ``forgetChild(destination:policy:setId:trigger:groupId:)``
///    runs a policy for `runSet` and refuses an empty/absent
///    `RetentionPolicy` — the engine half of the double guard whose other
///    half is `ResticCommand.forget`'s precondition.
///    ``forgetSnapshotsChild(_:target:primary:setId:groupId:)`` removes the
///    ids of one spent retention token (#82) and nothing else.
/// 2. `forget` never targets a destination whose `copy` did not succeed **in
///    this run** (`runSet`). Outside `runSet`, neither `forget` nor `prune`
///    targets a mirror unless listings of both repositories, taken under the
///    set lock, show every primary snapshot on it (``mirrorSkip``, or for
///    retention ``applyRetentionUnchecked(_:token:)``). No stored timestamp
///    is evidence for either (#111).
/// 3. Restore takes the same per-set lock as backup, so the two can never
///    overlap for one set.
/// 4. Every restic child the engine spawns streams its raw stdout *and*
///    stderr into that run's `log.txt` before any parsing decision is made.
/// 5. `checkSliceCursor` advances only after a check that succeeded.
/// 6. `rewrite --forget` is reached only by a valid, unexpired, single-use
///    preview capability whose attributed snapshot ids are revalidated while
///    the set lock is held. A stale secondary is purged before a copy, never
///    afterwards.
///
/// Nothing here reads the wall clock directly: `now` is injected (as are the
/// process runner, via `ResticRunner`, and every store), which is what makes
/// the throttling and attempt-semantics behavior unit-testable.
public final class BackupEngine: Sendable {

    /// Minimum wall-clock gap between two `current-run` progress writes
    /// (`docs/architecture.md` §Process model: "≤ 1 write per 1–2 s").
    static let progressWriteInterval: TimeInterval = 1.5

    /// Independent liveness write cadence. This is intentionally much slower
    /// than progress updates: its only job is to prove the helper can still
    /// execute, including during restic phases that emit no output for hours.
    static let currentRunHeartbeatInterval: TimeInterval = 30

    /// Structure-only checks of the secondaries run on every Nth successful
    /// check of the primary (`docs/scheduling.md` §Check scheduling).
    static let secondaryCheckEveryNChecks = 4

    /// How often one run copies to a mirror while other machines keep adding
    /// snapshots to the primary during the copy (#238).
    static let maximumCopyRounds = 3

    /// Fallback for `CheckPolicy.readDataSubsetSlices` when a set has no
    /// `checkPolicy` (`docs/data-model.md`: default 20).
    static let defaultCheckSlices = 20

    private let config: AppConfig
    private let paths: AppPaths
    private let restic: ResticRunner
    private let secrets: any SecretStore
    private let runStore: RunStore
    private let stateStore: StateStore
    private let reachability: Reachability
    private let now: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    private let machineId: String
    private let previewTokens: PreviewTokenStore
    /// Raw shared-config source/hostname knowledge used by purge attribution.
    /// Resolved configs deliberately strip machine overrides, so the helper
    /// supplies these unions when it constructs the engine.
    private let purgeSourcePaths: [UUID: Set<String>]
    private let purgeHostnames: [UUID: Set<String>]
    /// This host's global exclusion list, resolved once by whoever built the
    /// engine (`docs/data-model.md` §global-excludes.json).
    ///
    /// A value, not a store: the engine must never re-read
    /// `global-excludes.json` mid-run, so a file edited while a long backup
    /// is in flight cannot make two children of the same run disagree about
    /// what was skipped. It defaults to ``GlobalExcludePlan/none`` so a
    /// construction site that has not wired it can only ever back up *more*
    /// than intended, never less.
    ///
    /// A `Result`, not a plain value, because the *failure* has to travel
    /// this far too. An unusable `global-excludes.json` must refuse a
    /// backup — falling back to the built-in defaults would skip more than
    /// this host had configured — but it must not refuse a **restore**, an
    /// `unlock` or a `probe`, none of which the list ever reaches. Carrying
    /// the error to the one operation that consumes it is what keeps a
    /// mistyped exclusion file from standing between someone and their data
    /// in an emergency.
    private let globalExcludesResult: Result<GlobalExcludePlan, Error>

    /// The resolved plan, or ``GlobalExcludePlan/none`` when it could not be
    /// loaded.
    ///
    /// Only ever reached **after** ``globalExcludesRefusal(for:)``
    /// has passed for the set in hand, so the fallback is unreachable on the
    /// backup path rather than a silent degradation of it. It exists so a
    /// non-backup caller that logs the note cannot crash on a broken file.
    private var globalExcludes: GlobalExcludePlan {
        (try? globalExcludesResult.get()) ?? .none
    }
    private let logWriterFactory: @Sendable (URL) throws -> LogWriter

    public init(
        config: AppConfig,
        paths: AppPaths,
        restic: ResticRunner,
        secrets: any SecretStore,
        runStore: RunStore,
        stateStore: StateStore,
        reachability: Reachability,
        now: @escaping @Sendable () -> Date = Date.init,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        purgeSourcePaths: [UUID: Set<String>] = [:],
        purgeHostnames: [UUID: Set<String>] = [:],
        globalExcludes: Result<GlobalExcludePlan, Error> = .success(.none),
        machineId: String = MachineIdentity.generate(),
        previewTokens: PreviewTokenStore? = nil,
        logWriterFactory: (@Sendable (URL) throws -> LogWriter)? = nil
    ) {
        self.config = config
        self.paths = paths
        self.restic = restic
        self.secrets = secrets
        self.runStore = runStore
        self.stateStore = stateStore
        self.reachability = reachability
        self.now = now
        self.uptime = uptime
        self.machineId = machineId
        self.previewTokens = previewTokens ?? PreviewTokenStore(paths: paths, now: now)
        self.purgeSourcePaths = purgeSourcePaths
        self.purgeHostnames = purgeHostnames
        self.globalExcludesResult = globalExcludes
        self.logWriterFactory = logWriterFactory ?? { url in
            try LogWriter(url: url, now: now)
        }
    }

    // MARK: - runSet

    /// The eight-step set-run sequence from `docs/tasks/T09-backup-engine.md`.
    ///
    /// 1. secret-store pre-flight for the primary — failure returns
    ///    ``SetRunOutcome/retryable(reason:)`` leaving *no* trace;
    /// 2. `locks/set-<id>.lock` — busy writes one `.skipped` record and stops;
    /// 3. `lastBackupStart = now()` (attempt semantics, scheduled *and*
    ///    manual, written before the backup so a crash still counts as an
    ///    attempt);
    ///    3b. a set that uses this host's global exclusion list refuses, as
    ///    an infrastructure failure that keeps the stamp, when the list
    ///    cannot be read; it never falls back to the built-in defaults;
    /// 4. probe the primary — not reachable ⇒ `.failed` backup record, stop;
    /// 5. `backup` (exit 3 ⇒ `.warning` and continue; exit 11 ⇒ `unlock` +
    ///    exactly one retry; 1/2/10/12 ⇒ `.failed`, stop — no copies, no
    ///    retention);
    /// 6. purge the primary if it has newly added purge exclusions;
    /// 7. every secondary in config order: probe, purge it if needed, copy,
    ///    then retention only if that copy succeeded;
    /// 8. retention on the primary if the policy is non-nil and non-empty;
    /// 9. clear `current-run`, release the lock (also on every failure path),
    ///    group outcome = worst child status, leaving out a mirror's child
    ///    that its own secret read refused (#172).
    public func runSet(_ set: BackupSet, trigger: RunTrigger) async -> SetRunOutcome {
        guard let primary = set.destinations.first(where: { $0.isPrimary }) else {
            let reason = "backup set \"\(set.name)\" has no primary destination"
            logWarning("BackupEngine: \(reason) — refusing to run")
            return .misconfigured(reason: reason)
        }

        // ── Step 1: secret-store pre-flight ─────────────────────────────
        // Deliberately the engine's own read, *before* the lock and before
        // any state mutation: `ResticRunner` performs the same pre-flight,
        // but only once a run record and `lastBackupStart` would already
        // have been written. A transient failure (a locked keychain before
        // login) leaves no trace at all and retries next tick. A permanent
        // one — nothing stored, or a store that refuses to be read — is
        // `.misconfigured`: still no run record, but
        // `state/secret-attention-<destId>.json` makes the set need
        // attention now, with the reason (#95).
        if let refusal = await secretStoreRefusal(for: [primary]) {
            if let attention = DestinationAttention(refusal.error) {
                return .misconfigured(reason: Self.secretRefusalReason(
                    attention: attention, destination: refusal.destination, error: refusal.error
                ))
            }
            let reason = "\(secretStoreDescription) could not be read for destination \"\(primary.label)\""
            return .retryable(reason: reason)
        }
        await refreshSecondarySecretAttention(of: set)

        // ── Step 2: per-set lock ────────────────────────────────────────
        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            recordSkipped(kind: .backup, setId: set.id, destId: primary.id, trigger: trigger)
            return .skipped
        case .failed(let failure):
            recordLockFailure(
                kind: .backup, setId: set.id, destId: primary.id, trigger: trigger, failure: failure
            )
            return .infrastructureFailure(reason: "backup-set lock unusable — \(failure)")
        }
        defer { lock.release() }
        // Declared after the lock defer, so it unwinds *first*: the live
        // progress record is removed while the lock is still held, on every
        // exit path (T09 step 8 — "clear current-run, release lock").
        defer { try? stateStore.clearCurrentRun(setId: set.id) }

        // ── Step 3: attempt-based lastBackupStart ───────────────────────
        var priorBackupStart: Date?
        do {
            try updateScheduleState(setId: set.id) {
                priorBackupStart = $0.lastBackupStart
                $0.lastBackupStart = self.now()
            }
        } catch {
            let reason = "schedule state unusable — \(error)"
            recordInfrastructureFailure(
                kind: .backup,
                setId: set.id,
                destId: primary.id,
                trigger: trigger,
                reason: reason
            )
            return .infrastructureFailure(reason: reason)
        }

        // ── Step 3b: this host's global exclusion list ──────────────────
        // Only `backup` consumes the list, so only `backup` refuses on it. A
        // set that has opted out with `usesGlobalExcludes: false` runs
        // normally even now, and `restore`, `unlock`, `probe`, `purge`,
        // `check` and `init` never look at it at all — an unusable
        // `global-excludes.json` must never stand between someone and their
        // data in an emergency.
        //
        // **After** the lock and after `lastBackupStart`, deliberately — an
        // earlier revision refused before both, "leaving no trace", by
        // analogy with the secret pre-flight. That analogy was wrong in two
        // ways the review found. The secret pre-flight is `.retryable`, a
        // transient condition a later tick may resolve on its own; an
        // unusable exclusion file is persistent and only a person can fix
        // it, so it belongs in the run history like every other persistent
        // failure, where `status` and health derivation already look. And
        // leaving `lastBackupStart` untouched kept the set permanently
        // "due", so `tick`'s backup-wins branch suppressed its scheduled
        // repository check forever — starving the one operation that could
        // still have run.
        if let reason = globalExcludesRefusal(for: set) {
            recordInfrastructureFailure(
                kind: .backup,
                setId: set.id,
                destId: primary.id,
                trigger: trigger,
                reason: "set \"\(set.name)\": \(reason)"
            )
            return .infrastructureFailure(reason: reason)
        }

        var children: [SetRunChild] = []
        var infrastructureFailures: [String] = []

        let launch = await backupLaunch(for: set, primary: primary, dryRun: false)
        let cloudSourceNote = launch.cloudSourceNote
        let cacheTagFinding = launch.cacheTagFinding

        // ── Steps 4 + 5: probe primary, then back it up ─────────────────
        let backupResult = await performChild(
            kind: .backup,
            setId: set.id,
            destination: primary,
            trigger: trigger,
            groupId: nil, // this run *is* the group
            phase: "backing-up-primary",
            command: launch.command,
            invocation: launch.invocation,
            streamProgress: true,
            preflightPhase: "probing",
            preflight: { [self] logWriter in
                if let cloudSourceNote {
                    logWriter?.appendLine(cloudSourceNote)
                }
                logWriter?.appendLine(globalExcludeNote(for: set, cacheTagFinding: cacheTagFinding))
                let (probe, secretError) = await probeDestination(primary)
                logWriter?.appendLine("probe primary \"\(primary.label)\": \(describe(probe))")
                record(probe: probe, for: primary)
                if let secretError {
                    // The store changed after the pre-flight (#152).
                    return secretError.preflightFailure
                }
                guard probe == .reachable else {
                    return .reason("primary unreachable: \(describe(probe))")
                }
                return nil
            }
        )

        let backup: ChildRun
        switch backupResult {
        case .completed(let child):
            backup = child
        case .deferred(let reason):
            return .infrastructureFailure(reason: reason)
        case .infrastructureFailure(let failure):
            return .infrastructureFailure(reason: failure.reason)
        }
        children.append(backup.child)
        let groupId = backup.child.runId
        if let reason = backup.infrastructureFailureReason {
            infrastructureFailures.append("primary \"\(primary.label)\": \(reason)")
        }

        guard backup.child.status != .failed else {
            // Terminal: no copies, no retention (T09 step 5, scenario 5).
            if !infrastructureFailures.isEmpty {
                return .infrastructureFailure(reason: infrastructureFailures.joined(separator: "; "))
            }
            // restic never ran because the store changed after the
            // pre-flight (#152): the outcome the pre-flight would have
            // given. The run record stays — an attempt was made — and its
            // summary names the secret problem.
            if let outcome = Self.scheduledSecretOutcome(backup.verdict) {
                if case .secret(let equivalent, let message) = backup.verdict, Self.preflightWouldRefuse(equivalent),
                   let failure = withdrawAttempt(setId: set.id, \.lastBackupStart, restoring: priorBackupStart) {
                    return .infrastructureFailure(reason: "\(message); \(failure)")
                }
                return outcome
            }
            return .completed(status: .failed, groupId: groupId, children: children)
        }

        // Success or warning (exit 3 — the snapshot exists): the primary is
        // in sync as of now.
        markSynced(primary)

        // A changed purge rule must rewrite the primary before it can be
        // copied anywhere. A failed primary purge terminates the group: a
        // copy would otherwise propagate rewritten snapshots while leaving
        // their originals on an unpurged mirror.
        // Only rules this destination has not already had applied. See
        // `pendingPurgePatterns` for why the watermark is sufficient
        // authority to skip, and `docs/scheduling.md` §Purge for the
        // multi-host case it deliberately does not chase.
        let primaryPurgePatterns: [String]
        do {
            primaryPurgePatterns = try pendingPurgePatterns(
                setId: set.id,
                set: set,
                destinationId: primary.id
            )
        } catch {
            let reason = "schedule state unusable before purge — \(error)"
            logWarning("BackupEngine: \(reason)")
            return .infrastructureFailure(reason: reason)
        }
        var primaryPurgeSnapshotPrefixes: [String] = []
        var snapshotsLeftBehind = false
        if !primaryPurgePatterns.isEmpty {
            do {
                let purge = try await runAutomaticPurge(
                    set: set,
                    destination: primary,
                    patterns: primaryPurgePatterns,
                    trigger: trigger,
                    groupId: groupId
                )
                children.append(contentsOf: purge.children)
                guard purge.status == .success else {
                    if !infrastructureFailures.isEmpty {
                        return .infrastructureFailure(
                            reason: infrastructureFailures.joined(separator: "; ")
                        )
                    }
                    return .completed(status: .failed, groupId: groupId, children: children)
                }
                guard let snapshotIDs = purge.snapshotIDsByDestination[primary.id],
                      !snapshotIDs.isEmpty else {
                    return .infrastructureFailure(
                        reason: "primary purge did not produce a copy-bound snapshot generation"
                    )
                }
                primaryPurgeSnapshotPrefixes = snapshotIDs
            } catch {
                logWarning(
                    "BackupEngine: could not purge primary \"\(primary.label)\" before mirroring: \(error)"
                )
                if let reason = Self.purgeInfrastructureFailureReason(error) {
                    infrastructureFailures.append("primary \"\(primary.label)\": \(reason)")
                }
                if !infrastructureFailures.isEmpty {
                    return .infrastructureFailure(
                        reason: infrastructureFailures.joined(separator: "; ")
                    )
                }
                return .completed(status: .failed, groupId: groupId, children: children)
            }
        }

        var primaryPurgeFullSnapshotIDs: [String]?
        var boundedCopyExecutable: ResticRunner.MaintenanceExecutable?
        /// Mirror children that a secret read stopped before restic ran
        /// (#172). They stay in the history, but they do not decide the
        /// group's status: the probe skips a mirror whose secrets fail
        /// without failing the group, and a later read gives its answer.
        /// The attention record and staleness are what surface it.
        var mirrorSecretRefusals: Set<String> = []

        // ── Step 7: secondaries, in config order ────────────────────────
        for secondary in set.destinations where !secondary.isPrimary {
            // A secondary's secret failure is recorded by the wrapper and
            // otherwise skips the mirror, as an offline one does.
            let (probe, _) = await probeDestination(secondary)
            record(probe: probe, for: secondary)
            guard probe == .reachable else {
                // A later probe must not erase the reason this backup missed
                // a mirror. Keep the primary's own result intact.
                do {
                    try recordMissedCopy(probe, setId: set.id, mirror: secondary, trigger: trigger, groupId: groupId)
                } catch {
                    infrastructureFailures.append("Could not record a skipped mirror copy: \(error)")
                }
                continue
            }

            // A mirror with stale purge state cannot receive a copy: restic
            // would retain its old snapshots alongside the primary's rewritten
            // replacements. A failed purge skips only this secondary; another
            // mirror can still make a safe copy.
            let secondaryPurgePatterns: [String]
            do {
                secondaryPurgePatterns = try pendingPurgePatterns(
                    setId: set.id,
                    set: set,
                    destinationId: secondary.id
                )
            } catch {
                let reason = "schedule state unusable before purge — \(error)"
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(reason: reason)
            }
            if !secondaryPurgePatterns.isEmpty {
                do {
                    let purge = try await runAutomaticPurge(
                        set: set,
                        destination: secondary,
                        patterns: secondaryPurgePatterns,
                        trigger: trigger,
                        groupId: groupId
                    )
                    children.append(contentsOf: purge.children)
                    guard purge.status == .success else {
                        logWarning(
                            "BackupEngine: purge of secondary \"\(secondary.label)\" did not succeed — skipping copy"
                        )
                        continue
                    }
                } catch {
                    logWarning(
                        "BackupEngine: could not purge secondary \"\(secondary.label)\" before copy: \(error)"
                    )
                    if let reason = Self.purgeInfrastructureFailureReason(error) {
                        infrastructureFailures.append(
                            "secondary \"\(secondary.label)\": \(reason)"
                        )
                    }
                    continue
                }
            }

            let copySnapshotIDs: [String]
            if primaryPurgeSnapshotPrefixes.isEmpty {
                copySnapshotIDs = []
            } else if let resolved = primaryPurgeFullSnapshotIDs {
                copySnapshotIDs = resolved
            } else {
                do {
                    guard let executable = restic.maintenanceExecutable() else {
                        throw PurgeApplyError.resticUnavailable
                    }
                    let secretEnv = try await restic.maintenanceSecretEnvironment(for: primary)
                    let liveSnapshotIDs = try await purgeSnapshotIDs(
                        destination: primary,
                        destinationSecretEnv: secretEnv,
                        executable: executable
                    )
                    guard let resolved = Self.resolveFullSnapshotIDs(
                        forPrefixes: primaryPurgeSnapshotPrefixes,
                        in: liveSnapshotIDs
                    ) else {
                        throw PurgeApplyError.infrastructureFailure(
                            reason: "the bounded primary generation cannot be resolved to full snapshot ids",
                            operationMayHaveRun: false
                        )
                    }
                    primaryPurgeFullSnapshotIDs = resolved
                    boundedCopyExecutable = executable
                    copySnapshotIDs = resolved
                } catch {
                    // The backup already ran, so this stays this mirror's
                    // failure; a secret problem is still recorded (#152).
                    _ = postPreflightSecretError(error)
                    let reason = "could not bind the bounded primary generation before copy — \(error)"
                    logWarning("BackupEngine: \(reason) for \"\(secondary.label)\"")
                    infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
                    continue
                }
            }

            let copyInvocation = ResticInvocation(
                destination: secondary,
                fromDestination: primary,
                expectedExecutableIdentity: boundedCopyExecutable?.identity
            )
            func copyOnce(seen: Set<SnapshotRecord.Content> = []) async -> RecordedChildResult {
                await performChild(
                    kind: .copy,
                    setId: set.id,
                    destination: secondary,
                    trigger: trigger,
                    groupId: groupId,
                    phase: "copying-\(secondary.id.uuidString)",
                    // `-r` is the DESTINATION, `--from-repo` is the SOURCE.
                    command: .copy(
                        toRepo: secondary.repoURL,
                        fromRepo: primary.repoURL,
                        snapshotIDs: copySnapshotIDs
                    ),
                    invocation: copyInvocation,
                    streamProgress: false,
                    chooseCommand: { [self] in
                        await copyCommand(
                            from: primary, to: secondary, requested: copySnapshotIDs, invocation: copyInvocation,
                            seen: seen
                        )
                    }
                )
            }
            var copyResult = await copyOnce()
            // A success that left snapshots behind missed only ones that
            // reached the primary during the copy. Another machine that backs
            // up at the same time every day would then hold retention back
            // every day, so copy those too. The next copy is short.
            let behindOnOtherMirrors = snapshotsLeftBehind
            for _ in 1..<Self.maximumCopyRounds {
                guard case .completed(let earlier) = copyResult, earlier.child.status == .success,
                      earlier.leftSnapshotsBehind, earlier.infrastructureFailureReason == nil
                else { break }
                children.append(earlier.child)
                // Holds unless the last round ends with nothing left behind.
                snapshotsLeftBehind = true
                copyResult = await copyOnce(seen: earlier.primaryContent)
            }
            let copy: ChildRun
            switch copyResult {
            case .completed(let child):
                copy = child
            case .deferred(let reason):
                infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
                continue
            case .infrastructureFailure(let reason):
                infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
                continue
            }
            children.append(copy.child)
            if let reason = copy.infrastructureFailureReason {
                infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
            }
            // The copy reads the primary's secrets too, as its source; a
            // refusal of those is the primary's and still fails the group.
            if Self.refusesOnlyMirror(copy.verdict, mirror: secondary) {
                mirrorSecretRefusals.insert(copy.child.runId)
            }

            // The same gap as after a bounded copy, but only when it was seen
            // or could not be ruled out: a snapshot the named ids left out
            // has to stay on the primary until a copy has taken it.
            if copy.leftSnapshotsBehind { snapshotsLeftBehind = true }

            // SAFETY: retention on a mirror runs *only* when this run's copy
            // succeeded. A stale mirror plus an aggressive policy is a data
            // loss window — see the invariants on this type.
            guard copy.child.status == .success else {
                logWarning(
                    "BackupEngine: copy to \"\(secondary.label)\" did not succeed — "
                        + "skipping retention on that destination"
                )
                continue
            }

            // No Restic CLI transaction can bind a primary observation
            // through destructive retention on another repository. A bounded
            // copy therefore proves only that these exact, full snapshot ids
            // arrived. It never claims that the mirror caught up and never
            // authorizes mirror retention; a peer may add another primary
            // snapshot at any point after the ids were resolved.
            if !primaryPurgeSnapshotPrefixes.isEmpty {
                logWarning(
                    "BackupEngine: bounded copy to \"\(secondary.label)\" completed — "
                        + "withholding sync marker and mirror retention"
                )
                continue
            }
            if copy.leftSnapshotsBehind {
                logWarning(
                    "BackupEngine: the primary keeps gaining snapshots during the copy to "
                        + "\"\(secondary.label)\" — withholding sync marker and retention"
                )
                continue
            }
            snapshotsLeftBehind = behindOnOtherMirrors
            markSynced(secondary)

            switch await forgetChild(
                destination: secondary,
                policy: set.retention,
                setId: set.id,
                trigger: trigger,
                groupId: groupId
            ) {
            case .completed(let prune):
                children.append(prune.child)
                if let reason = prune.infrastructureFailureReason {
                    infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
                }
                if Self.refusesOnlyMirror(prune.verdict, mirror: secondary) {
                    mirrorSecretRefusals.insert(prune.child.runId)
                }
            case .infrastructureFailure(let reason):
                infrastructureFailures.append("secondary \"\(secondary.label)\": \(reason)")
            case .deferred:
                break
            case .notRequired:
                break
            }
        }

        // ── Step 8: retention on the primary ────────────────────────────
        // The same cross-repository gap that prevents a bounded copy from
        // authorizing mirror retention also prevents it from authorizing
        // primary retention. A peer snapshot omitted from the bounded copy
        // must remain on the primary until the next purge/copy cycle.
        if primaryPurgeSnapshotPrefixes.isEmpty, !snapshotsLeftBehind {
            switch await forgetChild(
                destination: primary,
                policy: set.retention,
                setId: set.id,
                trigger: trigger,
                groupId: groupId
            ) {
            case .completed(let prune):
                children.append(prune.child)
                if let reason = prune.infrastructureFailureReason {
                    infrastructureFailures.append("primary \"\(primary.label)\": \(reason)")
                }
            case .infrastructureFailure(let reason):
                infrastructureFailures.append("primary \"\(primary.label)\": \(reason)")
            case .deferred:
                break
            case .notRequired:
                break
            }
        } else if primaryPurgeSnapshotPrefixes.isEmpty {
            logWarning("BackupEngine: some snapshots may not be on every mirror yet — withholding primary retention")
        } else {
            logWarning(
                "BackupEngine: bounded primary generation — withholding primary retention"
            )
        }

        // ── Step 9: current-run cleared and lock released by the defers ─
        if !infrastructureFailures.isEmpty {
            return .infrastructureFailure(reason: infrastructureFailures.joined(separator: "; "))
        }
        return .completed(
            status: Self.worstStatus(
                children.filter { !mirrorSecretRefusals.contains($0.runId) }.map(\.status)
            ),
            groupId: groupId,
            children: children
        )
    }

    // MARK: - backup launch

    /// Everything a backup of one set launches, decided once and shared by
    /// ``runSet(_:trigger:)`` and ``backupDryRun(_:)`` (#78). A dry run that
    /// built its own argv could preview a different source or exclusion list
    /// than the backup it claims to describe.
    private struct BackupLaunch {
        let command: ResticCommand
        let invocation: ResticInvocation
        let excludeCloudFiles: Bool
        let excludeCaches: Bool
        let excludePatternCount: Int
        let cloudSourceNote: String?
        let cacheTagFinding: CacheDirTag.Finding?
    }

    /// Builds ``BackupLaunch``. May run `restic version` (a cloud-backed
    /// source); writes nothing.
    ///
    /// `dryRun` changes two things and nothing else: the argv gains
    /// `--dry-run`, and the process is never allowed to download online-only
    /// files, even for a set whose policy is `"download"`. A preview that
    /// pulled gigabytes out of iCloud would be the opposite of side-effect
    /// free; ``backupDryRun(_:)`` says so in its warnings instead.
    private func backupLaunch(for set: BackupSet, primary: Destination, dryRun: Bool) async -> BackupLaunch {
        // Online-only files under a cloud-synced source are skipped rather
        // than downloaded when the set asks for it, but only by a restic that
        // accepts the flag on this platform; an older one would fail the
        // whole backup on it.
        //
        // The version answer decides the argv, so it is bound to the bytes
        // that gave it: the backup launch revalidates that identity and
        // refuses a restic replaced in between (an upgrade mid-tick) rather
        // than running an argv decided for a different binary.
        let excludeCloudFiles: Bool
        let cloudSourceNote: String?
        let versionBoundIdentity: String?
        if !CloudStorageSafety.backupDecidesOnlineOnlyFiles(set.sources) {
            excludeCloudFiles = false
            cloudSourceNote = nil
            versionBoundIdentity = nil
        } else if set.onlineOnlyFiles == .download {
            excludeCloudFiles = false
            cloudSourceNote = Self.backupDownloadsOnlineOnlyFiles(set: set, primary: primary)
                ? "cloud-synced source: online-only files are downloaded (set policy)"
                : "cloud-synced source: online-only files are not downloaded, despite the set policy — "
                    + "the repository is in cloud storage too, and its files are never downloaded implicitly"
            versionBoundIdentity = nil
        } else {
            let bound = await restic.boundResticVersion()
            let version = bound?.version
            versionBoundIdentity = bound?.executableIdentity
            excludeCloudFiles = version.map {
                VersionInfo.compareVersions($0, ResticRunner.excludeCloudFilesMinimumVersion) >= 0
            } ?? false
            if excludeCloudFiles {
                cloudSourceNote = "cloud-synced source: online-only files are skipped, not downloaded"
            } else {
                let note = "warning: cloud-synced source, but restic \(version ?? "(version unknown)") "
                    + "cannot skip online-only files (needs \(ResticRunner.excludeCloudFilesMinimumVersion)); "
                    + "they are not downloaded, so restic reports each as unreadable"
                logWarning("BackupEngine: set \"\(set.name)\": \(note)")
                cloudSourceNote = note
            }
        }

        // A `CACHEDIR.TAG` in a source or above one would make
        // `--exclude-caches` leave that source out (``CacheDirTag``), so the
        // flag is held back for this run and the log says why.
        let cacheTagFinding = set.excludesCaches(applying: globalExcludes)
            ? set.sources.lazy.compactMap { CacheDirTag.finding(atOrAbove: $0) }.first
            : nil
        let excludeCaches = set.excludesCaches(applying: globalExcludes) && cacheTagFinding == nil

        // `effectiveBackupExcludes`, not `excludes`: purge patterns are
        // ordinary excludes as far as `backup` is concerned. Passing
        // only `excludes` here would have every run re-capture exactly
        // what the purge phase had just rewritten out of history. This
        // host's global catalogue rides alongside as `--iexclude`.
        //
        // The flow is one-way. Nothing downstream turns a global
        // pattern into a `purgeExcludes` entry, so a pattern that
        // arrives because a newer build shipped a better default can
        // keep files out of the *next* snapshot and can never delete
        // anything already in a repository.
        let excludes = set.effectiveBackupExcludes + set.hostBackupExcludes(applying: globalExcludes)
        let globalBackupExcludes = set.globalBackupExcludes(applying: globalExcludes)
        return BackupLaunch(
            command: .backup(
                repo: primary.repoURL,
                sources: set.sources,
                excludes: excludes,
                globalExcludes: globalBackupExcludes,
                excludeCloudFiles: excludeCloudFiles,
                excludeCaches: excludeCaches,
                excludeLargerThan: set.excludeLargerThan(applying: globalExcludes),
                dryRun: dryRun
            ),
            invocation: ResticInvocation(
                destination: primary,
                expectedExecutableIdentity: versionBoundIdentity,
                // The only restic process allowed to download online-only
                // files (#156); every other one is refused them by the
                // kernel. A dry run never is.
                downloadsOnlineOnlyFiles: !dryRun && Self.backupDownloadsOnlineOnlyFiles(set: set, primary: primary)
            ),
            excludeCloudFiles: excludeCloudFiles,
            excludeCaches: excludeCaches,
            excludePatternCount: excludes.count + globalBackupExcludes.count,
            cloudSourceNote: cloudSourceNote,
            cacheTagFinding: cacheTagFinding
        )
    }

    // MARK: - backupDryRun

    /// `backup dry-run` (#78): what a backup of `set` would do right now,
    /// measured by `restic backup --dry-run --json` against the primary.
    ///
    /// The sequence mirrors ``runSet(_:trigger:)`` up to the backup and stops
    /// there: set lock → secret pre-flight → global exclusion list → probe
    /// → the same command ``backupLaunch(for:primary:dryRun:)`` builds for a
    /// real run, with `--dry-run`.
    ///
    /// **What it never does.** No snapshot, copy, forget, prune, check,
    /// init, purge or `unlock` — a locked repository is reported, not
    /// unlocked. No run record or run log, no `current-run`, no
    /// `lastBackupStart`, no check cursor or purge watermark, and the
    /// probe's result is not written to repo-status. What it shares with
    /// every other operation is the attention bookkeeping for problems that
    /// describe the destination rather than this run: the secret
    /// pre-flight creates, updates or clears
    /// `state/secret-attention-<destId>.json`, and — when a
    /// secret or online-only-repository refusal arrives only at restic's
    /// launch, after the probe passed — what ``postPreflightSecretError(_:)``
    /// records for it (#152, #180), which for an online-only repository is
    /// repo-status's `reachable: false` and attention.
    ///
    /// **Fails closed on its own evidence.** The argv must carry
    /// `--dry-run`, checked again just before launch; and restic's
    /// `summary` must say `"dry_run": true`. Without that line nothing is
    /// reported as a projection: the error tells the caller to look at the
    /// repository instead.
    ///
    /// - Throws: ``BackupDryRunError``, and nothing else.
    public func backupDryRun(_ set: BackupSet) async throws -> BackupDryRunReport {
        guard let primary = set.destinations.first(where: { $0.isPrimary }) else {
            throw BackupDryRunError.noPrimary
        }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            throw BackupDryRunError.busy
        case .failed(let failure):
            logWarning("BackupEngine: cannot acquire the set lock: \(failure)")
            throw BackupDryRunError.lockUnusable("\(failure)")
        }
        defer { lock.release() }

        if let refusal = await secretStoreRefusal(for: [primary]) {
            if let attention = DestinationAttention(refusal.error) {
                throw BackupDryRunError.attention(
                    attention,
                    destinationId: primary.id,
                    message: Self.secretRefusalReason(
                        attention: attention, destination: primary, error: refusal.error
                    )
                )
            }
            throw BackupDryRunError.secretUnavailable(destinationId: primary.id, message: refusal.error.description)
        }

        if let reason = globalExcludesRefusal(for: set) {
            throw BackupDryRunError.globalExcludesUnusable(reason)
        }

        let launch = await backupLaunch(for: set, primary: primary, dryRun: true)

        let (probe, secretError) = await probeDestination(primary)
        if let secretError {
            throw Self.dryRunError(secretError)
        }
        switch probe {
        case .reachable:
            break
        case .offline(let reason):
            throw BackupDryRunError.offline(destinationId: primary.id, reason: reason)
        case .error(let exitClass):
            throw BackupDryRunError.probeFailed(destinationId: primary.id, exitClass)
        case .needsAttention(let attention, let reason):
            throw BackupDryRunError.attention(attention, destinationId: primary.id, message: reason)
        }

        // The builder put `--dry-run` there; this is the check that a later
        // edit cannot quietly take it away. Without it this would be a real
        // backup.
        guard Self.isDryRunBackup(launch.command) else {
            throw BackupDryRunError.notADryRun
        }
        let outcome: ResticOutcome
        do {
            outcome = try await restic.run(launch.command, for: launch.invocation)
        } catch {
            if let secretError = postPreflightSecretError(error) {
                throw Self.dryRunError(secretError)
            }
            if let runnerError = error as? ResticRunnerError {
                throw BackupDryRunError.resticDidNotRun(destinationId: primary.id, runnerError)
            }
            throw BackupDryRunError.resticDidNotRun(destinationId: primary.id, .launchFailed("\(error)"))
        }

        let reportOutcome: BackupDryRunReport.Outcome
        switch outcome.status {
        case .success:
            reportOutcome = .success
        case .warningIncompleteRead:
            reportOutcome = .warning
        case .successUnverified:
            throw BackupDryRunError.unconfirmed(
                destinationId: primary.id,
                reason: "restic's output was cut before its summary, so the dry run cannot be confirmed"
            )
        case .fatal, .repoDoesNotExist, .repoLocked, .wrongPassword, .other:
            throw BackupDryRunError.resticFailed(destinationId: primary.id, outcome.status)
        }

        guard let summary = Self.summary(in: outcome.messages) else {
            throw BackupDryRunError.unconfirmed(destinationId: primary.id, reason: "restic reported no summary")
        }
        guard Self.summaryConfirmsDryRun(outcome.rawOutput) else {
            throw BackupDryRunError.unconfirmed(
                destinationId: primary.id,
                reason: "restic's summary does not say this was a dry run"
            )
        }

        var warnings: [String] = []
        if reportOutcome == .warning {
            warnings.append("some source files could not be read; the figures leave them out")
        }
        let onlineOnly = Self.dryRunOnlineOnlyNotes(
            set: set,
            primary: primary,
            hasCloudSource: CloudStorageSafety.backupDecidesOnlineOnlyFiles(set.sources),
            excludeCloudFiles: launch.excludeCloudFiles,
            cloudSourceNote: launch.cloudSourceNote
        )
        if let warning = onlineOnly.warning {
            warnings.append(warning)
        }
        if set.excludesCaches(applying: globalExcludes) && !launch.excludeCaches {
            warnings.append(
                "--exclude-caches is held back: a CACHEDIR.TAG at or above a source could not be ruled out"
            )
        }

        var logNotes: [String] = []
        if let note = onlineOnly.note {
            logNotes.append(note)
        }
        logNotes.append(globalExcludeNote(for: set, cacheTagFinding: launch.cacheTagFinding))

        return BackupDryRunReport(
            setId: set.id,
            setName: set.name,
            primary: primary,
            outcome: reportOutcome,
            summary: summary,
            cloudFilesExcluded: launch.excludeCloudFiles,
            excludeCaches: launch.excludeCaches,
            excludePatternCount: launch.excludePatternCount,
            resticExitCode: outcome.exitCode,
            warnings: warnings,
            logNotes: logNotes
        )
    }

    /// What a dry run says about online-only files: a path-free warning,
    /// and the run-log note to print beside it.
    ///
    /// The real backup's note is kept except in the one case where a dry
    /// run behaves differently: a set that downloads online-only files,
    /// into a primary that is not itself in cloud storage. There the note
    /// ("online-only files are downloaded") would contradict what the dry
    /// run did, so it is replaced by the warning that the real backup can
    /// add more. A download set whose primary *is* in cloud storage gets no
    /// such warning: its real backup does not download them either, and its
    /// note already says why.
    static func dryRunOnlineOnlyNotes(
        set: BackupSet,
        primary: Destination,
        hasCloudSource: Bool,
        excludeCloudFiles: Bool,
        cloudSourceNote: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> (warning: String?, note: String?) {
        guard hasCloudSource else { return (nil, cloudSourceNote) }
        if set.onlineOnlyFiles == .download {
            guard backupDownloadsOnlineOnlyFiles(set: set, primary: primary, homeDirectory: homeDirectory) else {
                return (nil, cloudSourceNote)
            }
            return (
                "online-only files were not downloaded for the dry run; "
                    + "a real backup downloads them, so it can add more than this",
                nil
            )
        }
        guard !excludeCloudFiles else { return (nil, cloudSourceNote) }
        return ("this restic cannot skip online-only files, so each is reported as unreadable", cloudSourceNote)
    }

    /// `backup --json --dry-run`, exactly where ``ResticCommand/backup(repo:sources:excludes:globalExcludes:excludeCloudFiles:excludeCaches:excludeLargerThan:dryRun:)``
    /// puts the flag. Positional on purpose: `--dry-run` as the value of an
    /// `--exclude` is a pattern, not the flag, and must not count.
    static func isDryRunBackup(_ command: ResticCommand) -> Bool {
        guard let backup = command.argv.firstIndex(of: "backup") else { return false }
        return command.argv[(backup + 1)...].prefix(2) == ["--json", "--dry-run"]
    }

    /// Whether restic's `summary` line carries `"dry_run": true`, which
    /// restic writes only for `backup --dry-run` — every release from 0.17.0,
    /// the supported minimum.
    ///
    /// Read from the raw transcript because ``BackupSummary`` is persisted
    /// into run records and has no business growing a field only this
    /// command reads.
    static func summaryConfirmsDryRun(_ rawOutput: String) -> Bool {
        struct Marker: Decodable {
            let messageType: String?
            let dryRun: Bool?
            enum CodingKeys: String, CodingKey {
                case messageType = "message_type"
                case dryRun = "dry_run"
            }
        }
        let decoder = JSONDecoder()
        for line in rawOutput.split(whereSeparator: \.isNewline).reversed() {
            guard line.first == "{",
                  let marker = try? decoder.decode(Marker.self, from: Data(line.utf8)),
                  marker.messageType == "summary" else { continue }
            return marker.dryRun == true
        }
        return false
    }

    private static func dryRunError(_ failure: PostPreflightSecretError) -> BackupDryRunError {
        switch failure.equivalent {
        case .attention(let attention, let destinationId):
            return .attention(attention, destinationId: destinationId, message: failure.message)
        case .secretUnavailable(let destinationId):
            return .secretUnavailable(destinationId: destinationId, message: failure.message)
        }
    }

    // MARK: - snapshots list / retention preview (#80)

    /// `snapshots list`'s default and largest `limit`.
    public static let snapshotListDefaultLimit = 50
    public static let snapshotListMaximumLimit = 1000

    /// `snapshots list` (#80): one destination's snapshots, newest first,
    /// at most `limit` of them.
    ///
    /// Read-only and lock-free: `restic snapshots` takes no exclusive lock,
    /// and holding the set lock would make the answer wait out an hours-long
    /// backup. Runs the secret pre-flight and the reachability probe first,
    /// and records neither the probe nor a run.
    ///
    /// - Throws: ``RepositoryQueryError``, and nothing else.
    public func listSnapshots(
        _ set: BackupSet,
        destination: Destination,
        limit: Int
    ) async throws -> SnapshotListing {
        try await readOnlyPreflight(destination)
        let outcome = try await readOnlyQuery(
            .snapshots(repo: destination.repoURL),
            invocation: ResticInvocation(destination: destination)
        )
        let snapshots: [Snapshot]
        do {
            snapshots = try parseSnapshots(Self.jsonDocument(in: outcome.rawOutput))
        } catch {
            throw RepositoryQueryError.unreadableOutput(
                destinationId: destination.id,
                reason: "could not read restic's snapshot list: \(error)"
            )
        }
        return SnapshotListing(
            setId: set.id,
            destination: destination,
            totalCount: snapshots.count,
            limit: limit,
            snapshots: Array(Self.newestFirst(snapshots).prefix(max(0, limit)))
        )
    }

    /// `retention preview` (#80): what `set`'s configured policy would keep
    /// and remove on `destination`, from `restic forget --json --dry-run`
    /// with exactly the flags scheduled retention passes, minus `--prune`.
    ///
    /// Under the set lock, after the same pre-flights as every repository
    /// operation. **Never destructive:** the only `forget` it can build has
    /// `--dry-run` and no `--prune`, and that is checked again before launch.
    /// No run record, no `lastSyncedAt`, no repo-status write for the probe.
    ///
    /// A mirror's preview carries its recorded sync state, and the CLI says
    /// in so many words that a preview is not evidence a mirror is safe to
    /// prune: scheduled retention prunes a mirror only after that run's copy
    /// to it succeeded. The authorized way to retention by hand starts with
    /// ``planRetention(_:)`` (#82), never with this.
    ///
    /// - Throws: ``RepositoryQueryError``, and nothing else.
    public func previewRetention(
        _ set: BackupSet,
        destination: Destination
    ) async throws -> RetentionPreview {
        guard let policy = set.retention, !policy.isEmpty else {
            throw RepositoryQueryError.noRetentionPolicy
        }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            throw RepositoryQueryError.busy
        case .failed(let failure):
            logWarning("BackupEngine: cannot acquire the set lock: \(failure)")
            throw RepositoryQueryError.lockUnusable("\(failure)")
        }
        defer { lock.release() }

        try await readOnlyPreflight(destination)

        let command = ResticCommand.forget(repo: destination.repoURL, policy: policy, dryRun: true)
        guard Self.isRetentionPreview(command) else {
            throw RepositoryQueryError.notAPreview
        }

        let previewedAt = now()
        let outcome = try await readOnlyQuery(command, invocation: ResticInvocation(destination: destination))
        let results: [ForgetResult]
        do {
            results = try parseForget(Self.jsonDocument(in: outcome.rawOutput))
        } catch {
            throw RepositoryQueryError.unreadableOutput(
                destinationId: destination.id,
                reason: "could not read restic's retention plan: \(error)"
            )
        }

        let groups = Self.previewGroups(results)

        let mirrorSync: RetentionPreview.MirrorSync?
        if destination.isPrimary {
            mirrorSync = nil
        } else {
            let primary = set.destinations.first(where: { $0.isPrimary })
            mirrorSync = RetentionPreview.MirrorSync(
                lastSyncedAt: stateStore.readRepoStatus(destId: destination.id)?.lastSyncedAt,
                primaryLastSyncedAt: primary.flatMap { stateStore.readRepoStatus(destId: $0.id)?.lastSyncedAt }
            )
        }

        return RetentionPreview(
            setId: set.id,
            destination: destination,
            policy: policy,
            previewedAt: previewedAt,
            groups: groups,
            mirrorSync: mirrorSync,
            fingerprint: RetentionPreview.computeFingerprint(
                setId: set.id,
                destination: destination,
                policy: policy,
                keepIDs: groups.flatMap { $0.keep.map(\.snapshot.id) },
                removeIDs: groups.flatMap { $0.remove.map(\.id) }
            )
        )
    }

    /// restic's groups for display: newest first, each kept snapshot with
    /// restic's reasons.
    private static func previewGroups(_ results: [ForgetResult]) -> [RetentionPreview.Group] {
        results.map { result in
            var reasons: [String: [String]] = [:]
            for reason in result.reasons ?? [] {
                reasons[reason.snapshot.id] = reason.matches ?? []
            }
            return RetentionPreview.Group(
                host: result.host,
                tags: result.tags ?? [],
                paths: result.paths ?? [],
                keep: newestFirst(result.keep ?? []).map {
                    RetentionPreview.Kept(snapshot: $0, reasons: reasons[$0.id] ?? [])
                },
                remove: newestFirst(result.remove ?? [])
            )
        }
    }

    /// `forget` with `--dry-run` and without `--prune`. Every argument after
    /// `forget` is a flag or a number, so a plain membership test is exact.
    static func isRetentionPreview(_ command: ResticCommand) -> Bool {
        command.argv.contains("forget")
            && command.argv.contains("--dry-run")
            && !command.argv.contains("--prune")
    }

    /// Newest first; equal times ordered by id, so the order never depends
    /// on what restic happened to print first.
    static func newestFirst(_ snapshots: [Snapshot]) -> [Snapshot] {
        snapshots.sorted { $0.time != $1.time ? $0.time > $1.time : $0.id < $1.id }
    }

    /// The single-line JSON document restic printed. `rawOutput` is stdout
    /// followed by stderr, and a warning on stderr must not be mistaken for
    /// it, so this takes the first line that opens an array or object.
    static func jsonDocument(in rawOutput: String) throws -> Data {
        struct NoJSONDocument: Error, CustomStringConvertible {
            var description: String { "restic printed no JSON document" }
        }
        for line in rawOutput.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.first == "[" || trimmed.first == "{" {
                return Data(trimmed.utf8)
            }
        }
        throw NoJSONDocument()
    }

    /// The secret pre-flight and the reachability probe, as every
    /// repository operation runs them, with nothing recorded for the probe.
    private func readOnlyPreflight(_ destination: Destination) async throws {
        try await readOnlySecretPreflight(destination)
        try await readOnlyProbe(destination)
    }

    /// The secret half of ``readOnlyPreflight(_:)``.
    private func readOnlySecretPreflight(_ destination: Destination) async throws {
        if let refusal = await secretStoreRefusal(for: [destination]) {
            if let attention = DestinationAttention(refusal.error) {
                throw RepositoryQueryError.attention(
                    attention,
                    destinationId: destination.id,
                    message: Self.secretRefusalReason(
                        attention: attention, destination: destination, error: refusal.error
                    )
                )
            }
            throw RepositoryQueryError.secretUnavailable(
                destinationId: destination.id, message: refusal.error.description
            )
        }
    }

    /// The probe half of ``readOnlyPreflight(_:)``.
    private func readOnlyProbe(
        _ destination: Destination,
        destinationSecretEnv: [String: String]? = nil,
        resticPathOverride: String? = nil,
        expectedExecutableIdentity: String? = nil
    ) async throws {
        let (probe, secretError) = await probeDestination(
            destination,
            destinationSecretEnv: destinationSecretEnv,
            resticPathOverride: resticPathOverride,
            expectedExecutableIdentity: expectedExecutableIdentity
        )
        if let secretError {
            throw Self.queryError(secretError)
        }
        switch probe {
        case .reachable:
            return
        case .offline(let reason):
            throw RepositoryQueryError.offline(destinationId: destination.id, reason: reason)
        case .error(let exitClass):
            throw RepositoryQueryError.probeFailed(destinationId: destination.id, exitClass)
        case .needsAttention(let attention, let reason):
            throw RepositoryQueryError.attention(attention, destinationId: destination.id, message: reason)
        }
    }

    /// One read-only restic command. No `unlock` and no retry on exit 11:
    /// a locked repository is reported.
    private func readOnlyQuery(
        _ command: ResticCommand,
        invocation: ResticInvocation,
        timeout: TimeInterval? = nil
    ) async throws -> ResticOutcome {
        let destination = invocation.destination
        let outcome: ResticOutcome
        do {
            outcome = try await restic.run(command, for: invocation, timeout: timeout)
        } catch {
            throw readOnlyQueryError(error, destination: destination)
        }
        switch outcome.status {
        case .success:
            return outcome
        case .successUnverified:
            throw RepositoryQueryError.unreadableOutput(
                destinationId: destination.id,
                reason: "restic's output was cut short, so it cannot be read in full"
            )
        case .warningIncompleteRead, .fatal, .repoDoesNotExist, .repoLocked, .wrongPassword, .other:
            throw RepositoryQueryError.resticFailed(destinationId: destination.id, outcome.status)
        }
    }

    /// A failure of a read-only query, or of reading what it needs, as a
    /// ``RepositoryQueryError``: a secret problem keeps the pre-flight's
    /// classification (#152), anything else is "restic did not run".
    private func readOnlyQueryError(_ error: any Error, destination: Destination) -> RepositoryQueryError {
        if let secretError = postPreflightSecretError(error) {
            return Self.queryError(secretError)
        }
        if let runnerError = error as? ResticRunnerError {
            return .resticDidNotRun(destinationId: destination.id, runnerError)
        }
        return .resticDidNotRun(destinationId: destination.id, .launchFailed("\(error)"))
    }

    private static func queryError(_ failure: PostPreflightSecretError) -> RepositoryQueryError {
        switch failure.equivalent {
        case .attention(let attention, let destinationId):
            return .attention(attention, destinationId: destinationId, message: failure.message)
        case .secretUnavailable(let destinationId):
            return .secretUnavailable(destinationId: destinationId, message: failure.message)
        }
    }

    // MARK: - runCheck

    /// One scheduled integrity check: `--read-data-subset=n/t` against the
    /// primary with `n` rotating through the slice cursor, plus a
    /// structure-only check of every reachable secondary on every
    /// ``secondaryCheckEveryNChecks``th successful check
    /// (`docs/scheduling.md` §Check scheduling).
    ///
    /// `checkSliceCursor` (and the secondary-rotation counter) are persisted
    /// **only** when the primary check succeeded — a failed check must
    /// re-verify the same slice next time rather than skip past it.
    ///
    /// Returns a ``CheckRunOutcome`` so callers cannot confuse a repository
    /// check that ran and failed with lock or schedule-state infrastructure
    /// that prevented a safe attempt. `run-set --kind check` passes
    /// ``RunTrigger/manual`` so the run record reflects a manual trigger.
    public func runCheck(_ set: BackupSet, trigger: RunTrigger = .scheduled) async -> CheckRunOutcome {
        guard let primary = set.destinations.first(where: { $0.isPrimary }) else {
            let reason = "backup set \"\(set.name)\" has no primary destination"
            logWarning("BackupEngine: \(reason) — cannot check")
            return .misconfigured(reason: reason)
        }
        if let refusal = await secretStoreRefusal(for: [primary]) {
            if let attention = DestinationAttention(refusal.error) {
                return .misconfigured(reason: Self.secretRefusalReason(
                    attention: attention, destination: refusal.destination, error: refusal.error
                ))
            }
            return .retryable(reason: "the secret store is unavailable")
        }
        await refreshSecondarySecretAttention(of: set)

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            recordSkipped(kind: .check, setId: set.id, destId: primary.id, trigger: trigger)
            return .skipped
        case .failed(let failure):
            recordLockFailure(
                kind: .check, setId: set.id, destId: primary.id, trigger: trigger, failure: failure
            )
            return .infrastructureFailure(reason: "backup-set lock unusable — \(failure)")
        }
        defer { lock.release() }
        // Declared after the lock defer, so it unwinds *first*: the live
        // progress record is removed while the lock is still held, on every
        // exit path (T09 step 8 — "clear current-run, release lock").
        defer { try? stateStore.clearCurrentRun(setId: set.id) }

        // Attempt semantics, exactly like `lastBackupStart`.
        let updatedScheduleState: ScheduleState
        var priorCheckStart: Date?
        do {
            updatedScheduleState = try updateScheduleState(setId: set.id) {
                priorCheckStart = $0.lastCheckStart
                $0.lastCheckStart = self.now()
            }
        } catch {
            let reason = "schedule state unusable — \(error)"
            recordInfrastructureFailure(
                kind: .check,
                setId: set.id,
                destId: primary.id,
                trigger: trigger,
                reason: reason
            )
            return .infrastructureFailure(reason: reason)
        }

        let totalSlices = set.checkPolicy?.readDataSubsetSlices ?? Self.defaultCheckSlices
        let previousState = updatedScheduleState.sets[set.id]
        let slice = ScheduleMath.nextCheckSlice(
            cursor: previousState?.checkSliceCursor ?? 0,
            totalSlices: totalSlices
        )
        let checkCount = (previousState?.checkCount ?? 0) + 1

        let primaryCheckResult = await performChild(
            kind: .check,
            setId: set.id,
            destination: primary,
            trigger: trigger,
            groupId: nil,
            phase: "checking",
            command: .check(repo: primary.repoURL, readDataSubset: "\(slice.n)/\(totalSlices)"),
            invocation: ResticInvocation(destination: primary),
            streamProgress: false
        )
        let primaryCheck: ChildRun
        switch primaryCheckResult {
        case .completed(let child):
            primaryCheck = child
        case .deferred(let reason):
            return .infrastructureFailure(reason: reason)
        case .infrastructureFailure(let failure):
            return .infrastructureFailure(reason: failure.reason)
        }
        // Seen after the pre-flight (#152): the outcome it would give —
        // unless the run record itself failed, which `verdict` puts first.
        if case .secret(let equivalent, let message) = primaryCheck.verdict {
            if Self.preflightWouldRefuse(equivalent),
               let failure = withdrawAttempt(setId: set.id, \.lastCheckStart, restoring: priorCheckStart) {
                return .infrastructureFailure(reason: "\(message); \(failure)")
            }
            switch equivalent {
            case .attention:
                return .misconfigured(reason: message)
            case .secretUnavailable:
                return .retryable(reason: message)
            }
        }
        var statuses = [primaryCheck.child.status]
        var infrastructureFailures: [String] = []
        if let reason = primaryCheck.infrastructureFailureReason {
            infrastructureFailures.append("primary \"\(primary.label)\": \(reason)")
        }

        if primaryCheck.child.status == .success {
            // SAFETY: cursor advances only on success.
            do {
                try updateScheduleState(setId: set.id) { state in
                    state.checkSliceCursor = slice.newCursor
                    state.checkCount = checkCount
                }
            } catch {
                let reason = "could not persist the successful check cursor — \(error)"
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(reason: reason)
            }

            if checkCount % Self.secondaryCheckEveryNChecks == 0 {
                for secondary in set.destinations where !secondary.isPrimary {
                    let (probe, _) = await probeDestination(secondary)
                    record(probe: probe, for: secondary)
                    guard probe == .reachable else { continue }
                    let secondaryCheckResult = await performChild(
                        kind: .check,
                        setId: set.id,
                        destination: secondary,
                        trigger: trigger,
                        groupId: primaryCheck.child.runId,
                        phase: "checking",
                        // Structure-only: no `--read-data-subset`.
                        command: .check(repo: secondary.repoURL),
                        invocation: ResticInvocation(destination: secondary),
                        streamProgress: false
                    )
                    switch secondaryCheckResult {
                    case .completed(let secondaryCheck):
                        // A secret refusal before restic ran is the probe's
                        // answer, a skipped mirror, not a failed check (#172).
                        if !Self.refusesOnlyMirror(secondaryCheck.verdict, mirror: secondary) {
                            statuses.append(secondaryCheck.child.status)
                        }
                        if let reason = secondaryCheck.infrastructureFailureReason {
                            infrastructureFailures.append(
                                "secondary \"\(secondary.label)\": \(reason)"
                            )
                        }
                    case .infrastructureFailure(let reason):
                        infrastructureFailures.append(
                            "secondary \"\(secondary.label)\": \(reason)"
                        )
                    case .deferred(let reason):
                        infrastructureFailures.append(
                            "secondary \"\(secondary.label)\": \(reason)"
                        )
                    }
                }
            }
        }

        if !infrastructureFailures.isEmpty {
            return .infrastructureFailure(reason: infrastructureFailures.joined(separator: "; "))
        }
        return .completed(Self.worstStatus(statuses))
    }

    // MARK: - Mirror evidence (#111)

    /// Why `mirror` may not be pruned right now, or `nil` when live evidence
    /// shows it is caught up to `primary`.
    ///
    /// **The caller must hold the set lock**, and must run this again before
    /// each destructive command instead of keeping an answer: the lock stops
    /// this machine's operations on this set, not another machine, another
    /// set or a hand-run restic using the same repository. There is no
    /// restic transaction across two repositories, so a change made after
    /// this answer is not seen. That cannot make the answer dangerous:
    /// snapshots added to the primary later are still on the primary.
    ///
    /// Reads, all pinned to `executableIdentity`: each repository's id, its
    /// snapshot files by name, and its snapshot listing. No
    /// timestamp, run record or repo-status is consulted, and nothing is
    /// written. See ``RepositoryEvidence/refusal(primary:mirror:)`` for the
    /// rule.
    private func mirrorSkip(
        mirror: Destination,
        primary: Destination?,
        executableIdentity: String?
    ) async -> PruneRepositorySkipReason? {
        switch await mirrorVerdict(mirror: mirror, primary: primary, executableIdentity: executableIdentity) {
        case .refused(let skip): return skip
        case .caughtUp: return nil
        }
    }

    private enum MirrorVerdict {
        case refused(PruneRepositorySkipReason)
        /// The mirror as it was compared, for a caller that prunes it at
        /// another address (``remoteRepositorySkip``).
        case caughtUp(mirror: RepositoryEvidence)
    }

    /// ``mirrorSkip`` with the identity of what was proven.
    private func mirrorVerdict(
        mirror: Destination,
        primary: Destination?,
        mirrorSecretEnv: [String: String]? = nil,
        executablePath: String? = nil,
        executableIdentity: String?
    ) async -> MirrorVerdict {
        guard let primary else { return .refused(.staleMirror(.noPrimary)) }
        do {
            let primaryInvocation = ResticInvocation(
                destination: primary,
                resticPathOverride: executablePath,
                expectedExecutableIdentity: executableIdentity,
                ignoresHostFilter: true
            )
            let mirrorInvocation = ResticInvocation(
                destination: mirror,
                destinationSecretEnv: mirrorSecretEnv,
                resticPathOverride: executablePath,
                expectedExecutableIdentity: executableIdentity,
                ignoresHostFilter: true
            )
            try await readOnlyProbe(primary, expectedExecutableIdentity: executableIdentity)
            let primaryEvidence = try await repositoryEvidence(primaryInvocation)
            let mirrorEvidence = try await repositoryEvidence(mirrorInvocation)
            guard let refusal = RepositoryEvidence.refusal(primary: primaryEvidence, mirror: mirrorEvidence) else {
                return .caughtUp(mirror: mirrorEvidence)
            }
            logWarning("BackupEngine: \(refusal.message(mirrorLabel: mirror.label))")
            return .refused(.staleMirror(refusal))
        } catch {
            let queryError = error as? RepositoryQueryError
                ?? .unreadableOutput(destinationId: primary.id, reason: "\(error)")
            logWarning(
                "BackupEngine: cannot tell whether mirror \"\(mirror.label)\" is caught up, "
                    + "so it will not be pruned: \(queryError)"
            )
            return .refused(.mirrorUnverified(queryError))
        }
    }

    /// Why remote maintenance may not prune `mirror`, or `nil` when the
    /// repository at the exact ssh target and path the prune will be given
    /// has the id and the snapshots of the one that was `compared`.
    ///
    /// The evidence was read through the destination's own URL, but
    /// `sshTarget` and `remoteRepoPath` are separate settings, so the prune
    /// could run on a repository nothing was compared with. The id catches
    /// an unrelated repository. It does not catch a copy of the mirror's
    /// files (`cp -a`, rsync, a filesystem snapshot), which keeps the id and
    /// opens with the same password; a stale one differs in its snapshot
    /// ids, which hash each snapshot's whole content.
    ///
    /// A copy that is identical and current cannot be told apart. Pruning it
    /// removes only data that no snapshot in it references. Nor is a
    /// repository replaced between these reads and the prune noticed.
    ///
    /// Bounded, because it runs while the set lock is held.
    private func remoteRepositorySkip(
        mirror: Destination,
        operands: (sshTarget: String, repoPath: String, resticPath: String),
        compared: RepositoryEvidence
    ) async -> PruneRepositorySkipReason? {
        func refused(_ refusal: MirrorRefusal) -> PruneRepositorySkipReason {
            logWarning("BackupEngine: \(refusal.message(mirrorLabel: mirror.label))")
            return .staleMirror(refusal)
        }
        do {
            let identity = try await remoteRead(
                .catConfig(sshTarget: operands.sshTarget, resticPath: operands.resticPath, repoPath: operands.repoPath),
                mirror: mirror
            )
            guard try Self.repositoryId(identity) == compared.repositoryId else {
                return refused(.remoteRepositoryDiffers)
            }
            let stored = try await remoteRead(
                .listSnapshotIDs(
                    sshTarget: operands.sshTarget, resticPath: operands.resticPath, repoPath: operands.repoPath
                ),
                mirror: mirror
            )
            guard try Self.snapshotIDs(stored) == Set(compared.snapshots.map(\.id)) else {
                return refused(.remoteSnapshotsDiffer)
            }
            return nil
        } catch let error as UnreadableRepositoryError {
            return .mirrorUnverified(.unreadableOutput(
                destinationId: mirror.id, reason: "on the maintenance host, \(error.reason)"
            ))
        } catch let error as RepositoryQueryError {
            return .mirrorUnverified(error)
        } catch {
            return .mirrorUnverified(readOnlyQueryError(error, destination: mirror))
        }
    }

    /// One read of ``remoteRepositorySkip``, complete and successful.
    private func remoteRead(_ command: RemoteResticCommand, mirror: Destination) async throws -> ResticOutcome {
        let outcome = try await restic.runRemoteMaintenance(
            command, destination: mirror, timeout: Self.remoteReadTimeout
        )
        switch outcome.status {
        case .success:
            return outcome
        case .successUnverified:
            throw UnreadableRepositoryError(reason: "restic's answer was cut off before its end")
        case .repoLocked:
            throw RepositoryQueryError.resticFailed(destinationId: mirror.id, .repoLocked)
        case .warningIncompleteRead, .fatal, .repoDoesNotExist, .wrongPassword, .other:
            // Not `secret_rejected` or `repository_not_initialized`: the
            // mirror's own address has just accepted this password, so the
            // setting to repair is the remote path.
            throw RepositoryQueryError.resticFailed(destinationId: mirror.id, .fatal(
                stderrSummary: "The repository in its remote maintenance settings could not be read over SSH "
                    + "(exit code \(outcome.exitCode)). Check the SSH target and the remote repository path."
            ))
        }
    }

    /// Longer than ``Reachability/probeTimeout``: ssh alone may take
    /// `ConnectTimeout`'s 15 seconds.
    private static let remoteReadTimeout: TimeInterval = 30

    private struct UnreadableRepositoryError: Error {
        let reason: String
    }

    /// The complete repository id in `restic cat config`'s output.
    private static func repositoryId(_ outcome: ResticOutcome) throws -> String {
        let id: String
        do {
            id = try parseRepositoryConfig(Data(unstructuredStdout(outcome).joined(separator: "\n").utf8)).id
        } catch {
            throw UnreadableRepositoryError(reason: "the output of \"cat config\" is not a repository configuration")
        }
        guard isCompleteSnapshotID(id) else {
            throw UnreadableRepositoryError(reason: "the repository's id is not a complete restic hash")
        }
        return id
    }

    /// The complete ids in `restic list snapshots`' output.
    private static func snapshotIDs(_ outcome: ResticOutcome) throws -> Set<String> {
        var ids: Set<String> = []
        for line in unstructuredStdout(outcome) {
            let id = line.trimmingCharacters(in: .whitespaces)
            if id.isEmpty { continue }
            guard isCompleteSnapshotID(id) else {
                throw UnreadableRepositoryError(reason: "restic's list of snapshot files is not a list of ids")
            }
            ids.insert(id)
        }
        return ids
    }

    /// One repository's id and complete snapshot listing.
    ///
    /// The snapshot files are also listed by name, and any difference
    /// between the two lists refuses. Before 0.20, restic leaves a snapshot
    /// it cannot read out of `snapshots --json` and exits 0, and a primary
    /// listing with a gap would prove a mirror current that lacks exactly
    /// that snapshot. A snapshot that was only in the second list arrived
    /// while the lists were being read, so they describe no single state.
    private func repositoryEvidence(_ invocation: ResticInvocation) async throws -> RepositoryEvidence {
        let destination = invocation.destination
        let repo = destination.repoURL
        func unreadable(_ reason: String) -> RepositoryQueryError {
            .unreadableOutput(destinationId: destination.id, reason: reason)
        }

        let identity = try await readOnlyQuery(
            .catConfig(repo: repo), invocation: invocation, timeout: Reachability.probeTimeout
        )
        let repositoryId: String
        let storedIDs: Set<String>
        do {
            repositoryId = try Self.repositoryId(identity)
            storedIDs = try Self.snapshotIDs(
                await readOnlyQuery(.listSnapshotIDs(repo: repo), invocation: invocation)
            )
        } catch let error as UnreadableRepositoryError {
            throw unreadable(error.reason)
        }

        let outcome = try await readOnlyQuery(.snapshots(repo: repo), invocation: invocation)
        let snapshots = try Self.snapshotRecords(outcome, of: destination)
        let readIDs = Set(snapshots.map(\.id))
        let unread = storedIDs.subtracting(readIDs).count
        guard unread == 0 else {
            throw unreadable(
                "restic could not read \(unread) of the repository's \(storedIDs.count) snapshots. Another "
                    + "machine may have removed them meanwhile, so try again; if this repeats, check that repository"
            )
        }
        guard readIDs == storedIDs else {
            throw unreadable("the repository's snapshots changed while they were being read; try again")
        }
        return RepositoryEvidence(repositoryId: repositoryId, snapshots: snapshots)
    }

    /// The answer of `snapshots --json`, every element of it or an error.
    private static func snapshotRecords(
        _ outcome: ResticOutcome,
        of destination: Destination
    ) throws -> [SnapshotRecord] {
        do {
            let document = unstructuredStdout(outcome).joined(separator: "\n")
            return try JSONDecoder().decode([SnapshotRecord].self, from: Data(document.utf8))
        } catch {
            throw RepositoryQueryError.unreadableOutput(
                destinationId: destination.id, reason: "could not read restic's snapshot list: \(error)"
            )
        }
    }

    /// Stdout's lines from a command with no NDJSON envelope, without
    /// stderr: `rawOutput` holds both, and an ssh or cache warning must not
    /// be read as part of the answer, nor make it unreadable.
    private static func unstructuredStdout(_ outcome: ResticOutcome) -> [String] {
        outcome.messages.compactMap { message in
            guard case .unparsed(let line) = message else { return nil }
            return line
        }
    }

    // MARK: - Manual retention (#82)

    /// `retention plan`: the exact snapshots manual retention would keep and
    /// remove in every repository of `set` that can be judged now. Changes no
    /// repository and records no run.
    ///
    /// While ``ManualRetentionApplyAvailability`` is closed the plan carries
    /// no token, so nothing it returns can lead to a deletion.
    ///
    /// - Throws: ``RetentionError``, and nothing else.
    public func planRetention(_ set: BackupSet) async throws -> RetentionPlan {
        try await planRetentionUnchecked(set, issuingToken: ManualRetentionApplyAvailability.isEnabled)
    }

    /// `retention apply`: removes exactly the snapshots `token` lists.
    ///
    /// **Refuses before touching anything** while
    /// ``ManualRetentionApplyAvailability`` is closed: no lock, no token
    /// read, no secret, no run record, no subprocess. The helper refuses
    /// earlier still, so this is the second gate and not the only one.
    ///
    /// - Throws: ``RetentionError``, and then nothing was removed.
    public func applyRetention(_ set: BackupSet, token: String) async throws -> RetentionApplyReport {
        guard ManualRetentionApplyAvailability.isEnabled else {
            throw RetentionError.unavailableInThisBuild
        }
        return try await applyRetentionUnchecked(set, token: token)
    }

    /// ``planRetention(_:)`` without the gate's say over the token.
    ///
    /// `internal` on purpose, like ``applyRetentionUnchecked(_:token:)``:
    /// tests reach both, and nothing that ships can.
    func planRetentionUnchecked(_ set: BackupSet, issuingToken: Bool) async throws -> RetentionPlan {
        let (policy, primary) = try Self.retentionScope(set)
        let lock = try acquireRetentionLock(setId: set.id)
        defer { lock.release() }
        guard let executable = restic.maintenanceExecutable() else { throw RetentionError.resticUnavailable }

        // The primary first: every mirror is judged against it, so any
        // problem here refuses the whole plan.
        let primaryTarget: RetentionTarget
        let primaryPlan: RetentionPlannedTarget
        do {
            primaryTarget = try await retentionTarget(primary, executable: executable)
            primaryPlan = try await plannedTarget(primaryTarget, policy: policy)
        } catch {
            throw Self.retentionProblem(error, destination: primary).error
        }
        guard !primaryPlan.plan.groups.isEmpty else {
            throw RetentionError.refused(
                destinationId: primary.id,
                reason: "The primary holds no snapshots, so there is nothing to apply retention to."
            )
        }

        var entries: [RetentionPlan.Entry] = []
        var excluded: [RetentionPlan.Exclusion] = []
        var authorized: [RetentionAuthorizedDestination] = []
        var repositoryIds: Set<String> = [primaryPlan.plan.repositoryId]
        for mirror in set.destinations where !mirror.isPrimary {
            do {
                let target = try await retentionTarget(mirror, executable: executable)
                let planned = try await plannedTarget(target, policy: policy)
                if let refusal = RepositoryEvidence.refusal(
                    primary: primaryPlan.plan.evidence, mirror: planned.plan.evidence
                ) {
                    throw RetentionProblem.behind(refusal, mirror: mirror)
                }
                // Two mirrors that are one repository. The rule above only
                // compares a mirror with the primary.
                guard repositoryIds.insert(planned.plan.repositoryId).inserted else {
                    throw RetentionProblem(exclusion: .sameRepository, error: .refused(
                        destinationId: mirror.id,
                        reason: "Mirror \"\(mirror.label)\" reports the same repository id as another mirror in this "
                            + "set. Check both destinations' paths."
                    ))
                }
                entries.append(RetentionPlan.Entry(destination: mirror, groups: planned.display))
                authorized.append(target.authorized(planned.plan))
            } catch {
                let problem = Self.retentionProblem(error, destination: mirror)
                excluded.append(RetentionPlan.Exclusion(
                    destination: mirror, reason: problem.exclusion, message: problem.message
                ))
                logWarning("BackupEngine: leaving mirror \"\(mirror.label)\" out of the retention plan: "
                    + problem.exclusion.rawValue)
            }
        }
        entries.append(RetentionPlan.Entry(destination: primary, groups: primaryPlan.display))
        authorized.append(primaryTarget.authorized(primaryPlan.plan))

        var token: RetentionPlan.Token?
        if issuingToken, authorized.contains(where: { !$0.removeIDs.isEmpty }) {
            let authorization = RetentionAuthorization(
                version: RetentionAuthorization.currentVersion,
                policy: policy,
                resticExecutablePath: executable.path,
                resticExecutableIdentity: executable.identity,
                environmentFingerprint: restic.addressingEnvironmentFingerprint(),
                destinations: authorized
            )
            do {
                let issued = try previewTokens.issueRetention(
                    machineId: machineId, set: set, config: config, authorization: authorization
                )
                token = RetentionPlan.Token(value: issued.value, expiresAt: issued.expiresAt)
            } catch PreviewTokenError.unknown {
                // Not well formed. Every check above rules it out; saying
                // "make a preview first" would be the wrong answer to it.
                throw RetentionError.refused(destinationId: nil, reason: "The plan is not complete, so it was discarded.")
            } catch let error as PreviewTokenError {
                throw RetentionError(error)
            } catch {
                throw RetentionError.busy
            }
        }
        return RetentionPlan(
            setId: set.id, policy: policy, destinations: entries, excluded: excluded, token: token
        )
    }

    /// The destructive half of manual retention, minus the containment gate.
    ///
    /// SAFETY, in order, each step refusing rather than guessing:
    ///
    /// 1. The set lock, then the machine-wide destructive gate, both held to
    ///    the end.
    /// 2. The token is read, not spent, and the machine, set, configuration,
    ///    policy, restic binary, environment and every destination must be
    ///    what it was issued for.
    /// 3. **Every** destination in it is read again and compared, before any
    ///    is changed. A destination that is offline or unreadable now refuses
    ///    the whole request; apply never works on fewer or more than were
    ///    reviewed. A definite mismatch also spends the token.
    /// 4. The token is spent. Nothing restores it.
    /// 5. Mirrors in config order, then the primary, so an interrupted
    ///    request leaves the primary holding at least what every mirror was
    ///    compared with. Each launch is preceded by one more read of that
    ///    repository, and for a mirror of the primary too, because another
    ///    machine does not honour this machine's locks. Finding exactly the
    ///    ids of step 3 is #111's proof again: an id is the hash of the
    ///    snapshot's whole content.
    /// 6. What happened is established by listing, never by the exit code,
    ///    and anything but complete success stops the rest.
    ///
    /// The command names the ids in the token and carries no policy, so what
    /// another machine adds after the last read cannot be deleted by it.
    ///
    /// - Throws: ``RetentionError``, only before step 4.
    func applyRetentionUnchecked(_ set: BackupSet, token: String) async throws -> RetentionApplyReport {
        let (policy, _) = try Self.retentionScope(set)
        let lock = try acquireRetentionLock(setId: set.id)
        defer { lock.release() }
        // Declared after the lock defer, so it unwinds *first*: the live
        // progress record is removed while the lock is still held.
        defer { try? stateStore.clearCurrentRun(setId: set.id) }
        let gate = try acquireRetentionGate()
        defer { gate.release() }

        let stored: PreviewToken
        do {
            stored = try previewTokens.retentionToken(token, machineId: machineId, setId: set.id)
        } catch let error as PreviewTokenError {
            throw RetentionError(error)
        } catch {
            throw RetentionError.busy
        }
        guard let authorization = stored.retention else { throw RetentionError.previewRequired }

        /// A definite mismatch: spends the token, so that a plan that has
        /// stopped matching cannot start to match again. `previewStale` says
        /// the token is spent, so when that could not be recorded this is the
        /// store's failure instead: the token is still good, and the next
        /// attempt compares everything again.
        func stale(_ destinationId: UUID?, _ reason: String) -> RetentionError {
            do {
                try previewTokens.invalidateRetention(token)
            } catch PreviewTokenError.unknown {
                // No longer in the index, so it can never be used either.
            } catch {
                logWarning("BackupEngine: a retention plan no longer matches (\(reason)), "
                    + "and could not be invalidated: \(error)")
                return (error as? PreviewTokenError).map(RetentionError.init) ?? .busy
            }
            return .previewStale(destinationId: destinationId, reason: reason)
        }

        guard let executable = restic.maintenanceExecutable() else { throw RetentionError.resticUnavailable }
        guard executable.path == authorization.resticExecutablePath,
              executable.identity == authorization.resticExecutableIdentity else {
            throw stale(nil, "restic was replaced after the plan was made")
        }
        guard restic.addressingEnvironmentFingerprint() == authorization.environmentFingerprint else {
            throw stale(nil, "the plan was made for another user or home directory")
        }
        guard policy == authorization.policy else {
            throw stale(nil, "the retention policy changed after the plan was made")
        }
        let configFingerprint: String
        do {
            configFingerprint = try PreviewTokenStore.retentionFingerprint(config, set: set)
        } catch {
            throw RetentionError.refused(destinationId: nil, reason: "The configuration could not be compared.")
        }
        guard configFingerprint == stored.configFingerprint else {
            throw stale(nil, "the configuration changed after the plan was made")
        }

        // Every destination, before anything changes. Captured once: the
        // address, secret environment and binary compared here are the ones
        // every later command receives.
        var work: [(authorized: RetentionAuthorizedDestination, target: RetentionTarget)] = []
        for authorized in authorization.destinations {
            guard let destination = set.destinations.first(where: { $0.id == authorized.destinationId }),
                  destination.isPrimary == authorized.isPrimary else {
                throw stale(authorized.destinationId, "a destination in the plan is no longer part of the set")
            }
            let target: RetentionTarget
            do {
                target = try await retentionTarget(destination, executable: executable)
            } catch {
                throw Self.retentionProblem(error, destination: destination).error
            }
            guard target.fingerprint == authorized.effectiveDestinationFingerprint else {
                throw stale(destination.id, "the address or credentials of \"\(destination.label)\" changed")
            }
            work.append((authorized, target))
        }
        guard let primaryWork = work.last, primaryWork.authorized.isPrimary else {
            throw RetentionError.previewRequired
        }
        var primaryEvidence: RepositoryEvidence?
        for (authorized, target) in [primaryWork] + work.dropLast() {
            let destination = target.configured
            let fresh: RetentionRepositoryPlan
            do {
                fresh = try await plannedTarget(target, policy: policy).plan
            } catch {
                throw Self.retentionProblem(error, destination: destination).error
            }
            if let mismatch = RetentionPlanMismatch.between(authorized: authorized, fresh: fresh) {
                throw stale(destination.id, Self.staleReason(mismatch, destination: destination))
            }
            if let primaryEvidence {
                if let refusal = RepositoryEvidence.refusal(primary: primaryEvidence, mirror: fresh.evidence) {
                    throw stale(destination.id, refusal.message(mirrorLabel: destination.label))
                }
            } else {
                primaryEvidence = fresh.evidence
            }
        }

        // The point of no return.
        do {
            try previewTokens.consumeRetention(token, expected: stored)
        } catch let error as PreviewTokenError {
            throw RetentionError(error)
        } catch {
            throw RetentionError.busy
        }

        var entries: [RetentionApplyReport.Entry] = []
        var groupId: String?
        var stopped = false
        for (authorized, target) in work {
            guard !authorized.removeIDs.isEmpty else {
                entries.append(Self.idleEntry(authorized, .unchanged))
                continue
            }
            guard !stopped else {
                entries.append(Self.idleEntry(authorized, .notAttempted))
                continue
            }
            let entry = await forgetSnapshotsChild(
                authorized,
                target: target,
                primary: authorized.isPrimary ? nil : primaryWork,
                setId: set.id,
                groupId: groupId
            )
            if groupId == nil { groupId = entry.runId }
            stopped = !entry.finished
            entries.append(entry)
        }
        return RetentionApplyReport(groupId: groupId, destinations: entries)
    }

    /// The **single** place `forget` by id is ever invoked. It takes its ids
    /// from the spent token and nowhere else.
    ///
    /// - Parameter primary: for a mirror, the primary it was proven against,
    ///   which must still be exactly that at the launch.
    private func forgetSnapshotsChild(
        _ authorized: RetentionAuthorizedDestination,
        target: RetentionTarget,
        primary: (authorized: RetentionAuthorizedDestination, target: RetentionTarget)?,
        setId: UUID,
        groupId: String?
    ) async -> RetentionApplyReport.Entry {
        // Already true of every stored token. Asked again so that no path to
        // this function can turn bad data into the builder's trap.
        if let problem = ResticCommand.forgetSnapshotsProblem(authorized.removeIDs) {
            return RetentionApplyReport.Entry(
                destinationId: authorized.destinationId, isPrimary: authorized.isPrimary, outcome: .nothingRemoved,
                plannedRemoveCount: authorized.removeIDs.count, removedCount: 0, runId: nil, failure: .failed,
                message: "The plan cannot be carried out: \(problem)."
            )
        }
        let observation = RetentionObservation()
        let result = await performChild(
            kind: .prune,
            setId: setId,
            destination: target.configured,
            trigger: .manual,
            groupId: groupId,
            phase: "retention",
            command: .forgetSnapshots(repo: target.resolved.repoURL, snapshotIDs: authorized.removeIDs),
            invocation: target.unfiltered,
            streamProgress: false,
            launchPreflight: { [self] in
                if let primary {
                    try await confirmUnchanged(primary.authorized, target: primary.target, observation: observation)
                }
                try await confirmUnchanged(authorized, target: target, observation: observation)
            },
            beforeLaunch: { observation.update { $0.reachedLaunch = true } },
            afterLaunchFailure: { observation.update { $0.launchFailed = true } },
            settleOutcome: { [self] outcome in
                let settled = await settleRetention(authorized, target: target, outcome: outcome)
                observation.update { $0.settled = settled }
                return (settled.outcome == .applied ? .success : .failed, settled.message)
            },
            callerHoldsDestructiveAuditGate: true
        )

        func entry(
            _ outcome: RetentionOutcome, removed: Int?, runId: String?,
            failure: RetentionApplyReport.Entry.Failure?, message: String?
        ) -> RetentionApplyReport.Entry {
            RetentionApplyReport.Entry(
                destinationId: authorized.destinationId, isPrimary: authorized.isPrimary, outcome: outcome,
                plannedRemoveCount: authorized.removeIDs.count, removedCount: removed, runId: runId,
                failure: failure, message: message
            )
        }

        let run: ChildRun
        switch result {
        case .completed(let child):
            run = child
        case .deferred(let reason):
            return entry(.nothingRemoved, removed: 0, runId: nil, failure: .failed, message: reason)
        case .infrastructureFailure(let failure):
            // `auditRunId` is an earlier run, so it is not this one's id; the
            // reason names it.
            return entry(
                .nothingRemoved, removed: 0, runId: nil,
                failure: failure.auditRunId == nil ? .historyUnusable : .auditIncomplete, message: failure.reason
            )
        }

        let seen = observation.value
        let outcome: RetentionOutcome
        let removed: Int?
        let failure: RetentionApplyReport.Entry.Failure?
        var message: String?
        if let settled = seen.settled {
            (outcome, removed, message) = (settled.outcome, settled.removed, settled.message)
            failure = settled.outcome == .applied ? nil : .failed
        } else {
            if case .secret(_, let reason) = run.verdict {
                message = reason
            } else {
                message = run.nonSecretPreflightFailure?.message ?? "restic did not run."
            }
            failure = seen.planChanged ? .planChanged : .failed
            if !seen.reachedLaunch || seen.launchFailed {
                (outcome, removed) = (.nothingRemoved, 0)
            } else {
                // A launch was under way: restic refused the repository lock
                // and the check before the second attempt then failed, or the
                // launch stopped half way. That changed nothing, but look
                // rather than infer it.
                let settled = await settleRetention(authorized, target: target, outcome: nil)
                (outcome, removed) = (settled.outcome, settled.removed)
                if settled.outcome != .nothingRemoved { message = settled.message }
            }
        }
        if let auditFailure = run.infrastructureFailure {
            return entry(
                outcome, removed: removed, runId: run.child.runId,
                failure: .auditIncomplete, message: auditFailure.reason
            )
        }
        return entry(outcome, removed: removed, runId: run.child.runId, failure: failure, message: message)
    }

    /// The last look before a launch: the repository `authorized` names
    /// still has its id and holds exactly its snapshots.
    private func confirmUnchanged(
        _ authorized: RetentionAuthorizedDestination,
        target: RetentionTarget,
        observation: RetentionObservation
    ) async throws {
        let label = target.configured.label
        do {
            let (repositoryId, ids) = try await repositoryIdentityAndIDs(target)
            guard repositoryId == authorized.repositoryId, ids == authorized.allIDs else {
                observation.update { $0.planChanged = true }
                throw RetentionLaunchRefusal(
                    message: "\"\(label)\" changed after the plan was checked, so nothing was removed. Make a new plan."
                )
            }
        } catch {
            if let refusal = error as? RetentionLaunchRefusal { throw refusal }
            let problem = Self.retentionProblem(error, destination: target.configured)
            throw RetentionLaunchRefusal(
                message: "\"\(label)\" could not be checked just before the deletion, so nothing was removed. "
                    + problem.message
            )
        }
    }

    /// What one finished `forget` by id changed.
    private func settleRetention(
        _ authorized: RetentionAuthorizedDestination,
        target: RetentionTarget,
        outcome: ResticOutcome?
    ) async -> RetentionSettlement {
        let live = await liveSnapshotIDs(target)
        let (result, removed) = RetentionOutcome.settle(
            exitCode: outcome?.exitCode, authorized: authorized, live: live
        )
        let planned = authorized.removeIDs.count
        let exit = outcome.map { "exit code \($0.exitCode)" } ?? "no result"
        let message: String?
        switch result {
        case .applied, .notAttempted, .unchanged:
            message = nil
        case .removedNotPruned:
            message = "All \(planned) planned snapshots were removed, but restic did not finish reclaiming their "
                + "space (\(exit)). Reclaim the space separately; applying retention again will not do it."
        case .partiallyRemoved:
            message = "Only \(removed ?? 0) of the \(planned) planned snapshots were removed (\(exit)). "
                + "Make a new plan for the rest."
        case .nothingRemoved:
            // Not exit 3's shared text, which is about an unreadable source.
            let cause: String
            if let outcome, outcome.exitCode != 0, outcome.status != .warningIncompleteRead {
                cause = outcome.status.userFacingMessage
            } else {
                cause = "restic left all of them in place (\(exit))."
            }
            message = "None of the \(planned) planned snapshots was removed. \(cause)"
        case .unknown:
            message = live == nil
                ? "The repository could not be listed afterwards, so what was removed is not known (\(exit))."
                : "A snapshot that was to be kept is missing, so something else changed this repository too (\(exit))."
        }
        return RetentionSettlement(outcome: result, removed: removed, message: message)
    }

    /// Every id in the repository after a command finished, or `nil`.
    ///
    /// Falls back to `--no-lock`, because a `forget` that was killed leaves
    /// its exclusive lock behind. That is acceptable here and nowhere else:
    /// the answer is a report, never permission to delete.
    private func liveSnapshotIDs(_ target: RetentionTarget) async -> Set<String>? {
        for noLock in [false, true] {
            let outcome: ResticOutcome
            do {
                outcome = try await restic.run(
                    .listSnapshotIDs(repo: target.resolved.repoURL, noLock: noLock),
                    for: target.unfiltered,
                    timeout: Self.outcomeListTimeout
                )
            } catch {
                logWarning("BackupEngine: could not list the repository after retention: \(error)")
                return nil
            }
            switch outcome.status {
            case .success:
                return try? Self.snapshotIDs(outcome)
            case .repoLocked:
                continue
            case .successUnverified, .warningIncompleteRead, .fatal, .repoDoesNotExist, .wrongPassword, .other:
                return nil
            }
        }
        return nil
    }

    private static let outcomeListTimeout: TimeInterval = 300

    // MARK: Manual retention: reading one repository

    /// One destination as captured once: the address, secret environment and
    /// binary that are fingerprinted are the ones every command receives.
    /// Resolving any of them again would reopen the gap between the check
    /// and the use.
    private struct RetentionTarget: Sendable {
        let configured: Destination
        let resolved: Destination
        let secretEnv: [String: String]
        let executable: ResticRunner.MaintenanceExecutable

        var fingerprint: String {
            resolved.pruneConfirmationFingerprint(secretEnv: secretEnv, executableIdentity: executable.identity)
        }

        /// For the policy: honours a `RESTIC_HOST` in the destination's
        /// environment, as scheduled retention does. Ignoring it would plan
        /// to remove snapshots the policy never touches here.
        var filtered: ResticInvocation { invocation(ignoresHostFilter: false) }

        /// For everything that must see, or name, all snapshots.
        var unfiltered: ResticInvocation { invocation(ignoresHostFilter: true) }

        var hasHostFilter: Bool {
            resolved.nonSecretEnv["RESTIC_HOST"] != nil || secretEnv["RESTIC_HOST"] != nil
        }

        private func invocation(ignoresHostFilter: Bool) -> ResticInvocation {
            ResticInvocation(
                destination: resolved,
                destinationSecretEnv: secretEnv,
                resticPathOverride: executable.path,
                expectedExecutableIdentity: executable.identity,
                ignoresHostFilter: ignoresHostFilter
            )
        }

        func authorized(_ plan: RetentionRepositoryPlan) -> RetentionAuthorizedDestination {
            RetentionAuthorizedDestination(
                destinationId: configured.id,
                isPrimary: configured.isPrimary,
                repositoryId: plan.repositoryId,
                effectiveDestinationFingerprint: fingerprint,
                keepIDs: plan.keepIDs,
                removeIDs: plan.removeIDs
            )
        }
    }

    private struct RetentionPlannedTarget {
        let plan: RetentionRepositoryPlan
        let display: [RetentionPreview.Group]
    }

    /// Why one repository cannot be planned, as both a refusal and the
    /// reason a mirror is left out for.
    private struct RetentionProblem: Error {
        let exclusion: RetentionPlan.Exclusion.Reason
        let error: RetentionError

        static func behind(_ refusal: MirrorRefusal, mirror: Destination) -> RetentionProblem {
            RetentionProblem(
                exclusion: refusal == .sameRepository ? .sameRepository : .behindPrimary,
                error: .refused(destinationId: mirror.id, reason: refusal.message(mirrorLabel: mirror.label))
            )
        }

        var message: String {
            switch error {
            case .refused(_, let reason): return reason
            case .query(let queryError):
                // The set id only reaches the failure's `details`.
                return CLIFailure.classifyRepositoryQuery(queryError, setId: UUID()).message
            default: return "The repository could not be read."
            }
        }
    }

    private struct RetentionLaunchRefusal: Error {
        let message: String
    }

    private struct RetentionSettlement: Sendable {
        let outcome: RetentionOutcome
        let removed: Int?
        let message: String?
    }

    /// What the callbacks of one deletion saw, for the report.
    private final class RetentionObservation: @unchecked Sendable {
        struct Value: Sendable {
            var planChanged = false
            var reachedLaunch = false
            var launchFailed = false
            var settled: RetentionSettlement?
        }

        private let lock = NSLock()
        private var stored = Value()

        var value: Value {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func update(_ change: (inout Value) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            change(&stored)
        }
    }

    private static func retentionScope(_ set: BackupSet) throws -> (policy: RetentionPolicy, primary: Destination) {
        guard let policy = set.retention, !policy.isEmpty else { throw RetentionError.noRetentionPolicy }
        guard let primary = set.destinations.first(where: { $0.isPrimary }) else { throw RetentionError.noPrimary }
        return (policy, primary)
    }

    private func acquireRetentionLock(setId: UUID) throws -> FileLock {
        let (lock, acquisition) = acquireSetLock(setId: setId)
        switch acquisition {
        case .acquired: return lock
        case .busy: throw RetentionError.busy
        case .failed(let failure): throw RetentionError.lockUnusable("\(failure)")
        }
    }

    /// The machine-wide destructive gate, with no unresolved audit evidence
    /// behind it. Held across the whole request, so no other destructive
    /// helper on this machine works between two destinations.
    private func acquireRetentionGate() throws -> FileLock {
        let gate = FileLock(path: paths.destructiveAuditLockFile, trustedRoot: paths.root)
        switch gate.acquire() {
        case .acquired: break
        case .busy: throw RetentionError.busy
        case .failed(let failure): throw RetentionError.lockUnusable("\(failure)")
        }
        let unresolved: [RunAuditFailure]
        do {
            unresolved = try runStore.unresolvedAuditFailures(callerHoldsDestructiveAuditGate: true)
        } catch {
            gate.release()
            throw RetentionError.historyUnusable("could not verify destructive audit history: \(error)")
        }
        if let first = unresolved.first {
            gate.release()
            throw RetentionError.auditBlocked(
                reason: "run \(first.runId) has unresolved \(first.reason.rawValue) audit evidence", runId: first.runId
            )
        }
        return gate
    }

    private func retentionTarget(
        _ destination: Destination,
        executable: ResticRunner.MaintenanceExecutable
    ) async throws -> RetentionTarget {
        try await readOnlySecretPreflight(destination)
        let secretEnv: [String: String]
        do {
            secretEnv = try await restic.maintenanceSecretEnvironment(for: destination)
        } catch {
            throw readOnlyQueryError(error, destination: destination)
        }
        return RetentionTarget(
            configured: destination,
            resolved: destination.pruneInvocationDestination(),
            secretEnv: secretEnv,
            executable: executable
        )
    }

    /// The policy's selection in one repository, proven to cover all of it.
    private func plannedTarget(
        _ target: RetentionTarget,
        policy: RetentionPolicy
    ) async throws -> RetentionPlannedTarget {
        let repo = target.resolved.repoURL
        let destinationId = target.configured.id
        try await readOnlyProbe(
            target.resolved,
            destinationSecretEnv: target.secretEnv,
            resticPathOverride: target.executable.path,
            expectedExecutableIdentity: target.executable.identity
        )
        let command = ResticCommand.forget(repo: repo, policy: policy, dryRun: true, ignoresCache: true)
        guard Self.isRetentionPreview(command) else { throw RepositoryQueryError.notAPreview }
        let dryRun = try await readOnlyQuery(command, invocation: target.filtered)
        let stdout = Self.unstructuredStdout(dryRun).joined(separator: "\n")
        let groups: [RetentionPlanGroup]
        let display: [RetentionPreview.Group]
        do {
            groups = try RetentionPlanGroup.decodeAll(stdout: stdout)
            display = groups.isEmpty ? [] : Self.previewGroups(try parseForget(Data(stdout.utf8)))
        } catch {
            throw RepositoryQueryError.unreadableOutput(
                destinationId: destinationId, reason: "could not read restic's retention plan: \(error)"
            )
        }
        // After the dry run, so that a snapshot arriving in between makes
        // the two differ, which refuses.
        let (repositoryId, listedIDs) = try await repositoryIdentityAndIDs(target)
        switch RetentionRepositoryPlan.make(repositoryId: repositoryId, groups: groups, listedIDs: listedIDs) {
        case .success(let plan):
            return RetentionPlannedTarget(plan: plan, display: display)
        case .failure(let problem):
            throw Self.retentionProblem(problem, target: target)
        }
    }

    private func repositoryIdentityAndIDs(_ target: RetentionTarget) async throws -> (id: String, ids: Set<String>) {
        let repo = target.resolved.repoURL
        let identity = try await readOnlyQuery(
            .catConfig(repo: repo), invocation: target.unfiltered, timeout: Reachability.probeTimeout
        )
        let listed = try await readOnlyQuery(.listSnapshotIDs(repo: repo), invocation: target.unfiltered)
        do {
            return (try Self.repositoryId(identity), try Self.snapshotIDs(listed))
        } catch let error as UnreadableRepositoryError {
            throw RepositoryQueryError.unreadableOutput(destinationId: target.configured.id, reason: error.reason)
        }
    }

    private static func retentionProblem(
        _ problem: RetentionRepositoryPlan.Problem,
        target: RetentionTarget
    ) -> RetentionProblem {
        let label = target.configured.label
        var exclusion = RetentionPlan.Exclusion.Reason.unreadable
        let reason: String
        switch problem {
        case .notCovered(let count, let total):
            reason = "The policy preview for \"\(label)\" left out \(count) of the repository's \(total) snapshots. "
                + (target.hasHostFilter
                    ? "RESTIC_HOST is set in this destination's environment and hides other machines' snapshots; "
                        + "retention by hand works only without it."
                    : "restic may not be able to read them, or another machine may have just added them. "
                        + "Try again; if this repeats, check that repository.")
        case .vanished:
            reason = "The snapshots of \"\(label)\" changed while they were being read. Try again."
        case .ambiguous:
            reason = "The policy preview for \"\(label)\" names a snapshot twice, so it cannot be used."
        case .groupKeepsNothing:
            reason = "The policy would keep nothing from one machine's or folder's snapshots in \"\(label)\"."
        case .tooManyRemovals(let count):
            exclusion = .tooManyRemovals
            reason = "\"\(label)\" would lose \(count) snapshots, more than the "
                + "\(ResticCommand.maximumSnapshotIDs) one request may remove. "
                + "A backup run of this set applies the policy without that limit."
        }
        return RetentionProblem(
            exclusion: exclusion, error: .refused(destinationId: target.configured.id, reason: reason)
        )
    }

    /// Any error from reading one repository, as a ``RetentionProblem``.
    private static func retentionProblem(_ error: any Error, destination: Destination) -> RetentionProblem {
        if let problem = error as? RetentionProblem { return problem }
        let queryError = error as? RepositoryQueryError
            ?? .unreadableOutput(destinationId: destination.id, reason: "\(error)")
        let exclusion: RetentionPlan.Exclusion.Reason
        switch queryError {
        case .offline:
            exclusion = .offline
        case .secretUnavailable, .attention(.secretNotConfigured, _, _), .attention(.secretStoreUnusable, _, _):
            exclusion = .secretUnavailable
        case .attention(.cloudRepositoryNotHydrated, _, _), .busy, .lockUnusable, .noRetentionPolicy, .probeFailed,
             .resticDidNotRun, .resticFailed, .unreadableOutput, .notAPreview:
            exclusion = .unreadable
        }
        return RetentionProblem(exclusion: exclusion, error: .query(queryError))
    }

    private static func staleReason(_ mismatch: RetentionPlanMismatch, destination: Destination) -> String {
        switch mismatch {
        case .differentRepository:
            return "\"\(destination.label)\" is now a different repository"
        case .snapshotsChanged:
            return "the snapshots in \"\(destination.label)\" changed after the plan was made"
        case .selectionChanged:
            return "the policy would now choose other snapshots in \"\(destination.label)\""
        }
    }

    private static func idleEntry(
        _ authorized: RetentionAuthorizedDestination, _ outcome: RetentionOutcome
    ) -> RetentionApplyReport.Entry {
        RetentionApplyReport.Entry(
            destinationId: authorized.destinationId, isPrimary: authorized.isPrimary, outcome: outcome,
            plannedRemoveCount: authorized.removeIDs.count, removedCount: 0, runId: nil, failure: nil, message: nil
        )
    }

    // MARK: - Reclaim space

    /// Reclaims unreferenced repository data without changing snapshot
    /// retention. Unlike manual retention, this is valid for a set with no
    /// retention policy: `rewrite --forget` can leave unused packs behind
    /// even when the set intentionally keeps every remaining snapshot.
    ///
    /// A secondary is still protected by the same invariant as retention
    /// pruning: it is never pruned, or previewed, unless listings of both
    /// repositories taken under the set lock show it caught up
    /// (``mirrorSkip``, #111). So reclaiming a mirror also needs the
    /// *primary's* secrets and a reachable primary; without them the answer
    /// is a refusal naming the primary. The dry run and the apply each take
    /// the evidence themselves. It never travels from one to the other, so
    /// the preview token does not carry it. Reclaim removes only data that no
    /// snapshot in that repository references, so if this check were ever
    /// wrong the mirror would still keep every snapshot it holds.
    public func runPruneRepository(
        set: BackupSet,
        destination: Destination,
        destinationSecretEnv: [String: String]? = nil,
        authorization: MaintenancePruneAuthorization? = nil,
        resticExecutablePath: String? = nil,
        resticExecutableIdentity: String? = nil,
        dryRun: Bool = false
    ) async -> PruneRepositoryResult {
        // The role comes from the set, never from the caller's copy of the
        // destination: a wrong `isPrimary` there would skip the mirror check.
        guard let isMirror = set.destinations.first(where: { $0.id == destination.id }).map({ !$0.isPrimary }) else {
            logWarning("BackupEngine: destination \(destination.id) is not in backup set \(set.id) — cannot prune")
            return .failed(.didNotRun)
        }
        let primary = set.destinations.first(where: { $0.isPrimary })
        // Remote maintenance reads only the password and spawns with no
        // environment, and a caller-supplied environment replaces the stored
        // one — so neither may be refused over the stored secret env. A
        // mirror is also listed by the local restic, which does use it.
        let readsStoredEnvironment = destinationSecretEnv == nil
            && (isMirror || destination.remoteMaintenance?.enabled != true)
        switch await secretStoreRefusal(for: [destination], readingEnvironment: readsStoredEnvironment) {
        case .none:
            break
        case .some(let refusal):
            if let attention = DestinationAttention(refusal.error) {
                return .skipped(.secretRefused(attention, refusal.error.description))
            }
            return .skipped(.secretUnavailable)
        }
        if isMirror, let primary, let refusal = await secretStoreRefusal(for: [primary]) {
            // Before the lock, like the target's own, so it leaves no trace.
            guard let attention = DestinationAttention(refusal.error) else {
                return .skipped(.mirrorUnverified(.secretUnavailable(
                    destinationId: primary.id, message: refusal.error.description
                )))
            }
            return .skipped(.mirrorUnverified(.attention(
                attention,
                destinationId: primary.id,
                message: Self.secretRefusalReason(
                    attention: attention, destination: primary, error: refusal.error
                )
            )))
        }
        let executablePath = authorization?.resticExecutablePath ?? resticExecutablePath
        let executableIdentity = authorization?.resticExecutableIdentity ?? resticExecutableIdentity

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            // A preview is an unrecorded read-only query, even when it is
            // refused because another set operation holds the lock. Recording
            // that refusal as a prune would replace the last real cleanup in
            // status/history despite no restic prune having run.
            if !dryRun {
                recordSkipped(kind: .prune, setId: set.id, destId: destination.id, trigger: .manual)
            }
            return .skipped(.busy)
        case .failed(let failure):
            // A dry run stays unrecorded for the reason above, but the
            // refusal itself is a fault rather than contention, so it is
            // reported as one either way.
            if !dryRun {
                recordLockFailure(
                    kind: .prune, setId: set.id, destId: destination.id, trigger: .manual, failure: failure
                )
            } else {
                logWarning("BackupEngine: cannot acquire the set lock: \(failure)")
            }
            return .failed(.infrastructure("backup-set lock unusable — \(failure)"))
        }
        defer { lock.release() }
        defer { try? stateStore.clearCurrentRun(setId: set.id) }

        // Read only while the set lock is held: a backup on this machine can
        // advance the primary and leave a mirror behind.
        // `nil` for a primary, which is compared with nothing.
        func provenMirror() async -> MirrorVerdict? {
            guard isMirror else { return nil }
            return await mirrorVerdict(
                mirror: destination,
                primary: primary,
                mirrorSecretEnv: destinationSecretEnv,
                executablePath: executablePath,
                executableIdentity: executableIdentity
            )
        }

        let consumePreviewToken: (@Sendable () throws -> Void)?
        let restorePreviewToken: (@Sendable () -> Void)?
        if let authorization {
            let previewTokens = previewTokens
            let token = authorization.token
            let machineId = authorization.machineId
            let effectiveDestinationFingerprint = authorization.effectiveDestinationFingerprint
            let setId = set.id
            let destinationId = destination.id
            consumePreviewToken = {
                try previewTokens.consumeMaintenancePrune(
                    token,
                    machineId: machineId,
                    setId: setId,
                    destinationId: destinationId,
                    effectiveDestinationFingerprint: effectiveDestinationFingerprint
                )
            }
            restorePreviewToken = {
                // A restore failure intentionally leaves the token consumed:
                // retrying a destructive action is never safer than asking
                // for a fresh preview when capability storage is unavailable.
                try? previewTokens.restoreMaintenancePrune(
                    token,
                    machineId: machineId,
                    setId: setId,
                    destinationId: destinationId,
                    effectiveDestinationFingerprint: effectiveDestinationFingerprint
                )
            }
        } else {
            consumePreviewToken = nil
            restorePreviewToken = nil
        }

        if destination.remoteMaintenance?.enabled == true {
            guard let operands = destination.remoteMaintenanceOperands() else {
                return .failed(.didNotRun)
            }
            // The evidence comes from this machine's restic over the
            // destination's own URL, the one `copy` uses. Only the prune
            // itself runs on the remote host, and only once the repository
            // there is shown to be the one that was compared.
            let verdict = await provenMirror()
            if case .refused(let skip) = verdict {
                return .skipped(skip)
            }
            let remote = RemoteResticCommand(
                sshTarget: operands.sshTarget,
                resticPath: operands.resticPath,
                repoPath: operands.repoPath,
                dryRun: dryRun
            )
            do {
                _ = try await restic.verifyRemoteMaintenance(.version(sshTarget: operands.sshTarget, resticPath: operands.resticPath))
            } catch {
                return .failed(.didNotRun)
            }
            if case .caughtUp(let compared) = verdict,
               let skip = await remoteRepositorySkip(
                   mirror: destination, operands: operands, compared: compared
               ) {
                return .skipped(skip)
            }
            if dryRun {
                do {
                    let outcome = try await restic.runRemoteMaintenance(remote, destination: destination)
                    return outcome.status == .success ? .completed(.success) : .failed(.restic(outcome.status))
                } catch {
                    // The password read inside runRemoteMaintenance is after
                    // the pre-flight (#152): same code it would publish.
                    if let secretError = postPreflightSecretError(error) {
                        return .skipped(Self.pruneSkip(secretError.equivalent, message: secretError.message))
                    }
                    return .failed(.didNotRun)
                }
            }

            let pruneResult = await performChild(
                kind: .prune, setId: set.id, destination: destination, trigger: .manual, groupId: nil,
                phase: "remote pruning", command: .prune(repo: destination.repoURL),
                invocation: ResticInvocation(destination: destination), streamProgress: false,
                remoteCommand: remote,
                preflightPhase: authorization == nil ? nil : "validating preview",
                beforeLaunch: consumePreviewToken,
                afterLaunchFailure: restorePreviewToken
            )
            let prune: ChildRun
            switch pruneResult {
            case .completed(let child):
                prune = child
            case .deferred:
                return .skipped(.busy)
            case .infrastructureFailure(let failure):
                if let runId = failure.auditRunId {
                    return .failed(.auditInfrastructure(reason: failure.reason, runId: runId))
                }
                return .failed(.infrastructure(failure.reason))
            }
            if let failure = prune.infrastructureFailure {
                if let runId = failure.auditRunId {
                    return .failed(.auditInfrastructure(reason: failure.reason, runId: runId))
                }
                return .failed(.infrastructure(failure.reason))
            }
            if case .secret(let equivalent, let message) = prune.verdict {
                // Seen after the pre-flight passed (#152): published as the
                // pre-flight would have, never as a restic failure.
                return .skipped(Self.pruneSkip(equivalent, message: message))
            }
            switch prune.nonSecretPreflightFailure {
            case .previewChanged:
                return .skipped(.previewChanged)
            case .previewExpired:
                return .skipped(.previewExpired)
            case .previewUnavailable:
                return .skipped(.previewUnavailable)
            case .storeUnusable(let detail):
                return .failed(.infrastructure("preview-token store unusable — \(detail)"))
            case .secret, .reason, .none:
                break
            }
            guard prune.child.status == .failed else { return .completed(prune.child.status) }
            if let outcome = prune.outcome {
                return .failed(.restic(outcome.status))
            }
            return .failed(.didNotRun)
        }

        let (probe, secretError) = await probeDestination(
            destination,
            destinationSecretEnv: destinationSecretEnv
        )
        record(probe: probe, for: destination)
        if let secretError {
            // The store changed after the pre-flight above (#152).
            return .skipped(Self.pruneSkip(secretError.equivalent, message: secretError.message))
        }
        switch probe {
        case .reachable:
            break
        case .offline(let reason):
            return .failed(.offline(reason))
        case .error(let exitClass):
            return .failed(.restic(exitClass))
        case .needsAttention(let attention, let reason):
            // A cloud-synced repository with online-only files, or — only
            // through a race with a concurrent `secret rm` or `chmod` after
            // the pre-flight above — a secret refusal. The probe's own
            // `attention` is carried through instead of assuming one.
            return .skipped(.secretRefused(attention, reason))
        }

        // After the mirror's own probe, so an unplugged mirror still reads
        // as offline rather than as a missing repository.
        if case .refused(let skip) = await provenMirror() {
            return .skipped(skip)
        }

        if dryRun {
            // A preview is a read-only query. Like the app-direct retention
            // preview, it must not replace the last real prune in history or
            // make the Runs screen claim that pack space was reclaimed.
            switch await execute(
                .prune(repo: destination.repoURL, dryRun: true),
                invocation: ResticInvocation(
                    destination: destination,
                    destinationSecretEnv: destinationSecretEnv,
                    resticPathOverride: executablePath,
                    expectedExecutableIdentity: executableIdentity
                ),
                logWriter: nil,
                reporter: nil
            ) {
            case .ranToCompletion(let outcome):
                switch outcome.status {
                case .success:
                    return .completed(.success)
                case .warningIncompleteRead:
                    return .completed(.warning)
                case .successUnverified:
                    // A preview is its transcript, and the helper mints the
                    // destructive confirmation from any completed dry run.
                    // A cut one must not authorize anything (#150).
                    return .failed(.restic(outcome.status))
                case .fatal, .repoDoesNotExist, .repoLocked, .wrongPassword, .other:
                    // Every failing exit class keeps its own identity in the
                    // typed result; enumerated (no `default`) so a new
                    // `ResticExitClass` case must choose a lane here.
                    return .failed(.restic(outcome.status))
                }
            case .didNotRun(_, .secret(.attention(let attention, _), let message), _):
                // Seen after the pre-flight passed (#152).
                return .skipped(.secretRefused(attention, message))
            case .didNotRun(_, .secret(.secretUnavailable, _), _):
                return .skipped(.secretUnavailable)
            case .didNotRun:
                return .failed(.didNotRun)
            }
        }

        let pruneResult = await performChild(
            kind: .prune,
            setId: set.id,
            destination: destination,
            trigger: .manual,
            groupId: nil,
            phase: "pruning",
            command: .prune(repo: destination.repoURL, dryRun: false),
            invocation: ResticInvocation(
                destination: destination,
                destinationSecretEnv: destinationSecretEnv,
                resticPathOverride: executablePath,
                expectedExecutableIdentity: executableIdentity
            ),
            streamProgress: false,
            preflightPhase: authorization == nil ? nil : "validating preview",
            beforeLaunch: consumePreviewToken,
            afterLaunchFailure: restorePreviewToken
        )
        let prune: ChildRun
        switch pruneResult {
        case .completed(let child):
            prune = child
        case .deferred:
            return .skipped(.busy)
        case .infrastructureFailure(let failure):
            if let runId = failure.auditRunId {
                return .failed(.auditInfrastructure(reason: failure.reason, runId: runId))
            }
            return .failed(.infrastructure(failure.reason))
        }
        if let failure = prune.infrastructureFailure {
            if let runId = failure.auditRunId {
                return .failed(.auditInfrastructure(reason: failure.reason, runId: runId))
            }
            return .failed(.infrastructure(failure.reason))
        }
        if case .secret(let equivalent, let message) = prune.verdict {
            // Seen after the pre-flight passed (#152).
            return .skipped(Self.pruneSkip(equivalent, message: message))
        }
        switch prune.nonSecretPreflightFailure {
        case .previewChanged:
            return .skipped(.previewChanged)
        case .previewExpired:
            return .skipped(.previewExpired)
        case .previewUnavailable:
            return .skipped(.previewUnavailable)
        case .storeUnusable(let detail):
            return .failed(.infrastructure("preview-token store unusable — \(detail)"))
        case .secret, .reason, .none:
            break
        }
        guard prune.child.status == .failed else { return .completed(prune.child.status) }
        if let outcome = prune.outcome {
            return .failed(.restic(outcome.status))
        }
        return .failed(.didNotRun)
    }

    // MARK: - purge preview

    /// Builds a read-only purge plan for one destination.
    ///
    /// The set lock prevents a preview from racing a backup or another
    /// repository operation.  The only restic commands are reachability's
    /// `cat config` where needed, `snapshots --json`, and `rewrite --dry-run`.
    /// In particular, this method cannot reach `rewrite --forget`, `prune`, or
    /// the run-record machinery.
    ///
    /// `executable` is the binary this preview is *attributed to*: both
    /// queries are pinned to it, so a transcript can only be produced by the
    /// program the resulting token will name.  Deliberately not resolved
    /// here — one preview pass over several destinations must be one binary,
    /// which only the caller above can guarantee, so
    /// ``previewPurgeSession(set:destinations:)`` is the entry point and
    /// this is internal (#118).
    func previewPurge(
        set: BackupSet,
        destination: Destination,
        executable: ResticRunner.MaintenanceExecutable
    ) async -> PurgePlanResult {
        let emptyPlan = PurgePlan(
            destinationId: destination.id,
            snapshots: [],
            sourcePaths: sourcePaths(for: set),
            hostnames: hostnames(for: set),
            patterns: set.purgeExcludes
        )

        guard !set.purgeExcludes.isEmpty else {
            return PurgePlanResult(
                plan: emptyPlan,
                status: .empty,
                message: "nothing to purge: purgeExcludes is empty"
            )
        }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            return PurgePlanResult(plan: emptyPlan, status: .busy, message: "another operation is running")
        case .failed(let failure):
            logWarning("BackupEngine: cannot acquire the set lock: \(failure)")
            return PurgePlanResult(
                plan: emptyPlan,
                status: .infrastructureFailure,
                message: "backup-set lock unusable — \(failure)"
            )
        }
        defer { lock.release() }

        switch await secretStoreRefusal(for: [destination]) {
        case .none:
            break
        case .some(let refusal):
            // Not `.failed`, which publishes `restic_failed`: restic never
            // ran, and the refusal's own message names the repair (#96).
            switch DestinationAttention(refusal.error) {
            case .secretNotConfigured:
                return PurgePlanResult(
                    plan: emptyPlan, status: .secretNotConfigured, message: refusal.error.description
                )
            case .secretStoreUnusable:
                return PurgePlanResult(
                    plan: emptyPlan, status: .secretStoreUnusable, message: refusal.error.description
                )
            case .cloudRepositoryNotHydrated:
                // Not produced from a `SecretStoreError`; listed so this
                // switch stays exhaustive over every attention.
                return PurgePlanResult(
                    plan: emptyPlan, status: .cloudRepositoryNotHydrated, message: refusal.error.description
                )
            case nil:
                // Transient: `secret_unavailable`, the same status a later
                // read in this preview publishes (#152) — not `.failed`.
                return PurgePlanResult(
                    plan: emptyPlan, status: .secretUnavailable, message: refusal.error.description
                )
            }
        }

        let (probe, secretError) = await probeDestination(
            destination,
            expectedExecutableIdentity: executable.identity
        )
        if let secretError {
            // The store changed after the pre-flight above (#152).
            return Self.purgePlanResult(for: secretError, plan: emptyPlan)
        }
        switch probe {
        case .reachable:
            break
        case .offline(let reason):
            return PurgePlanResult(
                plan: emptyPlan,
                status: .offline,
                message: reason
            )
        case .error(let exitClass):
            return PurgePlanResult(
                plan: emptyPlan,
                status: .failed,
                message: exitClass.userFacingMessage
            )
        case .needsAttention(let attention, let reason):
            // Reachable only through a race with a concurrent `secret rm`
            // or `chmod`, which is why the probe's own answer decides the
            // status rather than this site assuming one.
            switch attention {
            case .secretNotConfigured:
                return PurgePlanResult(plan: emptyPlan, status: .secretNotConfigured, message: reason)
            case .secretStoreUnusable:
                return PurgePlanResult(plan: emptyPlan, status: .secretStoreUnusable, message: reason)
            case .cloudRepositoryNotHydrated:
                return PurgePlanResult(plan: emptyPlan, status: .cloudRepositoryNotHydrated, message: reason)
            }
        }

        let snapshotsOutcome: ResticOutcome
        do {
            snapshotsOutcome = try await restic.run(
                .snapshots(repo: destination.repoURL),
                for: ResticInvocation(
                    destination: destination,
                    expectedExecutableIdentity: executable.identity
                )
            )
        } catch {
            // A secret or hydration problem seen after the pre-flight (#152)
            // gets the pre-flight's status, not `.failed`, which publishes
            // `restic_failed` for a restic that never ran.
            if let secretError = postPreflightSecretError(error) {
                return Self.purgePlanResult(for: secretError, plan: emptyPlan)
            }
            return PurgePlanResult(plan: emptyPlan, status: .failed, message: "could not list snapshots: \(error)")
        }
        guard snapshotsOutcome.status == .success else {
            return PurgePlanResult(
                plan: emptyPlan,
                status: .failed,
                message: snapshotsOutcome.status.userFacingMessage
            )
        }

        let snapshots: [Snapshot]
        do {
            snapshots = try parseSnapshots(Data(snapshotsOutcome.rawOutput.utf8))
        } catch {
            return PurgePlanResult(plan: emptyPlan, status: .failed, message: "could not parse snapshots: \(error)")
        }
        let incomplete = Self.incompleteSnapshotIDs(snapshots)
        guard incomplete.isEmpty else {
            return PurgePlanResult(
                plan: emptyPlan,
                status: .failed,
                message: "repository reported \(incomplete.count) snapshot id(s) that are not "
                    + "complete restic hashes; refusing to plan a rewrite over them"
            )
        }

        let plan = PurgePlan(
            destinationId: destination.id,
            snapshots: snapshots,
            sourcePaths: sourcePaths(for: set),
            hostnames: hostnames(for: set),
            patterns: set.purgeExcludes
        )
        guard !plan.matched.isEmpty else {
            return PurgePlanResult(
                plan: plan,
                status: .ready,
                message: "no snapshots are attributed to this backup set"
            )
        }

        let rewriteOutcome: ResticOutcome
        do {
            rewriteOutcome = try await restic.run(
                .rewrite(
                    repo: destination.repoURL,
                    snapshotIDs: plan.matched.map(\.id),
                    excludes: plan.patterns,
                    dryRun: true
                ),
                for: ResticInvocation(
                    destination: destination,
                    expectedExecutableIdentity: executable.identity
                )
            )
        } catch {
            // A secret or hydration problem seen after the pre-flight (#152)
            // gets the pre-flight's status, not `.failed`, which publishes
            // `restic_failed` for a restic that never ran.
            if let secretError = postPreflightSecretError(error) {
                return Self.purgePlanResult(for: secretError, plan: plan)
            }
            return PurgePlanResult(plan: plan, status: .failed, message: "could not preview rewrite: \(error)")
        }
        guard rewriteOutcome.status == .success else {
            return PurgePlanResult(
                plan: plan,
                status: .failed,
                message: rewriteOutcome.status.userFacingMessage
            )
        }

        let rewrite = parseRewrite(rewriteOutcome.rawOutput)
        let changed = plan.matched.filter { rewrite.changedShortIDs.contains($0.shortId) }
        return PurgePlanResult(plan: plan, changed: changed, rewrite: rewrite, status: .ready)
    }

    /// Previews a purge across `destinations` and mints the capability for
    /// what it found — the only public way to obtain a purge token.
    ///
    /// The restic executable is resolved **once, before the first query**,
    /// and that one identity pins every preview command and binds the token.
    /// #109 bound the token to the executable observed *after* the previews
    /// had run, which left a real gap: a binary replaced between the last
    /// dry-run and issuance produced a transcript from one program and a
    /// capability naming another.  Multi-destination made that window wide
    /// rather than theoretical, because issuance waited for every
    /// destination's network round trips (#118).
    ///
    /// A destination that does not finish its preview ends the pass with no
    /// token: a capability must never describe a plan the operator could not
    /// be shown in full.  The caller still sees the partial results and
    /// reports the failure from them.
    public func previewPurgeSession(
        set: BackupSet,
        destinations: [Destination]
    ) async throws -> PurgePreviewSession {
        // Preserve the no-op contract without making restic itself a
        // prerequisite. There is no query to attribute and no destructive
        // capability to mint when the policy is empty.
        guard !set.purgeExcludes.isEmpty else {
            return PurgePreviewSession(
                previews: destinations.map { destination in
                    let plan = PurgePlan(
                        destinationId: destination.id,
                        snapshots: [],
                        sourcePaths: sourcePaths(for: set),
                        hostnames: hostnames(for: set),
                        patterns: []
                    )
                    return PurgePreviewSession.DestinationPreview(
                        destination: destination,
                        result: PurgePlanResult(
                            plan: plan,
                            status: .empty,
                            message: "nothing to purge: purgeExcludes is empty"
                        )
                    )
                },
                token: nil
            )
        }
        // Before any query, so there is no window in which a preview could
        // have been produced by a binary this pass never identified.
        guard let executable = restic.maintenanceExecutable() else {
            throw PurgeApplyError.resticUnavailable
        }
        var previews: [PurgePreviewSession.DestinationPreview] = []
        for destination in destinations {
            let result = await previewPurge(set: set, destination: destination, executable: executable)
            previews.append(PurgePreviewSession.DestinationPreview(destination: destination, result: result))
            switch result.status {
            case .empty, .ready:
                continue
            case .busy, .offline, .infrastructureFailure, .failed,
                 .secretNotConfigured, .secretStoreUnusable, .cloudRepositoryNotHydrated, .secretUnavailable:
                return PurgePreviewSession(previews: previews, token: nil)
            }
        }
        return PurgePreviewSession(
            previews: previews,
            token: try issuePurgeToken(
                set: set,
                destinations: previews.map(\.destination),
                plans: previews.map(\.result.plan),
                executable: executable
            )
        )
    }

    /// Stores the approved result of one or more successful purge previews.
    /// An empty plan gets no capability: there is nothing destructive to do.
    ///
    /// `executable` is passed in rather than resolved, so this cannot bind a
    /// capability to a binary that did not produce `plans`.  Internal for the
    /// same reason ``previewPurge`` is: the pairing is the guarantee.
    func issuePurgeToken(
        set: BackupSet,
        destinations: [Destination],
        plans: [PurgePlan],
        executable: ResticRunner.MaintenanceExecutable
    ) throws -> PreviewToken? {
        guard !set.purgeExcludes.isEmpty, destinations.count == plans.count else { return nil }
        guard Set(plans.map(\.destinationId)).count == plans.count else { return nil }
        let plansByDestination = Dictionary(uniqueKeysWithValues: plans.map { ($0.destinationId, $0) })
        guard destinations.allSatisfy({ plansByDestination[$0.id]?.patterns == set.purgeExcludes }) else {
            return nil
        }
        let tokenDestinations = destinations.compactMap { destination -> PreviewTokenDestination? in
            guard let plan = plansByDestination[destination.id] else { return nil }
            return PreviewTokenDestination(
                destinationId: destination.id,
                snapshotIDs: plan.matched.map(\.id)
            )
        }
        guard tokenDestinations.contains(where: { !$0.snapshotIDs.isEmpty }) else { return nil }
        // Wrapped exactly as `runPurgeLocked` wraps its own token reads. A
        // bare `PreviewTokenError` means nothing to `classifyPurgeOperation`,
        // so an unusable confirmation store reached the operator as
        // `internal_error` — losing the specific "check the permissions on
        // the data directory" advice #117 added, on the one path where the
        // store is being *written* and is therefore likeliest to be broken.
        do {
            return try previewTokens.issue(
                machineId: machineId,
                setId: set.id,
                destinations: tokenDestinations,
                config: config,
                patterns: set.purgeExcludes,
                executableIdentity: executable.identity
            )
        } catch let error as PreviewTokenError {
            throw PurgeApplyError.token(error)
        }
    }

    /// Lets the helper choose exactly the destinations an opaque token bound.
    /// It does not consume the token; `runPurge` rechecks and consumes it
    /// under the set lock immediately before the first destructive command.
    public func purgeTokenDestinationIDs(_ token: String) throws -> [UUID] {
        do {
            return try previewTokens.token(token).destinations.map(\.destinationId)
        } catch let error as PreviewTokenError {
            throw PurgeApplyError.token(error)
        } catch {
            throw PurgeApplyError.unavailable
        }
    }

    /// Applies a previously reviewed purge preview.  The token is validated
    /// against this machine, resolved config, selected destinations, patterns
    /// and fresh repository snapshot attribution before it is consumed.
    public func runPurge(
        set: BackupSet,
        destinations: [Destination],
        token: String
    ) async throws -> PurgeRunResult {
        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            throw PurgeApplyError.busy
        case .failed(let failure):
            // Not `.busy`: the caller retries a busy purge, and retrying a
            // broken lock directory forever is the silent-stop failure this
            // whole change is about.
            throw PurgeApplyError.lockUnusable(String(describing: failure))
        }
        defer { lock.release() }
        defer { try? stateStore.clearCurrentRun(setId: set.id) }
        return try await runPurgeLocked(
            set: set,
            destinations: destinations,
            token: token,
            trigger: .manual,
            groupId: nil,
            hiddenSnapshots: .refuse
        )
    }

    /// What a purge does about a repository whose snapshots `RESTIC_HOST`
    /// hides, all of them (#242).
    private enum HiddenSnapshotPolicy {
        /// Someone asked for this repository to be purged, and it can't be.
        case refuse
        /// Record nothing, so the purge stays due, and let the run go on. A
        /// machine that joins a shared mirror has none of its own snapshots
        /// there until the first copy, which refusing would prevent for good.
        /// The copy obeys the same variable, with or without ids
        /// (``MirrorCopySelection``), so it adds nothing next to a hidden,
        /// unpurged snapshot.
        case leavePending
    }

    /// `runSet` owns the set lock already, so automatic purge reaches this
    /// private path after minting an equally constrained local token.
    private func runPurgeLocked(
        set: BackupSet,
        destinations: [Destination],
        token: String,
        trigger: RunTrigger,
        groupId: String?,
        hiddenSnapshots: HiddenSnapshotPolicy
    ) async throws -> PurgeRunResult {
        // Bind the watermark evidence through repository validation, every
        // destructive launch, and the matching durable acknowledgement. The
        // schedule-state lock is process-wide (unlike the per-set lock), so a
        // different set cannot replace the shared document in that window.
        let scheduleStateLease: LockedScheduleState
        do {
            scheduleStateLease = try stateStore.lockScheduleState()
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "schedule state unusable before purge — \(error)",
                operationMayHaveRun: false
            )
        }
        defer { scheduleStateLease.release() }

        let preview: PreviewToken
        do {
            preview = try previewTokens.token(token)
        } catch let error as PreviewTokenError {
            throw PurgeApplyError.token(error)
        } catch {
            throw PurgeApplyError.unavailable
        }

        let requestedIds = Set(destinations.map(\.id))
        let tokenIds = Set(preview.destinations.map(\.destinationId))
        // Resolved once and carried all the way to the launch, so the value
        // that is validated is the value that runs — and *required*, because
        // a nil on both sides used to compare equal while binding nothing.
        guard let executable = restic.maintenanceExecutable() else {
            throw PurgeApplyError.resticUnavailable
        }
        let fingerprint: String
        do {
            // Recomputed here, from the executable this process would
            // actually run: a token issued against a different restic binary
            // must not authorize a rewrite by this one.
            fingerprint = try PreviewTokenStore.purgeFingerprint(
                config,
                executableIdentity: executable.identity
            )
        } catch {
            throw PurgeApplyError.unavailable
        }
        guard preview.machineId == machineId,
              preview.setId == set.id,
              requestedIds == tokenIds,
              preview.configFingerprint == fingerprint,
              Set(preview.patterns).isSubset(of: Set(set.purgeExcludes)) else {
            throw PurgeApplyError.tokenDoesNotMatchCurrentPlan
        }

        // Both manual and scheduled apply narrow the previewed patterns to
        // each destination's still-pending subset, read beneath the held
        // lease. Divergent primary/mirror progress therefore neither repeats
        // completed work nor invalidates work another destination still owes.
        var pendingPatternsByDestination: [UUID: [String]] = [:]
        for destination in destinations {
            let applied = Set(
                scheduleStateLease.state.sets[set.id]?
                    .appliedPurgeExcludes[destination.id] ?? []
            )
            pendingPatternsByDestination[destination.id] = preview.patterns.filter {
                !applied.contains($0)
            }
        }
        let pendingDestinations = destinations.filter {
            !(pendingPatternsByDestination[$0.id] ?? []).isEmpty
        }
        guard !pendingDestinations.isEmpty else {
            throw PurgeApplyError.tokenDoesNotMatchCurrentPlan
        }

        switch await secretStoreRefusal(for: pendingDestinations) {
        case .none:
            break
        case .some(let refusal):
            if let attention = DestinationAttention(refusal.error) {
                throw PurgeApplyError.secretRefused(
                    attention,
                    destinationId: refusal.destination.id,
                    refusal.error.description
                )
            }
            throw PurgeApplyError.unavailable
        }

        // Acquire the machine-wide destructive gate before the final live
        // repository observations, not merely before spending the token.
        // Sets may share a repository; without this boundary another helper
        // could mutate it after validation but before this apply launches.
        // Holding it across the complete multi-destination apply also
        // prevents another destructive helper from entering between children.
        // Contention is retryable and leaves the reviewed token intact.
        do {
            try paths.ensureDirectories()
        } catch {
            throw PurgeApplyError.lockUnusable(String(describing: error))
        }
        let destructiveAuditGate = FileLock(
            path: paths.destructiveAuditLockFile,
            trustedRoot: paths.root
        )
        switch destructiveAuditGate.acquire() {
        case .acquired:
            break
        case .busy:
            throw PurgeApplyError.busy
        case .failed(let failure):
            throw PurgeApplyError.lockUnusable(String(describing: failure))
        }
        defer { destructiveAuditGate.release() }

        // A gate holder that has not launched anything must not make an
        // abandoned record with a recycled PID look active to health scans.
        // Verify immediately after acquisition, before potentially slow
        // repository revalidation queries, and keep the existing
        // performChild check as the final launch-boundary defense.
        do {
            if let unresolved = try runStore.unresolvedAuditFailures(
                callerHoldsDestructiveAuditGate: true
            ).first {
                let reason = "operation_completed_audit_failed — destructive run "
                    + "\(unresolved.runId) has unresolved \(unresolved.reason.rawValue) audit evidence; "
                    + "inspect and reconcile run history before retrying"
                throw PurgeApplyError.auditFailure(
                    reason: reason,
                    operationMayHaveRun: false,
                    runId: unresolved.runId
                )
            }
        } catch let error as PurgeApplyError {
            throw error
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "run history unusable — could not verify destructive audit history: \(error)",
                operationMayHaveRun: false
            )
        }

        // Re-read each repository before history can satisfy a missing
        // watermark. The plan binds the current snapshot attribution to the
        // token; its restic config id binds any recovered terminal evidence
        // to the repository that was actually rewritten.
        var plans: [(
            destination: Destination,
            plan: PurgePlan,
            repositoryId: String,
            destinationSecretEnv: [String: String]
        )] = []
        var hiddenDestinations: Set<UUID> = []
        for destination in pendingDestinations.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let destinationSecretEnv: [String: String]
            do {
                destinationSecretEnv = try await restic.maintenanceSecretEnvironment(for: destination)
            } catch {
                // The maintenance environment read is the post-pre-flight
                // read #152 is about: a refusal here keeps its code.
                throw purgeApplyError(for: error)
            }
            let current = try await currentPurgePlan(
                set: set,
                destination: destination,
                patterns: pendingPatternsByDestination[destination.id] ?? [],
                destinationSecretEnv: destinationSecretEnv,
                executable: executable
            )
            guard let tokenDestination = preview.destinations.first(where: {
                $0.destinationId == destination.id
            }), tokenDestination.snapshotIDs.sorted() == current.plan.matched.map(\.id).sorted() else {
                throw PurgeApplyError.tokenDoesNotMatchCurrentPlan
            }
            guard !current.plan.matched.isEmpty || current.plan.unattributed.isEmpty else {
                // A token may legitimately bind an empty match for one
                // destination when another destination has work. If the
                // repository is not actually empty, however, attribution
                // declined every snapshot and no rewrite could ever apply
                // the reviewed patterns. Refuse during the all-destination
                // read-only planning pass, before consuming the token or
                // launching any earlier destination.
                throw PurgeApplyError.infrastructureFailure(
                    reason: "purge attribution declined all \(current.plan.unattributed.count) "
                        + "repository snapshots for \"\(destination.label)\"",
                    operationMayHaveRun: false
                )
            }
            if current.plan.matched.isEmpty {
                // restic listed nothing. `RESTIC_HOST` can hide every
                // snapshot, so read the repository again without it, and
                // against its snapshot files. This comes after the plan's
                // listing, so an empty answer covers it.
                let evidence = try await unfilteredPurgeEvidence(
                    destination: destination,
                    destinationSecretEnv: destinationSecretEnv,
                    executable: executable
                )
                guard evidence.repositoryId == current.repositoryId else {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository changed during purge validation",
                        operationMayHaveRun: false
                    )
                }
                if !evidence.snapshots.isEmpty {
                    let hidden = PurgeApplyError.snapshotsHidden(
                        destinationId: destination.id, label: destination.label, count: evidence.snapshots.count
                    )
                    switch hiddenSnapshots {
                    case .refuse:
                        throw hidden
                    case .leavePending:
                        logWarning(
                            "BackupEngine: \"\(destination.label)\" holds \(evidence.snapshots.count) snapshot(s), "
                                + "but RESTIC_HOST in its environment hides them from the purge, which stays due there"
                        )
                        hiddenDestinations.insert(destination.id)
                    }
                }
            }
            let repositorySnapshotIDs = (current.plan.matched + current.plan.unattributed).map(\.id)
            guard Self.hasUnambiguousRewriteTranscriptIDs(repositorySnapshotIDs) else {
                // `restic rewrite` reports old snapshot ids through an
                // eight-character human transcript. The terminal mapping also
                // carries unchanged unattributed ids, so a collision anywhere
                // in the complete launch generation would make the output
                // ambiguous only after destructive work. Refuse while every
                // destination is still in the read-only planning pass, before
                // the capability is consumed or any rewrite launches.
                throw PurgeApplyError.infrastructureFailure(
                    reason: "purge repository generation has ambiguous restic transcript prefixes",
                    operationMayHaveRun: false
                )
            }
            plans.append((destination, current.plan, current.repositoryId, destinationSecretEnv))
        }

        // A crash between the durable `rewrite --forget` metadata and the
        // schedule watermark rename loses only the watermark. That is
        // recoverable by construction: the next run finds the pattern still
        // pending, re-runs the rewrite, restic reports a no-op, and the
        // watermark is re-established (see `pendingPurgePatterns`, and the
        // `rewrite` summary contract in docs/restic-cli.md). Reconstructing
        // the watermark by *inferring* it from historical run records instead
        // was strictly more dangerous — it derives authority rather than
        // observing it — for the sole benefit of skipping one idempotent
        // restic invocation.

        do {
            _ = try previewTokens.consume(token)
        } catch let error as PreviewTokenError {
            throw PurgeApplyError.token(error)
        } catch {
            throw PurgeApplyError.unavailable
        }

        let restorePurgeToken: @Sendable () -> Void = { [previewTokens, preview] in
            // A failed restore intentionally leaves the token consumed. A
            // destructive retry is safe only when the store can prove it
            // restored this exact capability.
            try? previewTokens.restore(token, matching: preview)
        }

        var children: [SetRunChild] = []
        var snapshotIDsByDestination: [UUID: [String]] = [:]
        var resolvedGroupId = groupId
        var isFirstPurgeChild = true
        for (destination, plan, repositoryId, destinationSecretEnv) in plans {
            guard !plan.matched.isEmpty else {
                // The planning pass already refused a non-empty repository
                // whose snapshots were all declined, and singled out one
                // whose snapshots restic did not list. Any other is proven
                // empty and has nothing to rewrite.
                if !hiddenDestinations.contains(destination.id) {
                    try markPurgePatternsApplied(
                        setId: set.id,
                        destinationId: destination.id,
                        patterns: plan.patterns,
                        operationMayHaveRun: !children.isEmpty,
                        scheduleStateLease: scheduleStateLease
                    )
                }
                snapshotIDsByDestination[destination.id] = []
                continue
            }
            let restoreAfterLaunchFailure = isFirstPurgeChild ? restorePurgeToken : nil
            let purgeResult = await purgeChild(
                destination: destination,
                snapshotIDs: plan.matched.map(\.id),
                repositorySnapshotIDs: Set((plan.matched + plan.unattributed).map(\.id)),
                patterns: plan.patterns,
                repositoryId: repositoryId,
                destinationSecretEnv: destinationSecretEnv,
                setId: set.id,
                trigger: trigger,
                groupId: resolvedGroupId,
                executable: executable,
                callerHoldsDestructiveAuditGate: true,
                afterLaunchFailure: restoreAfterLaunchFailure
            )
            let wasFirstPurgeChild = isFirstPurgeChild
            isFirstPurgeChild = false
            let purge: ChildRun
            switch purgeResult {
            case .completed(let child):
                purge = child
            case .deferred(let reason):
                if children.isEmpty {
                    restorePurgeToken()
                    throw PurgeApplyError.busy
                }
                throw PurgeApplyError.infrastructureFailure(
                    reason: reason,
                    operationMayHaveRun: true
                )
            case .infrastructureFailure(let failure):
                if wasFirstPurgeChild { restorePurgeToken() }
                if let runId = failure.auditRunId {
                    throw PurgeApplyError.auditFailure(
                        reason: failure.reason,
                        operationMayHaveRun: !children.isEmpty,
                        runId: runId
                    )
                }
                throw PurgeApplyError.infrastructureFailure(
                    reason: failure.reason,
                    operationMayHaveRun: !children.isEmpty
                )
            }
            if wasFirstPurgeChild,
               purge.outcome == nil,
               purge.infrastructureFailureReason == nil {
                // Secret/executable preflight and Process.run launch
                // failures are all before a child can mutate the repository.
                // The latter also invokes `afterLaunchFailure`; restoring
                // twice is harmless because the second exact-match attempt
                // fails closed once `usedAt` is already nil.
                restorePurgeToken()
                // A secret problem seen after the pre-flight is refused the
                // way the pre-flight refuses it (#152).
                if case .secret(let equivalent, let message) = purge.verdict {
                    switch equivalent {
                    case .attention(let attention, let destinationId):
                        throw PurgeApplyError.secretRefused(attention, destinationId: destinationId, message)
                    case .secretUnavailable:
                        throw PurgeApplyError.unavailable
                    }
                }
                throw PurgeApplyError.infrastructureFailure(
                    reason: purge.nonSecretPreflightFailure?.message
                        ?? "the first purge process could not be launched",
                    operationMayHaveRun: false
                )
            }
            children.append(purge.child)
            // A later destination whose restic never ran because its secret
            // changed after the pre-flight (#152). Earlier destinations may
            // already be rewritten, so the refusal says so; a fresh preview
            // is needed either way, since the token is spent.
            if purge.outcome == nil, case .secret(let equivalent, let message) = purge.verdict {
                let earlier = "Earlier destinations in this purge were already rewritten; "
                    + "preview again after fixing this one."
                switch equivalent {
                case .attention(let attention, let destinationId):
                    throw PurgeApplyError.secretRefused(attention, destinationId: destinationId, "\(message) \(earlier)")
                case .secretUnavailable:
                    throw PurgeApplyError.infrastructureFailure(reason: "\(message) \(earlier)", operationMayHaveRun: true)
                }
            }
            if let failure = purge.infrastructureFailure {
                if let runId = failure.auditRunId {
                    throw PurgeApplyError.auditFailure(
                        reason: failure.reason,
                        operationMayHaveRun: true,
                        runId: runId
                    )
                }
                throw PurgeApplyError.infrastructureFailure(
                    reason: failure.reason,
                    operationMayHaveRun: true
                )
            }
            if resolvedGroupId == nil { resolvedGroupId = purge.child.runId }
            if purge.child.status == .success {
                let rewrites: [String: String]
                do {
                    guard let recorded = try runStore.metadata(runId: purge.child.runId)
                        .purgeSnapshotRewrites,
                          !recorded.isEmpty else {
                        throw RunStoreError.discardUnsafe(
                            path: paths.runMetadataFile(runId: purge.child.runId).path
                        )
                    }
                    rewrites = recorded
                } catch {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "could not read the purge output generation — \(error)",
                        operationMayHaveRun: true
                    )
                }
                let outputSnapshotIDs = rewrites.values.sorted()
                guard Set(outputSnapshotIDs).count == outputSnapshotIDs.count else {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the purge output generation contains ambiguous snapshot ids",
                        operationMayHaveRun: true
                    )
                }
                snapshotIDsByDestination[destination.id] = outputSnapshotIDs
                try markPurgePatternsApplied(
                    setId: set.id,
                    destinationId: destination.id,
                    patterns: plan.patterns,
                    operationMayHaveRun: true,
                    scheduleStateLease: scheduleStateLease
                )
            }
        }
        return PurgeRunResult(
            status: Self.worstStatus(children.map(\.status)),
            children: children,
            snapshotIDsByDestination: snapshotIDsByDestination
        )
    }

    /// Obtains a fresh attributed plan for token validation.  It is purposely
    /// independent of the earlier dry-run transcript: a repository can
    /// change during the preview window, and the apply must fail closed.
    ///
    /// Pinned to the executable the apply captured, so the program that
    /// answers "is this token still valid?" is the program that will act on
    /// the answer.  Unpinned, a binary substituted during this query could
    /// return a listing matching the token while the repository had in fact
    /// changed — the staleness check would pass on a lie.  It could not
    /// widen the purge, because the ids must equal the token's exactly, and
    /// the launch itself already failed closed on the mismatch; this closes
    /// the validation half too (#118).
    private func currentPurgePlan(
        set: BackupSet,
        destination: Destination,
        patterns: [String],
        destinationSecretEnv: [String: String],
        executable: ResticRunner.MaintenanceExecutable
    ) async throws -> (plan: PurgePlan, repositoryId: String) {
        let (probe, secretError) = await probeDestination(
            destination,
            expectedExecutableIdentity: executable.identity
        )
        if let secretError {
            // A store changed after the pre-flight, seen by the revalidation
            // probe (#152): what the pre-flight would throw, not a retryable
            // offline repository.
            throw secretError.purgeApplyError
        }
        switch probe {
        case .reachable:
            break
        case .needsAttention(let attention, let reason):
            // A cloud-synced repository with online-only files.
            throw PurgeApplyError.secretRefused(attention, destinationId: destination.id, reason)
        case .offline, .error:
            throw PurgeApplyError.destinationOffline(destinationId: destination.id)
        }
        let repositoryId: String
        do {
            repositoryId = try await purgeRepositoryId(
                destination: destination,
                destinationSecretEnv: destinationSecretEnv,
                executable: executable
            )
        } catch let error as PostPreflightSecretError {
            throw error.purgeApplyError
        }
        let outcome: ResticOutcome
        do {
            outcome = try await restic.run(
                .snapshots(repo: destination.repoURL),
                for: ResticInvocation(
                    destination: destination,
                    destinationSecretEnv: destinationSecretEnv,
                    expectedExecutableIdentity: executable.identity
                )
            )
        } catch {
            // A secret refusal seen after the pre-flight keeps its code (#152).
            throw purgeApplyError(for: error)
        }
        guard outcome.status == .success else {
            throw PurgeApplyError.unavailable
        }
        let snapshots: [Snapshot]
        do {
            snapshots = try parseSnapshots(Data(outcome.rawOutput.utf8))
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository snapshot evidence is malformed — \(error)",
                operationMayHaveRun: false
            )
        }
        let incompleteIDs = Self.incompleteSnapshotIDs(snapshots)
        guard incompleteIDs.isEmpty else {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository reported \(incompleteIDs.count) snapshot id(s) that are not "
                    + "complete restic hashes; refusing to bind them to a destructive launch",
                operationMayHaveRun: false
            )
        }
        return (
            plan: PurgePlan(
                destinationId: destination.id,
                snapshots: snapshots,
                sourcePaths: sourcePaths(for: set),
                hostnames: hostnames(for: set),
                patterns: patterns
            ),
            repositoryId: repositoryId
        )
    }

    private func purgeRepositoryId(
        destination: Destination,
        destinationSecretEnv: [String: String],
        executable: ResticRunner.MaintenanceExecutable
    ) async throws -> String {
        let outcome: ResticOutcome
        do {
            outcome = try await restic.run(
                .catConfig(repo: destination.repoURL),
                for: ResticInvocation(
                    destination: destination,
                    destinationSecretEnv: destinationSecretEnv,
                    expectedExecutableIdentity: executable.identity
                )
            )
        } catch {
            // A secret refusal seen after the pre-flight keeps its code (#152).
            throw purgeQueryError(for: error)
        }
        guard outcome.status == .success else {
            throw PurgeApplyError.unavailable
        }
        let config: RepositoryConfig
        do {
            config = try parseRepositoryConfig(Data(outcome.rawOutput.utf8))
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository identity evidence is malformed — \(error)",
                operationMayHaveRun: false
            )
        }
        guard !config.id.isEmpty else {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository identity evidence has an empty id",
                operationMayHaveRun: false
            )
        }
        return config.id
    }

    /// Every snapshot of a repository whose purge listing came back empty.
    /// Throws when any is unreadable: a copy would then put the primary's
    /// rewritten snapshots next to originals nobody purged.
    private func unfilteredPurgeEvidence(
        destination: Destination,
        destinationSecretEnv: [String: String],
        executable: ResticRunner.MaintenanceExecutable
    ) async throws -> RepositoryEvidence {
        do {
            return try await repositoryEvidence(ResticInvocation(
                destination: destination,
                destinationSecretEnv: destinationSecretEnv,
                expectedExecutableIdentity: executable.identity,
                ignoresHostFilter: true
            ))
        } catch let error as RepositoryQueryError {
            switch error {
            case .attention(let attention, let destinationId, let message):
                // A secret refusal seen after the pre-flight keeps its code (#152).
                throw PurgeApplyError.secretRefused(attention, destinationId: destinationId, message)
            case .unreadableOutput(_, let reason):
                throw PurgeApplyError.infrastructureFailure(
                    reason: "cannot tell whether \"\(destination.label)\" is empty — \(reason)",
                    operationMayHaveRun: false
                )
            case .busy, .lockUnusable, .noRetentionPolicy, .notAPreview, .secretUnavailable,
                 .offline, .probeFailed, .resticDidNotRun, .resticFailed:
                throw PurgeApplyError.unavailable
            }
        }
    }

    private func purgeSnapshotIDs(
        destination: Destination,
        destinationSecretEnv: [String: String],
        executable: ResticRunner.MaintenanceExecutable
    ) async throws -> Set<String> {
        let outcome: ResticOutcome
        do {
            outcome = try await restic.run(
                .snapshots(repo: destination.repoURL),
                for: ResticInvocation(
                    destination: destination,
                    destinationSecretEnv: destinationSecretEnv,
                    expectedExecutableIdentity: executable.identity
                )
            )
        } catch {
            // A secret refusal seen after the pre-flight keeps its code (#152).
            throw purgeQueryError(for: error)
        }
        guard outcome.status == .success else {
            throw PurgeApplyError.unavailable
        }
        let snapshots: [Snapshot]
        do {
            snapshots = try parseSnapshots(Data(outcome.rawOutput.utf8))
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository snapshot evidence is malformed — \(error)",
                operationMayHaveRun: false
            )
        }
        let incompleteIDs = Self.incompleteSnapshotIDs(snapshots)
        guard incompleteIDs.isEmpty else {
            throw PurgeApplyError.infrastructureFailure(
                reason: "repository reported \(incompleteIDs.count) snapshot id(s) that are not "
                    + "complete restic hashes; refusing to bind them to a destructive launch",
                operationMayHaveRun: false
            )
        }
        return Set(snapshots.map(\.id))
    }

    /// A complete restic snapshot id: 64 lowercase hex characters.
    ///
    /// Enforces the first purge invariant (`docs/scheduling.md` §Purge safety
    /// invariants). To restic a short id is a *selector*, not an identity: a
    /// truncated or otherwise non-hash value reaching `rewrite --forget`
    /// could match a snapshot the confirmation token never bound. Structural
    /// JSON validity does not imply a semantically valid id, so every id is
    /// checked before token consumption or destructive launch.
    static func isCompleteSnapshotID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        }
    }

    /// The ids restic could not have produced, for a fail-closed message.
    static func incompleteSnapshotIDs(_ snapshots: [Snapshot]) -> [String] {
        snapshots.map(\.id).filter { !isCompleteSnapshotID($0) }
    }

    private static func hasUnambiguousRewriteTranscriptIDs(_ snapshotIDs: [String]) -> Bool {
        let transcriptIDs = snapshotIDs.map { String($0.prefix(8)) }
        return transcriptIDs.allSatisfy { $0.count == 8 }
            && Set(transcriptIDs).count == snapshotIDs.count
    }

    private static func resolveFullSnapshotIDs(
        forPrefixes prefixes: [String],
        in liveSnapshotIDs: Set<String>
    ) -> [String]? {
        guard hasUnambiguousRewriteTranscriptIDs(prefixes) else { return nil }
        var resolved: [String] = []
        resolved.reserveCapacity(prefixes.count)
        for prefix in prefixes {
            let matches = liveSnapshotIDs.lazy.filter { $0.hasPrefix(prefix) }.prefix(2)
            guard matches.count == 1, let fullID = matches.first else { return nil }
            resolved.append(fullID)
        }
        return Set(resolved).count == resolved.count ? resolved : nil
    }

    /// The only `rewrite --forget` call site.  It receives explicit ids from
    /// the just-revalidated token and records the old→new mapping in the
    /// purge run metadata; it never accepts a caller-supplied broad filter.
    private func purgeChild(
        destination: Destination,
        snapshotIDs: [String],
        repositorySnapshotIDs: Set<String>,
        patterns: [String],
        repositoryId: String,
        destinationSecretEnv: [String: String],
        setId: UUID,
        trigger: RunTrigger,
        groupId: String?,
        executable: ResticRunner.MaintenanceExecutable,
        callerHoldsDestructiveAuditGate: Bool = false,
        afterLaunchFailure: (@Sendable () -> Void)? = nil
    ) async -> RecordedChildResult {
        let fullIDByShortID = Dictionary(
            snapshotIDs.map { (String($0.prefix(8)), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return await performChild(
            kind: .purge,
            setId: setId,
            destination: destination,
            trigger: trigger,
            groupId: groupId,
            phase: "purging-\(destination.id.uuidString)",
            command: .rewrite(
                repo: destination.repoURL,
                snapshotIDs: snapshotIDs,
                excludes: patterns,
                forget: true
            ),
            // Pin the executable the token was validated against. Without
            // this the fingerprint check was advisory: restic could be
            // replaced between validation and launch — the window includes
            // `currentPurgePlan`'s repository queries, which are slow — and
            // the replacement would run `rewrite --forget` under an
            // already-consumed token. `ResticRunner` rechecks the identity
            // immediately before it spawns.
            //
            // Identity only, deliberately no `resticPathOverride`: the runner
            // resolves symlinks when it recomputes, so a retargeted link
            // still fails the check, while `argv[0]` stays the configured
            // path the golden argv tests and `docs/restic-cli.md` describe.
            invocation: ResticInvocation(
                destination: destination,
                destinationSecretEnv: destinationSecretEnv,
                expectedExecutableIdentity: executable.identity
            ),
            streamProgress: false,
            launchPreflight: { [weak self] in
                guard let self else {
                    throw ResticRunnerError.launchFailed(
                        "the repository could not be revalidated at purge launch"
                    )
                }
                let launchRepositoryId: String
                do {
                    launchRepositoryId = try await self.purgeRepositoryId(
                        destination: destination,
                        destinationSecretEnv: destinationSecretEnv,
                        executable: executable
                    )
                } catch let error as PostPreflightSecretError {
                    // Kept typed for `spawn` (#152).
                    throw error
                } catch let error as PurgeApplyError {
                    if case .infrastructureFailure = error { throw error }
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository could not be revalidated at purge launch — \(error)",
                        operationMayHaveRun: false
                    )
                } catch {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository could not be revalidated at purge launch — \(error)",
                        operationMayHaveRun: false
                    )
                }
                guard launchRepositoryId == repositoryId else {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository changed after purge validation",
                        operationMayHaveRun: false
                    )
                }
                let launchSnapshotIDs: Set<String>
                do {
                    launchSnapshotIDs = try await self.purgeSnapshotIDs(
                        destination: destination,
                        destinationSecretEnv: destinationSecretEnv,
                        executable: executable
                    )
                } catch let error as PostPreflightSecretError {
                    throw error
                } catch let error as PurgeApplyError {
                    if case .infrastructureFailure = error { throw error }
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository snapshots could not be revalidated at purge launch — \(error)",
                        operationMayHaveRun: false
                    )
                } catch {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository snapshots could not be revalidated at purge launch — \(error)",
                        operationMayHaveRun: false
                    )
                }
                guard launchSnapshotIDs == repositorySnapshotIDs else {
                    throw PurgeApplyError.infrastructureFailure(
                        reason: "the repository snapshots changed after purge validation",
                        operationMayHaveRun: false
                    )
                }
            },
            afterLaunchFailure: afterLaunchFailure,
            callerHoldsDestructiveAuditGate: callerHoldsDestructiveAuditGate,
            purgePatterns: patterns,
            purgeRepositoryId: repositoryId,
            purgeSnapshotRewrites: { outcome in
                let parsed = parseRewrite(outcome.rawOutput)
                // An unreadable transcript is not evidence that nothing
                // happened, so it fails closed. An explicit no-op *is*
                // evidence, and is the ordinary outcome of re-running an
                // already-applied purge rule against an unchanged repository.
                let modifiedCount: Int
                switch parsed.summary {
                case .modified(let count): modifiedCount = count
                case .nothingModified: modifiedCount = 0
                case .unrecognized: return nil
                }
                var changedRewrites: [String: String] = [:]
                for rewrite in parsed.snapshots {
                    guard let oldID = fullIDByShortID[rewrite.shortID],
                          let newID = rewrite.newSnapshotShortID else { return nil }
                    guard changedRewrites.updateValue(newID, forKey: oldID) == nil else { return nil }
                }
                guard changedRewrites.count == modifiedCount else { return nil }
                // Preserve the complete repository generation, not only the
                // selected snapshots: a selected no-op and every unattributed
                // snapshot map to their unchanged short ids. Recovery can
                // therefore reject additions that were never covered by this
                // launch instead of accepting a matching subset.
                let completeRewrites = Dictionary(uniqueKeysWithValues: repositorySnapshotIDs.map { oldID in
                    (oldID, changedRewrites[oldID] ?? String(oldID.prefix(8)))
                })
                guard Set(completeRewrites.values).count == completeRewrites.count else {
                    return nil
                }
                return completeRewrites
            }
        )
    }

    /// Why this set cannot be backed up with the host's exclusion list in
    /// its current state, or `nil` when it can.
    ///
    /// Fail closed, and deliberately **not** "fall back to the built-in
    /// defaults": the defaults exclude more than a host that had turned
    /// groups off, so guessing here would silently stop backing up
    /// directories someone deliberately kept — and every run would keep
    /// exiting 0 while it happened (`docs/data-model.md`
    /// §global-excludes.json).
    ///
    /// The refusal is **recorded**, not silent: it writes a failed backup
    /// record so `status`, health derivation and `runs list` all see that
    /// this host has stopped backing up, instead of reporting the last
    /// successful run until the staleness threshold expires.
    ///
    /// Reported as ``SetRunOutcome/infrastructureFailure(reason:)`` rather
    /// than ``SetRunOutcome/misconfigured(reason:)`` because of what the
    /// callers do with each: `tick` prints a `misconfigured` set and exits
    /// 0, which is the silent-stoppage shape of issue #110 — the timer keeps
    /// reporting success while the machine never backs up again. This fault
    /// is host-local state a person has to repair, so it exits non-zero.
    func globalExcludesRefusal(for set: BackupSet) -> String? {
        guard set.usesGlobalExcludes else { return nil }
        guard case .failure(let error) = globalExcludesResult else { return nil }
        return "this machine's global exclusion list is unusable — \(error)"
    }

    /// The one line every backup log carries about the global exclusion
    /// list, so "why is this file missing from my snapshot?" is answerable
    /// from the run log alone rather than by reconstructing which build
    /// shipped which catalogue.
    func globalExcludeNote(for set: BackupSet, cacheTagFinding: CacheDirTag.Finding? = nil) -> String {
        guard set.usesGlobalExcludes else {
            return "global excludes: set opted out (usesGlobalExcludes: false)"
        }
        guard !globalExcludes.isEmpty else {
            return "global excludes: none configured on this machine"
        }
        var extras: [String] = []
        if globalExcludes.excludeCaches && cacheTagFinding == nil { extras.append("--exclude-caches") }
        if let size = globalExcludes.excludeLargerThan { extras.append("--exclude-larger-than \(size)") }
        let suffix = extras.isEmpty ? "" : " plus \(extras.joined(separator: ", "))"
        // The count this set actually sends, not the plan's: patterns the
        // set already names are dropped, and a set that downloads its
        // online-only files keeps the cloud placeholders. A log line that
        // printed the plan's total would not add up to the argv beneath it.
        let applied = set.globalBackupExcludes(applying: globalExcludes).count
            + set.hostBackupExcludes(applying: globalExcludes).count
        let heldBack = set.onlineOnlyFiles == .download && !globalExcludes.cloudPlaceholderPatterns.isEmpty
            ? " (cloud-placeholder patterns held back: this set downloads online-only files)"
            : ""
        let swallowed = set.globalExcludesHeldBackForSources(applying: globalExcludes)
        let ancestorNote = swallowed.isEmpty
            ? ""
            : " (held back as unsafe for this set's sources, where they would match the source "
                + "itself or a directory above it and empty the snapshot: "
                + "\(swallowed.joined(separator: ", ")))"
        let cacheTagNote: String
        switch cacheTagFinding {
        case nil:
            cacheTagNote = ""
        case .tagged(let directory)?:
            cacheTagNote = " (--exclude-caches held back: \(directory)/CACHEDIR.TAG marks a source or a "
                + "directory above one, and restic would leave that source out of the snapshot)"
        case .unverifiable(let directory, let reason)?:
            cacheTagNote = " (--exclude-caches held back: could not read \(directory)/CACHEDIR.TAG "
                + "(\(reason)), so a tag that would leave a source out cannot be ruled out)"
        }
        return "global excludes: \(applied) pattern(s)\(suffix) "
            + "from this machine's global exclusion list\(heldBack)\(ancestorNote)\(cacheTagNote)"
    }

    /// The patterns in `set.purgeExcludes` that this destination's durable
    /// watermark does not already record as applied.
    ///
    /// **Why a watermark is sufficient authority to skip.** A purge pattern
    /// is also a *forward* backup exclude: `backup` receives
    /// `BackupSet.effectiveBackupExcludes`, which is `excludes` followed by
    /// `purgeExcludes`. Once a rule has been applied retroactively, no
    /// snapshot this host writes afterwards can contain it, so the rewrite is
    /// a one-time historical cleanup and not an obligation to re-run on every
    /// tick. Re-running it unconditionally costs a full repository rewrite
    /// scan per scheduled run — unaffordable on a remote backend — and
    /// permanently withholds retention, because every purge produces a
    /// bounded generation and a bounded generation withholds `forget`.
    ///
    /// **What it deliberately does not chase.** A peer host still on an older
    /// config can write a snapshot containing the pattern after this host's
    /// watermark is set. That snapshot is attributable to this host only when
    /// the set names the peer in `machines`; either way the peer heals it from
    /// its own watermark when it picks up the shared config.
    /// `docs/scheduling.md` §Purge dispositions this: under-purging is
    /// recoverable, over-purging is not.
    ///
    /// **Fails closed.** Unreadable or malformed schedule state throws rather
    /// than reading as "nothing applied yet" — the latter silently re-arms a
    /// destructive `rewrite --forget` on every run (issue #113).
    private func pendingPurgePatterns(
        setId: UUID,
        set: BackupSet,
        destinationId: UUID
    ) throws -> [String] {
        let applied = Set(
            try trustedScheduleState().sets[setId]?.appliedPurgeExcludes[destinationId] ?? []
        )
        return set.purgeExcludes.filter { !applied.contains($0) }
    }

    private func trustedScheduleState() throws -> ScheduleState {
        switch stateStore.readScheduleStateResult() {
        case .missing:
            return ScheduleState()
        case .valid(let state):
            return state
        case .corrupt(let failure):
            throw StateStoreError.scheduleStateCorrupt(failure)
        }
    }

    /// Mints a local token from a fresh plan and consumes it through the same
    /// `runPurgeLocked` path as manual apply.  Automatic purge therefore has
    /// no back door around the token validation or audit guarantees.
    private func runAutomaticPurge(
        set: BackupSet,
        destination: Destination,
        patterns: [String],
        trigger: RunTrigger,
        groupId: String
    ) async throws -> PurgeRunResult {
        switch await secretStoreRefusal(for: [destination]) {
        case .none:
            break
        case .some(let refusal):
            if let attention = DestinationAttention(refusal.error) {
                throw PurgeApplyError.secretRefused(
                    attention,
                    destinationId: refusal.destination.id,
                    refusal.error.description
                )
            }
            throw PurgeApplyError.unavailable
        }
        // Captured before the plan query, not after it: the automatic path
        // mints and spends its own token, so the same "one binary for the
        // whole operation" rule applies here (#118).
        guard let executable = restic.maintenanceExecutable() else {
            throw PurgeApplyError.resticUnavailable
        }
        let destinationSecretEnv: [String: String]
        do {
            destinationSecretEnv = try await restic.maintenanceSecretEnvironment(for: destination)
        } catch {
            // Post-pre-flight read (#152): a refusal keeps its code.
            throw purgeApplyError(for: error)
        }
        let current = try await currentPurgePlan(
            set: set,
            destination: destination,
            patterns: patterns,
            destinationSecretEnv: destinationSecretEnv,
            executable: executable
        )
        let token: PreviewToken
        do {
            token = try previewTokens.issue(
                machineId: machineId,
                setId: set.id,
                destinations: [PreviewTokenDestination(
                    destinationId: destination.id,
                    snapshotIDs: current.plan.matched.map(\.id)
                )],
                config: config,
                patterns: patterns,
                executableIdentity: executable.identity
            )
        } catch let error as PreviewTokenError {
            throw PurgeApplyError.token(error)
        } catch {
            throw PurgeApplyError.unavailable
        }
        return try await runPurgeLocked(
            set: set,
            destinations: [destination],
            token: token.value,
            trigger: trigger,
            groupId: groupId,
            hiddenSnapshots: .leavePending
        )
    }

    // MARK: - runRestore

    /// Restores from one destination under the **set** lock, so a restore
    /// can never run concurrently with a backup of the same set.
    ///
    /// Per-file `error` messages in the NDJSON stream downgrade an exit-0
    /// restore to `.warning` (`docs/restic-cli.md` §restore).
    public func runRestore(request: RestoreRequest) async -> ManualRunOutcome {
        guard let (set, destination) = locate(destId: request.destId) else {
            logWarning("BackupEngine: no configured destination with id \(request.destId) — cannot restore")
            return .completed(.failed)
        }
        if let refused = await manualSecretPreflight(for: [destination]) { return refused }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            recordSkipped(kind: .restore, setId: set.id, destId: destination.id, trigger: .manual)
            return .skipped
        case .failed(let failure):
            recordLockFailure(
                kind: .restore, setId: set.id, destId: destination.id, trigger: .manual, failure: failure
            )
            return .infrastructureFailure(reason: failure.description, operationMayHaveRun: false)
        }
        defer { lock.release() }
        // Declared after the lock defer, so it unwinds *first*: the live
        // progress record is removed while the lock is still held, on every
        // exit path (T09 step 8 — "clear current-run, release lock").
        defer { try? stateStore.clearCurrentRun(setId: set.id) }

        let restoreResult = await performChild(
            kind: .restore,
            setId: set.id,
            destination: destination,
            trigger: .manual,
            groupId: nil,
            phase: "restoring",
            command: .restore(
                repo: destination.repoURL,
                snapshotID: request.snapshotID,
                subpath: request.subpath,
                target: request.targetPath,
                includes: request.includes,
                overwrite: request.overwriteMode
            ),
            invocation: ResticInvocation(destination: destination),
            streamProgress: false,
            downgradeSuccessToWarning: { outcome in Self.containsErrorMessage(outcome.messages) }
        )
        let restore: ChildRun
        switch restoreResult {
        case .completed(let child):
            restore = child
        case .deferred(let reason):
            return .infrastructureFailure(reason: reason, operationMayHaveRun: false)
        case .infrastructureFailure(let failure):
            return .infrastructureFailure(
                reason: failure.reason,
                operationMayHaveRun: false
            )
        }
        if let reason = restore.infrastructureFailureReason {
            return .infrastructureFailure(reason: reason, operationMayHaveRun: true)
        }
        if let refused = Self.manualSecretOutcome(restore.verdict) { return refused }
        return .completed(restore.child.status)
    }

    // MARK: - initSecondary

    /// `restic -r <secondary> init --json --from-repo <primary>
    /// --copy-chunker-params` — the chunker flag is non-negotiable
    /// (`docs/restic-cli.md` §init secondary): without it deduplication
    /// between primary and mirror is destroyed.
    public func initSecondary(_ set: BackupSet, dest: Destination) async -> ManualRunOutcome {
        guard let primary = set.destinations.first(where: { $0.isPrimary }) else {
            logWarning("BackupEngine: backup set \"\(set.name)\" has no primary destination")
            return .completed(.failed)
        }
        guard !dest.isPrimary else {
            logWarning("BackupEngine: initSecondary refuses to run against the primary destination")
            return .completed(.failed)
        }
        // Both repositories' passwords are needed (`RESTIC_PASSWORD_COMMAND`
        // and `RESTIC_FROM_PASSWORD_COMMAND`).
        if let refused = await manualSecretPreflight(for: [dest, primary]) { return refused }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired:
            break
        case .busy:
            recordSkipped(kind: .`init`, setId: set.id, destId: dest.id, trigger: .manual)
            return .skipped
        case .failed(let failure):
            recordLockFailure(
                kind: .`init`, setId: set.id, destId: dest.id, trigger: .manual, failure: failure
            )
            return .infrastructureFailure(reason: failure.description, operationMayHaveRun: false)
        }
        defer { lock.release() }
        // Declared after the lock defer, so it unwinds *first*: the live
        // progress record is removed while the lock is still held, on every
        // exit path (T09 step 8 — "clear current-run, release lock").
        defer { try? stateStore.clearCurrentRun(setId: set.id) }

        let initResult = await performChild(
            kind: .`init`,
            setId: set.id,
            destination: dest,
            trigger: .manual,
            groupId: nil,
            phase: "initializing",
            command: .initSecondary(repo: dest.repoURL, fromRepo: primary.repoURL),
            invocation: ResticInvocation(destination: dest, fromDestination: primary),
            streamProgress: false
        )
        let initRun: ChildRun
        switch initResult {
        case .completed(let child):
            initRun = child
        case .deferred(let reason):
            return .infrastructureFailure(reason: reason, operationMayHaveRun: false)
        case .infrastructureFailure(let failure):
            return .infrastructureFailure(
                reason: failure.reason,
                operationMayHaveRun: false
            )
        }
        if initRun.child.status == .success {
            updateRepoStatus(destId: dest.id) { status in
                status.record(probe: .reachable, at: self.now())
            }
        }
        if let reason = initRun.infrastructureFailureReason {
            return .infrastructureFailure(reason: reason, operationMayHaveRun: true)
        }
        if let refused = Self.manualSecretOutcome(initRun.verdict) { return refused }
        return .completed(initRun.child.status)
    }

    // MARK: - forget by policy (scheduled retention)

    /// The **single** place `forget` with a policy is ever invoked, for
    /// `runSet` only. Manual retention deletes by id, in
    /// ``forgetSnapshotsChild(_:target:primary:setId:groupId:)``. Both guards
    /// against a missing policy live here:
    /// an absent or empty policy returns `nil` without spawning anything
    /// (and `ResticCommand.forget` would `precondition`-fail on an empty
    /// policy anyway — that is the second half of the double guard).
    ///
    /// The caller is responsible for the freshness half of the contract:
    /// never call this for a destination whose copy did not succeed in this
    /// run.
    private func forgetChild(
        destination: Destination,
        policy: RetentionPolicy?,
        setId: UUID,
        trigger: RunTrigger,
        groupId: String?
    ) async -> RetentionChildResult {
        guard let policy, !policy.isEmpty else {
            return .notRequired
        }
        switch await performChild(
            kind: .prune,
            setId: setId,
            destination: destination,
            trigger: trigger,
            groupId: groupId,
            phase: "retention",
            command: .forget(repo: destination.repoURL, policy: policy, prune: true),
            invocation: ResticInvocation(destination: destination),
            streamProgress: false
        ) {
        case .completed(let child):
            return .completed(child)
        case .deferred(let reason):
            return .deferred(reason)
        case .infrastructureFailure(let reason):
            return .infrastructureFailure(reason)
        }
    }

    // MARK: - Choosing what to copy

    /// The `copy` to run, naming snapshots only when a copy of everything
    /// requested would duplicate some on the mirror (#238). See
    /// ``MirrorCopySelection``.
    ///
    /// If either repository cannot be read, the copy fails without running.
    /// Running it anyway could add the duplicates that make this run's
    /// retention remove too much; a failed copy withholds that retention.
    ///
    /// Read without a lock: this deletes nothing, and a lock left behind by a
    /// killed restic is for the copy itself to clear. But a plain `copy` lists
    /// both repositories itself, under locks that keep other machines from
    /// removing snapshots. A copy that names ids acts on what was read
    /// earlier, so both are read again after it, before the run may count as
    /// synced or prune anything. A failure of those reads makes the copy a
    /// warning even when the mirror's own secret is the cause, because restic
    /// did run (#172).
    ///
    /// `seen` is what an earlier copy of this run saw on the primary. It still
    /// has to be on the mirror, even if it is no longer listed.
    private func copyCommand(
        from primary: Destination,
        to mirror: Destination,
        requested: [String],
        invocation: ResticInvocation,
        seen: Set<SnapshotRecord.Content>
    ) async -> CommandChoice {
        @Sendable func snapshots(_ destination: Destination) async throws -> [SnapshotRecord] {
            let outcome = try await readOnlyQuery(
                .snapshots(repo: destination.repoURL, noLock: true),
                invocation: ResticInvocation(
                    destination: destination,
                    expectedExecutableIdentity: invocation.expectedExecutableIdentity,
                    ignoresHostFilter: true
                )
            )
            return try Self.snapshotRecords(outcome, of: destination)
        }
        let selection: MirrorCopySelection
        let host: String?
        let considered: Set<SnapshotRecord.Content>
        do {
            let value = try await restic.environment(for: invocation)["RESTIC_HOST"]
            host = value?.isEmpty == true ? nil : value
            let listed = try await snapshots(primary)
            considered = seen.union(
                MirrorCopySelection.candidates(requested: requested, host: host, primary: listed).map(\.content)
            )
            selection = MirrorCopySelection(
                requested: requested, host: host, primary: listed, mirror: try await snapshots(mirror)
            )
        } catch {
            return .abort(copyPreflightFailure(error))
        }

        // Restic 0.20 refuses RESTIC_HOST together with ids. Older versions
        // still apply it to the mirror's snapshots, and so copy again what
        // the mirror has from another machine.
        let naming = ResticInvocation(
            destination: invocation.destination,
            fromDestination: invocation.fromDestination,
            destinationSecretEnv: invocation.destinationSecretEnv,
            resticPathOverride: invocation.resticPathOverride,
            expectedExecutableIdentity: invocation.expectedExecutableIdentity,
            ignoresHostFilter: true
        )
        func copy(_ snapshotIDs: [String]) -> ResticCommand {
            .copy(toRepo: mirror.repoURL, fromRepo: primary.repoURL, snapshotIDs: snapshotIDs)
        }
        @Sendable func confirm() async -> CommandChoice.Confirmation {
            do {
                // The mirror last, closest to its retention.
                let now = MirrorCopySelection.candidates(
                    requested: requested, host: host, primary: try await snapshots(primary)
                )
                switch MirrorCopySelection.afterCopy(
                    considered: considered, primary: now, mirror: try await snapshots(mirror)
                ) {
                case .complete:
                    return .complete
                case .incomplete(let missing):
                    return .doubtful("After the copy, \(missing) of the primary's snapshots "
                        + "\(missing == 1 ? "is" : "are") not on the mirror. The next backup copies what is missing.")
                case .overtaken(let missing):
                    return .overtaken(
                        "\(missing) new on the primary since this copy was prepared.",
                        seen: considered.union(now.map(\.content))
                    )
                }
            } catch {
                return .doubtful(copyPreflightFailure(
                    error, "The copy finished, but its result could not be checked."
                ).message)
            }
        }
        switch selection {
        case .asRequested:
            return .run(
                copy(requested), requested.isEmpty ? invocation : naming, confirm: seen.isEmpty ? nil : confirm
            )
        case .only(let snapshotIDs, let held):
            // Past the limit the rest waits for the next backup, and the
            // check below withholds all retention until it has been copied.
            return .run(
                copy(Array(snapshotIDs.prefix(ResticCommand.maximumSnapshotIDs))),
                naming,
                note: held > 0
                    ? "naming snapshots, because \(held) are already on the mirror and restic would copy some again"
                    : "naming only the snapshots that RESTIC_HOST lets this mirror take",
                confirm: confirm
            )
        case .nothingToName:
            return .abort(.reason(
                "The mirror already holds every snapshot, so nothing was copied. The next backup will copy normally."
            ))
        case .noneFromHost:
            return .abort(.reason(
                "RESTIC_HOST in the mirror's environment matches none of the snapshots to copy, so nothing was "
                    + "copied. Correct or remove it if this mirror should hold this machine's backups."
            ))
        }
    }

    /// Why the snapshots could not be compared, as the copy's own failure. A
    /// secret problem keeps its classification, as if the copy had met it.
    private func copyPreflightFailure(
        _ error: any Error,
        _ consequence: String = "Could not compare the snapshots of the primary and the mirror, so nothing was copied."
    ) -> PreflightFailure {
        if let secretError = postPreflightSecretError(error) { return secretError.preflightFailure }
        let detail: String
        switch error as? RepositoryQueryError {
        case .attention(let attention, let destinationId, let message):
            return .secret(.attention(attention, destinationId: destinationId), message: message)
        case .secretUnavailable(let destinationId, let message):
            return .secret(.secretUnavailable(destinationId: destinationId), message: message)
        case .resticFailed(let destinationId, let exitClass):
            detail = "\(label(destinationId)): \(exitClass.userFacingMessage)"
        case .resticDidNotRun(let destinationId, let runnerError):
            detail = "\(label(destinationId)): \(runnerError.userFacingMessage)"
        case .unreadableOutput(let destinationId, let reason):
            detail = "\(label(destinationId)): \(reason)"
        case .busy, .lockUnusable, .noRetentionPolicy, .offline, .probeFailed, .notAPreview, nil:
            detail = "\(error)"
        }
        return .reason("\(consequence) \(detail)")
    }

    private func label(_ destinationId: UUID) -> String {
        locate(destId: destinationId).map { "\"\($0.1.label)\"" } ?? "\(destinationId)"
    }

    // MARK: - Child runs

    /// A finished child run: its index projection plus the raw restic
    /// outcome (`nil` when restic never ran — e.g. an unreachable primary).
    private struct ChildRun {
        let child: SetRunChild
        let outcome: ResticOutcome?
        /// Private so a secret problem is read only through ``verdict``,
        /// which orders it after a run-history failure (#169 review).
        private let preflightFailure: PreflightFailure?
        /// The child may have completed and its terminal metadata may exist,
        /// while the append-only index write failed. Every caller must
        /// surface that as machine infrastructure failure, never success.
        let infrastructureFailure: ChildInfrastructureFailure?
        /// The copy ran, and was not then confirmed to have left every
        /// snapshot of the primary on the mirror (``CommandChoice/Confirmation``).
        let leftSnapshotsBehind: Bool
        /// What the copy saw on the primary, when that calls for another one.
        let primaryContent: Set<SnapshotRecord.Content>

        init(
            child: SetRunChild,
            outcome: ResticOutcome?,
            preflightFailure: PreflightFailure?,
            infrastructureFailure: ChildInfrastructureFailure?,
            leftSnapshotsBehind: Bool = false,
            primaryContent: Set<SnapshotRecord.Content> = []
        ) {
            self.leftSnapshotsBehind = leftSnapshotsBehind
            self.primaryContent = primaryContent
            self.child = child
            self.outcome = outcome
            self.preflightFailure = preflightFailure
            self.infrastructureFailure = infrastructureFailure
        }

        var infrastructureFailureReason: String? {
            infrastructureFailure?.reason
        }

        /// Any pre-flight failure except a secret one.
        var nonSecretPreflightFailure: PreflightFailure? {
            if case .secret = preflightFailure { return nil }
            return preflightFailure
        }

        /// What this child means to its caller, in the one precedence every
        /// caller uses (#152):
        /// 1. a run-history failure: a machine fault, even when restic
        ///    never ran;
        /// 2. a secret problem seen after the pre-flight, published as the
        ///    pre-flight would have published it;
        /// 3. otherwise the child's own status, outcome and
        ///    ``nonSecretPreflightFailure``.
        var verdict: ChildVerdict {
            if let infrastructureFailure { return .infrastructureFailure(infrastructureFailure) }
            if case .secret(let equivalent, let message) = preflightFailure {
                return .secret(equivalent, message: message)
            }
            return .ordinary
        }
    }

    private enum ChildVerdict {
        case infrastructureFailure(ChildInfrastructureFailure)
        case secret(ResticRunnerError.PreflightEquivalent, message: String)
        case ordinary
    }

    private struct ChildInfrastructureFailure {
        let reason: String
        let auditRunId: String?

        init(_ reason: String, auditRunId: String? = nil) {
            self.reason = reason
            self.auditRunId = auditRunId
        }
    }

    /// A command either obtained a durable run record before launch or was
    /// stopped by run-history infrastructure. Keeping that failure typed
    /// prevents callers from treating an unwritable `runs/` directory as an
    /// ordinary skip or as an intentionally absent retention operation.
    private enum RecordedChildResult {
        case completed(ChildRun)
        /// Expected machine-wide destructive-gate contention. Nothing was
        /// recorded or launched, so callers may safely defer and retry.
        case deferred(String)
        case infrastructureFailure(ChildInfrastructureFailure)
    }

    /// What `chooseCommand` of ``performChild`` decided.
    private enum CommandChoice: Sendable {
        enum Confirmation: Sendable {
            case complete
            /// The run cannot vouch for its result, and is a warning.
            case doubtful(String)
            /// The run did what was decided, but others have added to it since.
            /// `seen` is everything the run has seen on the primary.
            case overtaken(String, seen: Set<SnapshotRecord.Content>)
        }

        /// `note` goes to the run log, above the command. `confirm` is asked
        /// once the command succeeded.
        case run(
            ResticCommand, ResticInvocation, note: String? = nil,
            confirm: (@Sendable () async -> Confirmation)? = nil
        )
        case abort(PreflightFailure)
    }

    private enum RetentionChildResult {
        case notRequired
        case completed(ChildRun)
        case deferred(String)
        case infrastructureFailure(ChildInfrastructureFailure)
    }

    private enum PreflightFailure: Sendable {
        case reason(String)
        case previewChanged
        case previewExpired
        case previewUnavailable
        case storeUnusable(String)
        /// A secret or hydration failure observed after the pre-flight
        /// (#152): carried typed so every caller publishes what the
        /// pre-flight itself would have.
        case secret(ResticRunnerError.PreflightEquivalent, message: String)

        var message: String {
            switch self {
            case .reason(let reason): return reason
            case .secret(_, let message): return message
            case .previewChanged:
                return "Destination configuration changed after the reclaim preview. Run a new dry run before pruning."
            case .previewExpired:
                return "The reclaim preview has expired. Run a new dry run before pruning."
            case .previewUnavailable:
                return "The reclaim confirmation is temporarily unavailable. Try confirming again."
            case .storeUnusable(let detail):
                return "The reclaim confirmation store is unusable: \(detail)"
            }
        }
    }

    /// A secret or hydration failure seen after the pre-flight, already
    /// recorded by ``postPreflightSecretError(_:)`` (#152).
    private struct PostPreflightSecretError: Error, CustomStringConvertible {
        let equivalent: ResticRunnerError.PreflightEquivalent
        let message: String

        var description: String { message }

        var preflightFailure: PreflightFailure { .secret(equivalent, message: message) }

        /// What purge apply's own pre-flight throws for the same failure.
        var purgeApplyError: PurgeApplyError {
            switch equivalent {
            case .attention(let attention, let destinationId):
                return .secretRefused(attention, destinationId: destinationId, message)
            case .secretUnavailable:
                return .unavailable
            }
        }
    }

    /// Keeps the reclaim path's refusal wording honest. Only `.unavailable`
    /// is retryable, and only `.expired` may say *why* — `.unknown` and
    /// `.alreadyUsed` stay deliberately opaque so a caller cannot probe the
    /// token store for which of the two it hit.
    ///
    /// `.storeUnusable` stays distinct from transient contention so the
    /// caller can report the permanent data-directory fault as non-retryable.
    private static func preflightFailure(for error: PreviewTokenError) -> PreflightFailure {
        switch error {
        case .unavailable: return .previewUnavailable
        case .storeUnusable(let detail): return .storeUnusable(detail)
        case .expired: return .previewExpired
        case .unknown, .alreadyUsed: return .previewChanged
        }
    }

    /// Runs one restic command as one recorded run: `begin` → open the run
    /// log → optional pre-flight → execute (with the exit-11 unlock/retry
    /// protocol) → `finish` + index append.
    ///
    /// Returns a typed infrastructure failure when the run record could not
    /// be created at all; in that case nothing was spawned.
    ///
    /// - Parameters:
    ///   - preflightPhase: written to `current-run` before `preflight` runs.
    ///   - chooseCommand: replaces `command` with one that depends on what
    ///     the repositories hold, or aborts the run as `preflight` does.
    ///     Asked before `preflight`.
    ///   - preflight: returns a failure classification to abort the run *before*
    ///     spawning restic (used for the primary reachability probe), or
    ///     `nil` to proceed.
    ///   - downgradeSuccessToWarning: inspected on an otherwise successful
    ///     outcome (restore's per-file `error` messages).
    ///   - settleOutcome: decides the recorded status by looking at the
    ///     repository, for a command whose exit code does not say what it
    ///     changed (`forget` by id). Called before the terminal record, once
    ///     restic has run, or with `nil` when it may have run and its result
    ///     was never seen; that stays an audit failure whatever this answers.
    private func performChild(
        kind: RunKind,
        setId: UUID,
        destination: Destination,
        trigger: RunTrigger,
        groupId: String?,
        phase: String,
        command: ResticCommand,
        invocation: ResticInvocation,
        streamProgress: Bool,
        remoteCommand: RemoteResticCommand? = nil,
        preflightPhase: String? = nil,
        chooseCommand: (@Sendable () async -> CommandChoice)? = nil,
        preflight: (@Sendable (LogWriter?) async -> PreflightFailure?)? = nil,
        launchPreflight: (@Sendable () async throws -> Void)? = nil,
        beforeLaunch: (@Sendable () throws -> Void)? = nil,
        afterLaunchFailure: (@Sendable () -> Void)? = nil,
        downgradeSuccessToWarning: (@Sendable (ResticOutcome) -> Bool)? = nil,
        settleOutcome: (@Sendable (ResticOutcome?) async -> (status: RunStatus, errorSummary: String?))? = nil,
        callerHoldsDestructiveAuditGate: Bool = false,
        purgePatterns: [String]? = nil,
        purgeRepositoryId: String? = nil,
        purgeSnapshotRewrites: (@Sendable (ResticOutcome) -> [String: String]?)? = nil
    ) async -> RecordedChildResult {
        let destructiveAuditGate: FileLock?
        if kind.isDestructive && !callerHoldsDestructiveAuditGate {
            do {
                try paths.ensureDirectories()
            } catch {
                let reason = "run history unusable — could not prepare the destructive audit gate: \(error)"
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(ChildInfrastructureFailure(reason))
            }
            let gate = FileLock(path: paths.destructiveAuditLockFile, trustedRoot: paths.root)
            switch gate.acquire() {
            case .acquired:
                destructiveAuditGate = gate
            case .busy:
                let reason = "destructive audit gate busy — another destructive operation is running"
                logWarning("BackupEngine: \(reason)")
                return .deferred(reason)
            case .failed(let failure):
                let reason = "run history unusable — destructive audit gate unusable: \(failure)"
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(ChildInfrastructureFailure(reason))
            }
        } else {
            destructiveAuditGate = nil
        }
        defer { destructiveAuditGate?.release() }

        if kind.isDestructive {
            do {
                if let unresolved = try runStore.unresolvedAuditFailures(
                    callerHoldsDestructiveAuditGate: true
                ).first {
                    let reason = "operation_completed_audit_failed — destructive run "
                        + "\(unresolved.runId) has unresolved \(unresolved.reason.rawValue) audit evidence; "
                        + "inspect and reconcile run history before retrying"
                    logWarning("BackupEngine: \(reason)")
                    return .infrastructureFailure(ChildInfrastructureFailure(
                        reason,
                        auditRunId: unresolved.runId
                    ))
                }
            } catch {
                let reason = "run history unusable — could not verify destructive audit history: \(error)"
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(ChildInfrastructureFailure(reason))
            }
        }

        var run: ActiveRun
        do {
            run = try runStore.begin(
                kind: kind,
                setId: setId,
                destId: destination.id,
                trigger: trigger,
                groupId: groupId
            )
        } catch {
            let reason = "run history unusable — could not create a \(kind.rawValue) run record: \(error)"
            logWarning("BackupEngine: \(reason)")
            return .infrastructureFailure(ChildInfrastructureFailure(reason))
        }
        // Reproduces the exact spawned command line, including an invocation
        // override selected by a validated maintenance request. Secrets never
        // appear in argv (`ResticCommand`'s invariant 1), so this is safe to
        // persist.
        run.argvRedacted = remoteCommand?.passwordStdinArgv
            ?? restic.redactedArgv(command, for: invocation)
        run.purgePatterns = purgePatterns
        run.purgeRepositoryId = purgeRepositoryId

        let logWriter: LogWriter?
        do {
            logWriter = try logWriterFactory(paths.runLogFile(runId: run.runId))
        } catch {
            if kind.isDestructive {
                let reason = "run history unusable — could not open the required destructive audit log "
                    + "for run \(run.runId): \(error)"
                let finishFailure = finish(run, status: .failed, errorSummary: reason)
                logWarning("BackupEngine: \(reason)")
                return .infrastructureFailure(ChildInfrastructureFailure(finishFailure ?? reason))
            }
            logWriter = nil
        }
        defer { logWriter?.close() }

        let reporter = progressReporter(setId: setId, run: run, phase: preflightPhase ?? phase)
        reporter.writePhaseMarker()
        reporter.startHeartbeat()
        defer { reporter.stopHeartbeat() }

        var command = command
        var invocation = invocation
        var confirm: (@Sendable () async -> CommandChoice.Confirmation)?
        var leftSnapshotsBehind = false
        var primaryContent: Set<SnapshotRecord.Content> = []
        var failure: PreflightFailure?
        switch await chooseCommand?() {
        case nil: break
        case .run(let chosen, let chosenInvocation, let note, let confirmation):
            command = chosen
            invocation = chosenInvocation
            confirm = confirmation
            run.argvRedacted = restic.redactedArgv(chosen, for: invocation)
            if let note { logWriter?.appendLine(note) }
        case .abort(let reason): failure = reason
        }
        logWriter?.appendLine("$ \(run.argvRedacted.joined(separator: " "))")
        if failure == nil { failure = await preflight?(logWriter) }

        if let failure {
            logWriter?.appendLine("aborted: \(failure.message)")
            if case .previewUnavailable = failure {
                do {
                    try runStore.discardUnstarted(run)
                    return .completed(ChildRun(
                        child: SetRunChild(runId: run.runId, kind: kind, destId: destination.id, status: .skipped),
                        outcome: nil,
                        preflightFailure: failure,
                        infrastructureFailure: nil
                    ))
                } catch {
                    logWarning("BackupEngine: could not discard unavailable preflight run \(run.runId): \(error)")
                }
            }
            let infrastructureFailure = finish(run, status: .failed, errorSummary: failure.message)
            return .completed(ChildRun(
                child: SetRunChild(runId: run.runId, kind: kind, destId: destination.id, status: .failed),
                outcome: nil,
                preflightFailure: failure,
                infrastructureFailure: infrastructureFailure.map { ChildInfrastructureFailure($0) }
            ))
        }

        if preflightPhase != nil {
            reporter.beginPhase(phase)
        }

        let result: ExecuteResult
        let auditRun = run
        let destructiveLaunchState = DestructiveLaunchState()
        let auditBeforeLaunch: (@Sendable () throws -> Void)?
        if kind.isDestructive {
            auditBeforeLaunch = { [runStore, auditRun, destructiveLaunchState] in
                try runStore.markDestructiveLaunchAuthorized(auditRun)
                destructiveLaunchState.markAuthorized()
            }
        } else {
            auditBeforeLaunch = nil
        }
        if let remoteCommand {
            result = await spawnRemote(
                remoteCommand,
                destination: destination,
                logWriter: logWriter,
                beforeLaunch: beforeLaunch,
                auditBeforeLaunch: auditBeforeLaunch,
                afterLaunchFailure: afterLaunchFailure
            )
        } else {
            result = await execute(
                command,
                invocation: invocation,
                logWriter: logWriter,
                reporter: streamProgress ? reporter : nil,
                launchPreflight: launchPreflight,
                beforeLaunch: beforeLaunch,
                auditBeforeLaunch: auditBeforeLaunch,
                afterLaunchFailure: afterLaunchFailure
            )
        }

        if case .didNotRun(_, let launchPreflightFailure?, _) = result {
            if case .previewUnavailable = launchPreflightFailure {
                do {
                    try runStore.discardUnstarted(run)
                    return .completed(ChildRun(
                        child: SetRunChild(runId: run.runId, kind: kind, destId: destination.id, status: .skipped),
                        outcome: nil,
                        preflightFailure: launchPreflightFailure,
                        infrastructureFailure: nil
                    ))
                } catch {
                    logWarning("BackupEngine: could not discard unavailable launch preflight run \(run.runId): \(error)")
                }
            }
            let infrastructureFailure = finish(
                run,
                status: .failed,
                errorSummary: launchPreflightFailure.message
            )
            return .completed(ChildRun(
                child: SetRunChild(runId: run.runId, kind: kind, destId: destination.id, status: .failed),
                outcome: nil,
                preflightFailure: launchPreflightFailure,
                infrastructureFailure: infrastructureFailure.map { ChildInfrastructureFailure($0) }
            ))
        }

        var status: RunStatus
        var errorSummary: String?
        var stats: BackupSummary?
        var exitCode: Int32?

        var auditFailureReason: RunAuditFailureReason? = nil
        switch result {
        case .didNotRun(let reason, _, let operationMayHaveRun):
            status = .failed
            if operationMayHaveRun, destructiveLaunchState.wasAuthorized {
                _ = await settleOutcome?(nil)
                auditFailureReason = .repositoryOutcomeUnknown
                errorSummary = "operation_completed_audit_failed — repository outcome unknown: \(reason)"
            } else {
                errorSummary = reason
            }
        case .ranToCompletion(let outcome):
            exitCode = outcome.exitCode
            stats = Self.summary(in: outcome.messages)
            switch outcome.status {
            case .success:
                if downgradeSuccessToWarning?(outcome) == true {
                    status = .warning
                    errorSummary = "Some items could not be restored; see the run log."
                } else {
                    status = .success
                }
            case .warningIncompleteRead:
                status = .warning
                errorSummary = outcome.status.userFacingMessage
            case .successUnverified where kind == .purge:
                // A destructive rewrite whose transcript was cut (#150): the
                // rewrite mapping that proves which snapshots now exist is
                // not there, so the outcome is indeterminate. This is the
                // same audit failure as an unparseable rewrite summary.
                status = .failed
                auditFailureReason = .repositoryOutcomeUnknown
                errorSummary = "operation_completed_audit_failed — purge transcript is incomplete"
            case .successUnverified:
                // Exit 0 is real, so this is not a failure; but the
                // transcript cannot vouch for the run (#150).
                status = .warning
                errorSummary = outcome.status.userFacingMessage
            case .fatal, .repoDoesNotExist, .repoLocked, .wrongPassword, .other:
                // Enumerated (no `default`) so a new `ResticExitClass` case
                // must decide its run status here rather than silently
                // recording `.failed`.
                status = .failed
                errorSummary = outcome.status.userFacingMessage
            }
            // Until confirmed, a copy that ran on an earlier choice is taken to
            // have left some behind, also when restic's own answer is a
            // warning. A failed one is like any failed copy: a broken mirror
            // must not stop the primary's retention for good.
            leftSnapshotsBehind = confirm != nil && status != .failed
            if status == .success, let confirm {
                switch await confirm() {
                case .complete:
                    leftSnapshotsBehind = false
                case .doubtful(let reason):
                    status = .warning
                    errorSummary = reason
                    logWriter?.appendLine(reason)
                case .overtaken(let reason, let seen):
                    primaryContent = seen
                    logWriter?.appendLine(reason)
                }
            }
            if let settleOutcome {
                (status, errorSummary) = await settleOutcome(outcome)
                if let errorSummary { logWriter?.appendLine(errorSummary) }
            }
        }

        let rewrites: [String: String]?
        if status == .success, case .ranToCompletion(let outcome) = result {
            rewrites = purgeSnapshotRewrites?(outcome)
        } else {
            rewrites = nil
        }
        if kind == .purge, status == .success, rewrites == nil {
            // A successful exit with an incomplete rewrite transcript does
            // not prove which launch-authorized snapshots now exist. Keep a
            // durable indeterminate audit failure so neither watermark
            // recovery nor a second destructive launch can guess.
            status = .failed
            auditFailureReason = .repositoryOutcomeUnknown
            errorSummary = "operation_completed_audit_failed — purge rewrite mapping is incomplete"
        }
        let infrastructureFailure = finish(
            run,
            status: status,
            stats: stats,
            errorSummary: errorSummary,
            resticExitCode: exitCode,
            purgeSnapshotRewrites: rewrites,
            auditFailureReason: auditFailureReason,
            launchWasAuthorized: destructiveLaunchState.wasAuthorized
        )
        let auditCondition = auditFailureReason.map { reason in
            "operation_completed_audit_failed — destructive run \(run.runId) has unresolved \(reason.rawValue) audit evidence"
        }
        let childInfrastructureFailure = (infrastructureFailure ?? auditCondition).map {
            ChildInfrastructureFailure(
                $0,
                auditRunId: kind.isDestructive ? run.runId : nil
            )
        }
        let executionPreflightFailure: PreflightFailure?
        if case .didNotRun(let reason, let preflightFailure, let operationMayHaveRun) = result,
           !operationMayHaveRun {
            executionPreflightFailure = preflightFailure ?? .reason(reason)
        } else {
            executionPreflightFailure = nil
        }
        return .completed(ChildRun(
            child: SetRunChild(runId: run.runId, kind: kind, destId: destination.id, status: status),
            outcome: result.outcome,
            preflightFailure: executionPreflightFailure,
            infrastructureFailure: childInfrastructureFailure,
            leftSnapshotsBehind: leftSnapshotsBehind,
            primaryContent: primaryContent
        ))
    }

    /// The outcome of spawning (or failing to spawn) one restic child.
    private enum ExecuteResult {
        case ranToCompletion(ResticOutcome)
        /// restic produced no outcome at all (launch failure, timeout,
        /// secret read failure mid-run, cancellation).
        case didNotRun(
            reason: String,
            preflightFailure: PreflightFailure? = nil,
            operationMayHaveRun: Bool = false
        )

        var outcome: ResticOutcome? {
            if case .ranToCompletion(let outcome) = self { return outcome }
            return nil
        }
    }

    /// Spawns restic, streaming every raw stdout/stderr line into the run log
    /// **before** any parsing decision (safety invariant 4), and applies the
    /// exit-11 protocol from `docs/restic-cli.md` §Stale locks: run
    /// `restic unlock` (which removes only locks held by dead processes, so
    /// it is safe to run automatically), then retry the command exactly once.
    private func execute(
        _ command: ResticCommand,
        invocation: ResticInvocation,
        logWriter: LogWriter?,
        reporter: ProgressReporter?,
        launchPreflight: (@Sendable () async throws -> Void)? = nil,
        beforeLaunch: (@Sendable () throws -> Void)? = nil,
        auditBeforeLaunch: (@Sendable () throws -> Void)? = nil,
        afterLaunchFailure: (@Sendable () -> Void)? = nil
    ) async -> ExecuteResult {
        let first = await spawn(
            command,
            invocation: invocation,
            logWriter: logWriter,
            reporter: reporter,
            launchPreflight: launchPreflight,
            beforeLaunch: beforeLaunch,
            auditBeforeLaunch: auditBeforeLaunch,
            afterLaunchFailure: afterLaunchFailure
        )
        guard case .ranToCompletion(let outcome) = first, outcome.status == .repoLocked else {
            return first
        }

        logWriter?.appendLine(
            "restic reported the repository as locked (exit 11); "
                + "running `unlock` to remove stale locks, then retrying once"
        )
        _ = await spawn(
            .unlock(repo: invocation.destination.repoURL),
            invocation: ResticInvocation(
                destination: invocation.destination,
                destinationSecretEnv: invocation.destinationSecretEnv,
                resticPathOverride: invocation.resticPathOverride,
                expectedExecutableIdentity: invocation.expectedExecutableIdentity
            ),
            logWriter: logWriter,
            reporter: nil
        )
        logWriter?.appendLine("retrying after unlock (attempt 2 of 2)")
        return await spawn(
            command,
            invocation: invocation,
            logWriter: logWriter,
            reporter: reporter,
            launchPreflight: launchPreflight
        )
    }

    private func spawn(
        _ command: ResticCommand,
        invocation: ResticInvocation,
        logWriter: LogWriter?,
        reporter: ProgressReporter?,
        launchPreflight: (@Sendable () async throws -> Void)? = nil,
        beforeLaunch: (@Sendable () throws -> Void)? = nil,
        auditBeforeLaunch: (@Sendable () throws -> Void)? = nil,
        afterLaunchFailure: (@Sendable () -> Void)? = nil
    ) async -> ExecuteResult {
        do {
            let outcome = try await restic.run(
                command,
                for: invocation,
                onLine: { message in
                    guard let reporter, case .status(let status) = message else { return }
                    reporter.record(status)
                },
                onRawLine: { line in
                    logWriter?.appendLine(line)
                },
                launchPreflight: launchPreflight,
                beforeLaunch: beforeLaunch,
                auditBeforeLaunch: auditBeforeLaunch,
                afterLaunchFailure: afterLaunchFailure
            )
            return .ranToCompletion(outcome)
        } catch let error as PreviewTokenError {
            let failure = Self.preflightFailure(for: error)
            logWriter?.appendLine("restic did not run: \(failure.message)")
            return .didNotRun(reason: failure.message, preflightFailure: failure)
        } catch let error as ResticRunnerError {
            logWriter?.appendLine("restic did not run: \(error.description)")
            if let secretError = postPreflightSecretError(error) {
                return .didNotRun(reason: secretError.message, preflightFailure: secretError.preflightFailure)
            }
            return .didNotRun(
                reason: error.userFacingMessage,
                operationMayHaveRun: error == .timedOut
            )
        } catch let error as PostPreflightSecretError {
            // The launch revalidation's query saw it (#152); already recorded.
            logWriter?.appendLine("restic did not run: \(error.message)")
            return .didNotRun(reason: error.message, preflightFailure: error.preflightFailure)
        } catch let error as CopyRefusal {
            logWriter?.appendLine(error.message)
            return .didNotRun(reason: error.message, preflightFailure: .reason(error.message))
        } catch let error as RetentionLaunchRefusal {
            logWriter?.appendLine("restic did not run: \(error.message)")
            return .didNotRun(reason: error.message, preflightFailure: .reason(error.message))
        } catch let error as PurgeApplyError {
            logWriter?.appendLine("restic did not run: \(error)")
            if case .infrastructureFailure(let reason, let operationMayHaveRun) = error {
                return .didNotRun(reason: reason, operationMayHaveRun: operationMayHaveRun)
            }
            return .didNotRun(reason: "purge launch preflight failed — \(error)")
        } catch {
            logWriter?.appendLine("restic did not run: \(error)")
            return .didNotRun(
                reason: "The operation did not complete. Open the run log for details.",
                operationMayHaveRun: true
            )
        }
    }

    private func spawnRemote(
        _ command: RemoteResticCommand,
        destination: Destination,
        logWriter: LogWriter?,
        beforeLaunch: (@Sendable () throws -> Void)? = nil,
        auditBeforeLaunch: (@Sendable () throws -> Void)? = nil,
        afterLaunchFailure: (@Sendable () -> Void)? = nil
    ) async -> ExecuteResult {
        do {
            return .ranToCompletion(try await restic.runRemoteMaintenance(
                command,
                destination: destination,
                onRawLine: { logWriter?.appendLine($0) },
                beforeLaunch: beforeLaunch,
                auditBeforeLaunch: auditBeforeLaunch,
                afterLaunchFailure: afterLaunchFailure
            ))
        } catch let error as PreviewTokenError {
            let failure = Self.preflightFailure(for: error)
            logWriter?.appendLine("remote maintenance did not run: \(failure.message)")
            return .didNotRun(reason: failure.message, preflightFailure: failure)
        } catch let error as ResticRunnerError {
            logWriter?.appendLine("remote maintenance did not run: \(error.description)")
            if let secretError = postPreflightSecretError(error) {
                return .didNotRun(reason: secretError.message, preflightFailure: secretError.preflightFailure)
            }
            return .didNotRun(
                reason: error.userFacingMessage,
                operationMayHaveRun: error == .timedOut
            )
        } catch {
            logWriter?.appendLine("remote maintenance did not run")
            return .didNotRun(
                reason: "Remote maintenance could not start. Check SSH and the remote restic installation.",
                operationMayHaveRun: true
            )
        }
    }

    // MARK: - Run-record helpers

    private func finish(
        _ run: ActiveRun,
        status: RunStatus,
        stats: BackupSummary? = nil,
        errorSummary: String? = nil,
        resticExitCode: Int32? = nil,
        purgeSnapshotRewrites: [String: String]? = nil,
        auditFailureReason: RunAuditFailureReason? = nil,
        launchWasAuthorized: Bool = false
    ) -> String? {
        do {
            try runStore.finish(
                run,
                status: status,
                stats: stats,
                errorSummary: errorSummary,
                resticExitCode: resticExitCode,
                purgeSnapshotRewrites: purgeSnapshotRewrites,
                auditFailureReason: auditFailureReason
            )
            return nil
        } catch {
            let prefix = run.kind.isDestructive && launchWasAuthorized
                ? "operation_completed_audit_failed — "
                : "run history unusable — "
            let reason = prefix + "could not commit terminal audit evidence for run \(run.runId): \(error)"
            logWarning("BackupEngine: \(reason)")
            return reason
        }
    }

    /// Only fixed messages go to history. An offline reason can otherwise
    /// contain arbitrary process diagnostics or names from a local path.
    @discardableResult
    private func recordMissedCopy(
        _ probe: RepoProbeResult, setId: UUID, mirror: Destination, trigger: RunTrigger, groupId: String?
    ) throws -> String {
        let detail: String
        switch probe {
        case .offline("timed out"): detail = "connection timed out"
        case .offline("volume not mounted"): detail = "volume not mounted"
        case .offline("repository path does not exist"): detail = "repository path does not exist"
        case .error(.fatal): detail = "repository probe failed"
        case .error(let code): detail = code.userFacingMessage
        case .needsAttention(.cloudRepositoryNotHydrated, _): detail = "download the repository files first"
        case .needsAttention: detail = "check the mirror credentials"
        default: detail = "destination unavailable"
        }
        let reason = "Mirror copy skipped: " + detail
        logWarning("BackupEngine: \(reason)")
        let run = try runStore.begin(kind: .copy, setId: setId, destId: mirror.id, trigger: trigger, groupId: groupId)
        try runStore.finish(run, status: .skipped, errorSummary: reason)
        try stateStore.updateRepoStatus(destId: mirror.id) { $0.missedCopyReason = reason }
        return reason
    }

    public enum MirrorRetryResult: Equatable, Sendable {
        case current, copied, busy, failed(String)
    }

    /// Copy only the missing content of one enabled mirror. The helper resolves
    /// the scheduling view again under the set lock, at launch and on completion.
    /// This path never calls runSet, advances its clock or runs retention.
    public func retryMirror(set: BackupSet, destinationId: UUID,
                            currentSet: @escaping @Sendable () throws -> BackupSet?) async -> MirrorRetryResult {
        guard let primary = set.destinations.first(where: \.isPrimary),
              let mirror = set.destinations.first(where: { $0.id == destinationId && !$0.isPrimary }),
              let configured = config.sets.first(where: { $0.id == set.id }),
              configured.destinations.contains(primary), configured.destinations.contains(mirror)
        else { return .failed("Choose an enabled mirror of this set.") }

        let (lock, acquisition) = acquireSetLock(setId: set.id)
        switch acquisition {
        case .acquired: break
        case .busy: return .busy
        case .failed(let error): return .failed("Backup set lock unavailable: \(error)")
        }
        defer { lock.release() }
        let changed = "The backup set changed. Reload the configuration before retrying."
        @Sendable func checkSet() throws {
            guard try currentSet() == set else { throw CopyRefusal(message: changed) }
            for dest in [primary, mirror] {
                guard try self.pendingPurgePatterns(setId: set.id, set: set, destinationId: dest.id).isEmpty else {
                    throw CopyRefusal(message: "A purge is pending. Run a normal backup first.")
                }
            }
        }
        do {
            try checkSet()
            guard let executable = restic.maintenanceExecutable() else {
                return .failed("Cannot verify the restic executable.")
            }
            // Capture both sides once. A later comparison can refuse a
            // changed store, but must never supply the child's credentials.
            let sourceSecrets = try await restic.maintenanceSecretEnvironment(for: primary)
            let targetSecrets = try await restic.maintenanceSecretEnvironment(for: mirror)
            let sourceSettings = primary.nonSecretEnv.merging(sourceSecrets) { _, secret in secret }
            let targetSettings = mirror.nonSecretEnv.merging(targetSecrets) { _, secret in secret }
            // restic has one environment for both repositories. Only the
            // host selector has its own rule (mirror wins, then use IDs).
            for (key, value) in sourceSettings where key != "RESTIC_HOST" {
                if let other = targetSettings[key], other != value {
                    return .failed("The primary and mirror require conflicting environment settings.")
                }
            }
            let combined = sourceSettings.merging(targetSettings) { _, target in target }
            try await readOnlySecretPreflight(primary)
            try await readOnlyProbe(primary, destinationSecretEnv: sourceSecrets, expectedExecutableIdentity: executable.identity)
            // Recheck both stored credentials before clearing a mirror warning.
            // The probe and copy still use the captured environment.
            try await readOnlySecretPreflight(mirror)
            let (probe, _) = await probeDestination(
                mirror, destinationSecretEnv: targetSecrets, expectedExecutableIdentity: executable.identity
            )
            record(probe: probe, for: mirror)
            guard probe == .reachable else {
                let reason = try recordMissedCopy(probe, setId: set.id, mirror: mirror, trigger: .manual, groupId: nil)
                return .failed(reason)
            }
            let copy = ResticInvocation(
                destination: mirror, fromDestination: primary, destinationSecretEnv: targetSecrets,
                fromDestinationSecretEnv: sourceSecrets, expectedExecutableIdentity: executable.identity
            )
            let environment = try await restic.environment(for: copy)
            let host = environment["RESTIC_HOST"].flatMap { $0.isEmpty ? nil : $0 }

            // An ordinary snapshot listing may omit unreadable snapshots. Use
            // the independent storage inventory too, as for a mirror proof.
            @Sendable func read(_ destination: Destination, forLaunch: Bool = false) async throws -> RepositoryEvidence {
                let own = destination.isPrimary ? sourceSecrets : targetSecrets
                return try await self.repositoryEvidence(ResticInvocation(
                    destination: destination, destinationSecretEnv: forLaunch ? combined : own,
                    expectedExecutableIdentity: executable.identity, ignoresHostFilter: true
                ))
            }
            let source = try await read(primary)
            let target = try await read(mirror)
            guard source.repositoryId != target.repositoryId else {
                return .failed("The primary and mirror have the same repository ID.")
            }
            let candidates = MirrorCopySelection.candidates(requested: [], host: host, primary: source.snapshots)
            guard !candidates.isEmpty else {
                return .failed("No primary snapshots are eligible. Check the repository and RESTIC_HOST.")
            }
            let held = Set(target.snapshots.map(\.content))
            let missing = candidates.filter { !held.contains($0.content) }.map(\.id)
            guard missing.count <= ResticCommand.maximumSnapshotIDs else {
                return .failed("Too many snapshots for a bounded retry. Run a normal backup instead.")
            }
            @Sendable func unchanged() async throws {
                guard try await self.restic.maintenanceSecretEnvironment(for: primary) == sourceSecrets,
                      try await self.restic.maintenanceSecretEnvironment(for: mirror) == targetSecrets else {
                    throw CopyRefusal(message: "The copy environment changed. Try again.")
                }
                try checkSet()
            }
            if missing.isEmpty {
                try await unchanged()
                try saveSync(mirror)
                return .current
            }

            // Never issue an unbounded copy. A new snapshot must not be
            // smuggled into this generation or silently counted as mirrored.
            let command = ResticCommand.copy(toRepo: mirror.repoURL, fromRepo: primary.repoURL, snapshotIDs: missing)
            defer { try? stateStore.clearCurrentRun(setId: set.id) }
            let result = await performChild(
                kind: .copy, setId: set.id, destination: mirror, trigger: .manual, groupId: nil,
                phase: "copying-\(mirror.id.uuidString)", command: command, invocation: copy, streamProgress: false,
                chooseCommand: {
                    .run(command, copy, confirm: {
                        do {
                            let latest = try await read(primary)
                            let copied = try await read(mirror)
                            try await unchanged()
                            let now = MirrorCopySelection.candidates(requested: [], host: host, primary: latest.snapshots)
                            guard latest.repositoryId == source.repositoryId, copied.repositoryId == target.repositoryId,
                                  !now.isEmpty, MirrorCopySelection.afterCopy(
                                    considered: Set(candidates.map(\.content)), primary: now, mirror: copied.snapshots
                                  ) == .complete else {
                                return .doubtful("The mirror could not be confirmed current after the retry.")
                            }
                            return .complete
                        } catch {
                            return .doubtful("Could not verify both repositories after the retry.")
                        }
                    })
                },
                launchPreflight: {
                    // An otherwise disjoint variable from the other side
                    // can change the account selected by a backend. Require
                    // the combined copy settings to reach the same IDs.
                    let latest = try await read(primary, forLaunch: true)
                    let current = try await read(mirror, forLaunch: true)
                    guard latest.repositoryId == source.repositoryId, current.repositoryId == target.repositoryId,
                          Set(latest.snapshots.map(\.id)) == Set(source.snapshots.map(\.id)),
                          Set(current.snapshots.map(\.id)) == Set(target.snapshots.map(\.id)) else {
                        throw CopyRefusal(message: "A repository changed before the copy. Try again.")
                    }
                    try await unchanged()
                }
            )
            switch result {
            case .deferred(let reason): return .failed(reason)
            case .infrastructureFailure(let failure): return .failed(failure.reason)
            case .completed(let child):
                if let failure = child.infrastructureFailureReason { return .failed(failure) }
                guard child.child.status == .success, !child.leftSnapshotsBehind else {
                    return .failed("Mirror retry could not confirm a complete copy. See the run log.")
                }
                try saveSync(mirror)
                return .copied
            }
        } catch let error as CopyRefusal {
            return .failed(error.message)
        } catch {
            return .failed("Cannot verify this set and both repositories. Check their status before retrying.")
        }
    }

    private struct CopyRefusal: Error, Sendable {
        let message: String
    }

    /// Writes exactly one `.skipped` index record — the "another run for
    /// this set is already in flight" case (`docs/scheduling.md` §Locking).
    private func recordSkipped(kind: RunKind, setId: UUID, destId: UUID, trigger: RunTrigger) {
        do {
            let run = try runStore.begin(kind: kind, setId: setId, destId: destId, trigger: trigger)
            try runStore.finish(
                run,
                status: .skipped,
                errorSummary: "another operation for this backup set is already running"
            )
        } catch {
            logWarning("BackupEngine: could not record the skipped run: \(error)")
        }
    }

    // MARK: - State helpers

    /// `locks/set-<setId>.lock`, plus the answer to whether we hold it.
    ///
    /// Directory creation is part of acquisition, not a best-effort
    /// preamble to it. It used to be logged and stepped over, which left the
    /// caller to interpret the `false` that followed — and every caller read
    /// that `false` as contention, so an uncreatable `locks/` skipped every
    /// run of every set forever while each process still exited 0. A
    /// directory that cannot be created is now a ``LockAcquireResult/failed``
    /// like any other, carrying the reason (#110).
    private func acquireSetLock(setId: UUID) -> (lock: FileLock, result: LockAcquireResult) {
        // Leased to every subprocess while held, so a set lock outlives a
        // helper killed mid-run instead of letting the next tick overlap the
        // surviving restic (#114).
        let lock = FileLock(path: paths.setLockFile(setId: setId), trustedRoot: paths.root, leaseToChildren: true)
        do {
            try paths.ensureDirectories()
        } catch {
            return (lock, .failed(LockFailure(
                path: paths.locksDir.path,
                operation: "create data directories",
                errnoValue: 0,
                underlying: "\(error)"
            )))
        }
        return (lock, lock.acquire())
    }

    /// Writes one `.failed` index record for an operation that could not
    /// even start because its lock was unusable.
    ///
    /// Deliberately `.failed`, not `.skipped`. `.skipped` is the benign
    /// "someone else is running" record, and `HealthDerivation` does not
    /// count it — recording an environment fault that way is how a machine
    /// that cannot back up at all goes on reporting healthy. `.failed` sets
    /// `SetHealth.lastRunFailed`, which is what turns the menu bar yellow
    /// and makes `status --json` exit 1.
    ///
    /// Best effort by necessity: the fault that broke the lock is quite
    /// likely to break this write too, which is why it is not the only
    /// mechanism — `status` probes the lock directory live, and `tick` exits
    /// non-zero (#110).
    private func recordLockFailure(
        kind: RunKind,
        setId: UUID,
        destId: UUID,
        trigger: RunTrigger,
        failure: LockFailure
    ) {
        recordInfrastructureFailure(
            kind: kind,
            setId: setId,
            destId: destId,
            trigger: trigger,
            reason: "could not acquire the backup-set lock — \(failure)"
        )
    }

    private func recordInfrastructureFailure(
        kind: RunKind,
        setId: UUID,
        destId: UUID,
        trigger: RunTrigger,
        reason: String
    ) {
        logWarning("BackupEngine: \(reason)")
        do {
            let run = try runStore.begin(kind: kind, setId: setId, destId: destId, trigger: trigger)
            try runStore.finish(
                run,
                status: .failed,
                errorSummary: reason
            )
        } catch {
            logWarning("BackupEngine: could not record the infrastructure failure: \(error)")
        }
    }

    private func progressReporter(setId: UUID, run: ActiveRun, phase: String) -> ProgressReporter {
        ProgressReporter(
            stateStore: stateStore,
            setId: setId,
            runId: run.runId,
            kind: run.kind,
            phase: phase,
            now: now,
            uptime: uptime,
            heartbeatInterval: Self.currentRunHeartbeatInterval
        )
    }

    @discardableResult
    private func updateScheduleState(
        setId: UUID,
        mutate: (inout SetScheduleState) -> Void
    ) throws -> ScheduleState {
        try stateStore.updateScheduleState(setId: setId, mutate: mutate)
    }

    /// Takes back an attempt stamp when a secret problem seen after the
    /// pre-flight (#152) stopped the run before restic launched (#170). The
    /// pre-flight would have refused without stamping, and the next tick
    /// retries; a stamp left behind would hold that retry off for the whole
    /// interval (seven days for a check) although nothing was attempted.
    /// A run where restic did launch keeps its stamp, whatever it exited.
    /// Only for what ``preflightWouldRefuse(_:)`` covers.
    ///
    /// Called under the set lock, which every writer of the two attempt
    /// stamps holds, so the stamp being replaced is this run's own.
    /// Returns why, when the state cannot be written: the stamp then stays
    /// and holds the retry off, so the caller reports an infrastructure
    /// failure rather than a refusal that the next tick retries.
    private func withdrawAttempt(
        setId: UUID,
        _ stamp: WritableKeyPath<SetScheduleState, Date?>,
        restoring prior: Date?
    ) -> String? {
        do {
            _ = try updateScheduleState(setId: setId) { $0[keyPath: stamp] = prior }
            return nil
        } catch {
            let reason = "the attempt stamp could not be taken back, so the retry waits for "
                + "the next scheduled attempt — schedule state unusable — \(error)"
            logWarning("BackupEngine: \(reason)")
            return reason
        }
    }

    /// Advances the purge-exclusion watermark only after the matching
    /// repository rewrite succeeded. Existing snapshots are never inferred
    /// from this state; it merely prevents a newly added exclusion from
    /// running again on every scheduled backup.
    private func markPurgePatternsApplied(
        setId: UUID,
        destinationId: UUID,
        patterns: [String],
        operationMayHaveRun: Bool,
        scheduleStateLease: LockedScheduleState
    ) throws {
        do {
            _ = try scheduleStateLease.update(setId: setId) { state in
                var applied = state.appliedPurgeExcludes[destinationId] ?? []
                for pattern in patterns where !applied.contains(pattern) {
                    applied.append(pattern)
                }
                state.appliedPurgeExcludes[destinationId] = applied
            }
        } catch {
            throw PurgeApplyError.infrastructureFailure(
                reason: "could not persist the purge watermark — \(error)",
                operationMayHaveRun: operationMayHaveRun
            )
        }
    }

    private static func purgeInfrastructureFailureReason(_ error: Error) -> String? {
        guard let error = error as? PurgeApplyError else { return nil }
        switch error {
        case .lockUnusable(let detail):
            return detail
        case .infrastructureFailure(let reason, _):
            return reason
        case .auditFailure(let reason, _, _):
            return reason
        case .token(.storeUnusable(let detail)):
            return "preview-token store unusable — \(detail)"
        case .token(.unavailable), .token(.unknown), .token(.expired),
             .token(.alreadyUsed), .tokenDoesNotMatchCurrentPlan, .busy,
             .destinationOffline, .unavailable, .secretRefused,
             .resticUnavailable, .snapshotsHidden:
            // Refusals and transient conditions, not broken infrastructure.
            // Enumerated (no `default`) so a new `PurgeApplyError` or
            // `PreviewTokenError` case must decide whether it is an
            // infrastructure fault instead of silently reading as "not one".
            return nil
        }
    }

    private func updateRepoStatus(destId: UUID, mutate: (inout RepoStatus) -> Void) {
        do {
            try stateStore.updateRepoStatus(destId: destId, mutate: mutate)
        } catch {
            logWarning("BackupEngine: could not update repo status for destination \(destId): \(error)")
        }
    }

    /// Records a probe result. Reachability is written for every destination
    /// we probe — including the primary — so the UI's badges reflect the
    /// most recent evidence rather than only the 30-minute tick re-probe.
    private func record(probe: RepoProbeResult, for destination: Destination) {
        updateRepoStatus(destId: destination.id) { status in
            status.record(probe: probe, at: self.now())
        }
    }

    /// `lastSyncedAt` = end of the last successful `backup` (primary) or
    /// `copy` (secondary), per `docs/data-model.md` §repo-status.
    private func markSynced(_ destination: Destination) {
        do {
            try saveSync(destination)
        } catch {
            logWarning("BackupEngine: could not save sync status for destination \(destination.id): \(error)")
        }
    }

    private func saveSync(_ destination: Destination) throws {
        try stateStore.updateRepoStatus(destId: destination.id) { status in
            // restic just ran against this repository, past the runner's own
            // online-only check, so it answered as a reachable probe would.
            status.record(probe: .reachable, at: self.now())
            status.lastSyncedAt = self.now()
            status.missedCopyReason = nil
        }
    }

    // MARK: - Small pure helpers

    /// Group outcome = worst child status (`failed` > `warning` > `success` >
    /// `skipped`). An empty list is `.success` (nothing failed).
    static func worstStatus(_ statuses: [RunStatus]) -> RunStatus {
        func rank(_ status: RunStatus) -> Int {
            switch status {
            case .failed: return 4
            case .running: return 3
            case .warning: return 2
            case .success: return 1
            case .skipped: return 0
            }
        }
        return statuses.max(by: { rank($0) < rank($1) }) ?? .success
    }

    /// Throttle predicate for `current-run` progress writes: at most one
    /// write per ``progressWriteInterval``. A clock that moved backwards
    /// (negative elapsed) writes immediately rather than stalling progress
    /// until the clock catches up.
    static func shouldWriteProgress(
        lastWriteAt: Date?,
        now: Date,
        minimumInterval: TimeInterval = progressWriteInterval
    ) -> Bool {
        guard let lastWriteAt else { return true }
        let elapsed = now.timeIntervalSince(lastWriteAt)
        return elapsed >= minimumInterval || elapsed < 0
    }

    /// The last `summary` message in a stream, if any (only `backup` emits
    /// one; `RunStore` persists it as `RunMetadata.stats`).
    static func summary(in messages: [ResticMessage]) -> BackupSummary? {
        for message in messages.reversed() {
            if case .summary(let summary) = message { return summary }
        }
        return nil
    }

    /// restic's per-item `{"message_type":"error", …}` lines decode to
    /// `.unparsed` (the decoder tolerates unknown types by design), so they
    /// are detected on the raw line — used to downgrade a successful restore
    /// to `.warning` per `docs/restic-cli.md` §restore.
    static func containsErrorMessage(_ messages: [ResticMessage]) -> Bool {
        for message in messages {
            guard case .unparsed(let line) = message else { continue }
            if line.replacingOccurrences(of: " ", with: "").contains("\"message_type\":\"error\"") {
                return true
            }
        }
        return false
    }

    private func describe(_ probe: RepoProbeResult) -> String {
        switch probe {
        case .reachable:
            return "reachable"
        case .offline(let reason):
            return reason
        case .error(let exitClass):
            return exitClass.userFacingMessage
        case .needsAttention(_, let reason):
            return reason
        }
    }

    private func sourcePaths(for set: BackupSet) -> Set<String> {
        if let known = purgeSourcePaths[set.id] {
            return known
        }
        var paths = Set(set.sources)
        if let machines = set.machines {
            for override in machines.values {
                paths.formUnion(override.sources ?? [])
            }
        }
        return paths
    }

    private func hostnames(for set: BackupSet) -> Set<String> {
        if let known = purgeHostnames[set.id], !known.isEmpty {
            return known
        }
        var names = Set<String>()
        if let machines = set.machines {
            names.formUnion(machines.keys)
        }
        // The engine's own `machineId` — which honours machine.json and
        // `RESTIC_STATION_MACHINE_ID` — plus the kernel hostname restic
        // actually records. `MachineIdentity.generate()` was neither: it
        // re-derived a slug from `ProcessInfo.hostName`, ignoring the
        // override and missing the name in the snapshots.
        names.formUnion(MachineIdentity.localHostnameSlugs(machineId: machineId))
        return names
    }

    /// How the engine names the secret store in its user-visible log lines
    /// and in `.retryable` reasons.
    ///
    /// Taken from the store actually in use, not from the host OS: a macOS
    /// host running `RESTIC_STATION_SECRET_BACKEND=file` must not be told its
    /// login keychain is the problem. The keychain wording is byte-for-byte
    /// what it was before the `SecretStore` abstraction landed.
    private var secretStoreDescription: String {
        secrets.backend.displayName
    }

    /// Pre-flight for the directly requested operations (manual prune,
    /// restore, init-secondary). A transient failure is the retryable
    /// `.skipped` it always was; a permanent one is `.secretRefused`, which
    /// the helper publishes with the store's own repair text instead of
    /// "try again" (#95).
    private func manualSecretPreflight(for destinations: [Destination]) async -> ManualRunOutcome? {
        guard let refusal = await secretStoreRefusal(for: destinations) else { return nil }
        guard let attention = DestinationAttention(refusal.error) else { return .skipped }
        return .secretRefused(
            attention: attention,
            destinationId: refusal.destination.id,
            detail: refusal.error.description
        )
    }

    /// The `.misconfigured` reason for a permanent secret refusal: which
    /// destination, what is wrong, and the repair.
    static func secretRefusalReason(
        attention: DestinationAttention,
        destination: Destination,
        error: SecretStoreError
    ) -> String {
        switch attention {
        case .secretNotConfigured:
            return "no password is stored for destination \"\(destination.label)\" — "
                + "store it with `\(DestinationAttention.secretSetCommand(destId: destination.id))` or in the app"
        case .secretStoreUnusable:
            return "the secrets for destination \"\(destination.label)\" cannot be read: \(error.description)"
        case .cloudRepositoryNotHydrated:
            return "the repository for destination \"\(destination.label)\" has files that are not downloaded: "
                + "\(error.description) — \(DestinationAttention.hydrationRepair)"
        }
    }

    /// The engine's secret pre-flight: the first destination whose secrets
    /// cannot be produced, with the failure, or `nil` if every read
    /// succeeded.
    ///
    /// Reads the password and — unless `readingEnvironment` is `false` —
    /// the secret environment, because every local restic launch passes
    /// that environment: a good password beside an unparseable
    /// `<uuid>-env` blob must be refused here as `storeUnusable`, not
    /// surface later as a generic restic failure (#95). Remote maintenance
    /// reads only the password and spawns with no environment, so it opts
    /// out.
    ///
    /// Also keeps `state/secret-attention-<destId>.json` true: a permanent
    /// refusal records it, a destination whose reads succeeded clears it.
    /// Transient failures leave it alone. Both writes are best-effort — the
    /// pre-flight's answer does not depend on them.
    ///
    /// Returned typed, and paired with the destination, so a caller can
    /// tell a permanent refusal from a locked keychain and name the
    /// destination the repair applies to.
    private func secretStoreRefusal(
        for destinations: [Destination],
        readingEnvironment: Bool = true
    ) async -> (destination: Destination, error: SecretStoreError)? {
        for destination in destinations {
            do {
                _ = try await secrets.password(destId: destination.id)
                if readingEnvironment {
                    _ = try await secrets.secretEnv(destId: destination.id)
                }
                clearSecretAttention(for: destination, environmentValidated: readingEnvironment)
            } catch let error as SecretStoreError {
                // Exhaustive, no `default:` — a new `SecretStoreError` case
                // must be judged here rather than inheriting the retryable
                // reading by omission (#96).
                switch error {
                case .storeUnusable(let detail):
                    logWarning(
                        "BackupEngine: \(secretStoreDescription) refused to be read for destination "
                            + "\"\(destination.label)\" — \(detail)"
                    )
                case .itemNotFound:
                    logWarning(
                        "BackupEngine: no password is stored for destination \"\(destination.label)\" "
                            + "— skipping, nothing recorded; the set needs attention"
                    )
                case .backendFailed, .lockUnusable:
                    logWarning(
                        "BackupEngine: \(secretStoreDescription) could not be read for destination "
                            + "\"\(destination.label)\" — skipping (retryable, nothing recorded)"
                    )
                }
                if let attention = DestinationAttention(error) {
                    recordSecretAttention(attention, error: error, for: destination)
                }
                return (destination, error)
            } catch {
                logWarning(
                    "BackupEngine: \(secretStoreDescription) could not be read for destination "
                        + "\"\(destination.label)\" — skipping (retryable, nothing recorded)"
                )
                // Not a `SecretStoreError`: transient is the safe direction
                // for the unknown, matching `ResticRunner`'s pre-flight.
                return (destination, .backendFailed("\(error)"))
            }
        }
        return nil
    }

    private func recordSecretAttention(
        _ attention: DestinationAttention,
        error: SecretStoreError,
        for destination: Destination
    ) {
        guard let (set, _) = locate(destId: destination.id) else { return }
        do {
            try stateStore.recordSecretAttention(SecretAttentionRecord(
                destId: destination.id,
                setId: set.id,
                attention: attention,
                detail: error.description,
                detectedAt: now()
            ))
        } catch {
            logWarning("BackupEngine: could not record the secret problem for \"\(destination.label)\": \(error)")
        }
    }

    /// The one place a secret-store error seen *after* the pre-flight is
    /// classified and recorded (#152). Every catch of a runner error and
    /// every probe (``probeDestination``) comes through here, so each
    /// publishes and records what the pre-flight would have; nil for an
    /// error that is not a secret or hydration problem.
    private func postPreflightSecretError(_ error: any Error) -> PostPreflightSecretError? {
        guard let runnerError = error as? ResticRunnerError,
              let equivalent = runnerError.preflightEquivalent else { return nil }
        recordPostPreflight(equivalent, message: runnerError.userFacingMessage)
        return PostPreflightSecretError(equivalent: equivalent, message: runnerError.userFacingMessage)
    }

    /// A probe as the engine sees it: the result, plus the classified
    /// secret failure behind it, already recorded (#152). Every engine probe
    /// runs after the secret pre-flight, so every one goes through here.
    private func probeDestination(
        _ destination: Destination,
        destinationSecretEnv: [String: String]? = nil,
        resticPathOverride: String? = nil,
        expectedExecutableIdentity: String? = nil
    ) async -> (result: RepoProbeResult, secretError: PostPreflightSecretError?) {
        let probe = await reachability.classifiedProbe(
            destination,
            destinationSecretEnv: destinationSecretEnv,
            resticPathOverride: resticPathOverride,
            expectedExecutableIdentity: expectedExecutableIdentity
        )
        return (probe.result, probe.secretError.flatMap { postPreflightSecretError($0) })
    }

    /// A purge-apply query failure: a secret refusal keeps the code the
    /// pre-flight would have published; anything else stays the
    /// cause-neutral, retryable `unavailable` (#152).
    private func purgeApplyError(for error: any Error) -> PurgeApplyError {
        postPreflightSecretError(error)?.purgeApplyError ?? .unavailable
    }

    /// ``purgeApplyError(for:)`` for the queries the purge launch
    /// revalidation also runs: a secret failure stays typed, so the launch
    /// hands `spawn` a ``PreflightFailure/secret(_:message:)`` rather than
    /// an infrastructure failure. Their other callers convert it.
    private func purgeQueryError(for error: any Error) -> any Error {
        postPreflightSecretError(error) ?? PurgeApplyError.unavailable
    }

    private static func purgePlanResult(for failure: PostPreflightSecretError, plan: PurgePlan) -> PurgePlanResult {
        let message = failure.message
        switch failure.equivalent {
        case .attention(.secretNotConfigured, _):
            return PurgePlanResult(plan: plan, status: .secretNotConfigured, message: message)
        case .attention(.secretStoreUnusable, _):
            return PurgePlanResult(plan: plan, status: .secretStoreUnusable, message: message)
        case .attention(.cloudRepositoryNotHydrated, _):
            return PurgePlanResult(plan: plan, status: .cloudRepositoryNotHydrated, message: message)
        case .secretUnavailable:
            return PurgePlanResult(plan: plan, status: .secretUnavailable, message: message)
        }
    }

    /// A secret problem seen after the pre-flight is the same fact about
    /// the destination, so it updates `state/secret-attention` the same way
    /// (#152). Transient failures, like the pre-flight's, record nothing.
    /// Online-only repository files are not a secret problem, and nothing
    /// clears a secret-attention record for them, so the runner's refusal is
    /// recorded where a probe records it: on the destination's repo status,
    /// which the next probe or successful sync re-derives (#180).
    private func recordPostPreflight(_ equivalent: ResticRunnerError.PreflightEquivalent, message: String) {
        guard case .attention(let attention, let destinationId) = equivalent else { return }
        if attention == .cloudRepositoryNotHydrated {
            updateRepoStatus(destId: destinationId) { status in
                status.reachable = false
                status.lastError = message
                status.note(attention: attention, at: self.now())
            }
            return
        }
        guard let (set, _) = locate(destId: destinationId) else { return }
        do {
            try stateStore.recordSecretAttention(SecretAttentionRecord(
                destId: destinationId, setId: set.id, attention: attention, detail: message, detectedAt: now()
            ))
        } catch {
            logWarning("BackupEngine: could not record the secret problem for destination \(destinationId): \(error)")
        }
    }

    /// The scheduled-backup outcome for a primary whose restic never ran
    /// because of a secret problem seen after the pre-flight (#152).
    /// Whether a mirror's child was refused for the mirror's own secrets,
    /// which skips that mirror as its probe would, rather than failing the
    /// group (#172). A refusal naming any other destination, such as a
    /// copy's source, is not the mirror's to absorb.
    private static func refusesOnlyMirror(_ verdict: ChildVerdict, mirror: Destination) -> Bool {
        guard case .secret(let equivalent, _) = verdict else { return false }
        switch equivalent {
        case .attention(_, let destinationId), .secretUnavailable(let destinationId):
            return destinationId == mirror.id
        }
    }

    /// Whether the engine's own pre-flight checks for this failure, so that
    /// the next tick would refuse it there, before stamping or recording
    /// anything. Online-only files in a local cloud repository are not a
    /// secret-store question: the pre-flight never sees them, and a run that
    /// finds them keeps its attempt stamp, as a failed probe does. Taking it
    /// back would repeat that failed run on every tick (#170).
    private static func preflightWouldRefuse(_ equivalent: ResticRunnerError.PreflightEquivalent) -> Bool {
        switch equivalent {
        case .secretUnavailable, .attention(.secretNotConfigured, _), .attention(.secretStoreUnusable, _):
            return true
        case .attention(.cloudRepositoryNotHydrated, _):
            return false
        }
    }

    private static func scheduledSecretOutcome(_ verdict: ChildVerdict) -> SetRunOutcome? {
        guard case .secret(let equivalent, let message) = verdict else { return nil }
        switch equivalent {
        case .attention:
            return .misconfigured(reason: message)
        case .secretUnavailable:
            return .retryable(reason: message)
        }
    }

    /// Whether `set`'s backup may download online-only files (#156): only
    /// when the set asks for it, and only when the primary repository is not
    /// in cloud storage itself. The policy covers the whole restic process,
    /// repository reads included, so a repository pack evicted mid-backup
    /// would be downloaded too. Repository safety wins over source
    /// completeness; the run log says so.
    static func backupDownloadsOnlineOnlyFiles(
        set: BackupSet,
        primary: Destination,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        guard set.onlineOnlyFiles == .download else { return false }
        return !(primary.kind == .localPath
            && CloudStorageSafety.isCloudSyncedPath(primary.repoURL, homeDirectory: homeDirectory))
    }

    /// The prune skip for a child whose restic never ran because of a
    /// secret problem seen after the pre-flight (#152).
    private static func pruneSkip(
        _ equivalent: ResticRunnerError.PreflightEquivalent,
        message: String
    ) -> PruneRepositorySkipReason {
        switch equivalent {
        case .attention(let attention, _):
            return .secretRefused(attention, message)
        case .secretUnavailable:
            return .secretUnavailable
        }
    }

    /// The manual outcome for a child whose restic never ran because of a
    /// secret problem seen after the pre-flight — the same answer the
    /// pre-flight would have given (#152).
    private static func manualSecretOutcome(_ verdict: ChildVerdict) -> ManualRunOutcome? {
        guard case .secret(let equivalent, let message) = verdict else { return nil }
        switch equivalent {
        case .attention(let attention, let destinationId):
            return .secretRefused(attention: attention, destinationId: destinationId, detail: message)
        case .secretUnavailable:
            return .skipped
        }
    }

    /// Keeps each secondary's secret-attention record true on every due
    /// backup and check (Codex on #165). Only the primary gates the run — a
    /// mirror whose password is missing must not stop the primary backup,
    /// and its copy step already fails or skips on its own — but without
    /// this, a secondary's permanent problem would only ever surface as
    /// staleness, days later and without the reason.
    private func refreshSecondarySecretAttention(of set: BackupSet) async {
        for destination in set.destinations where !destination.isPrimary {
            _ = await secretStoreRefusal(for: [destination])
        }
    }

    /// Clears only what this pre-flight actually re-checked. A password-only
    /// read (remote maintenance, or a caller-supplied environment) proves a
    /// password is stored, which resolves `secretNotConfigured` — but says
    /// nothing about a malformed stored environment, which every scheduled
    /// backup will still refuse over, so that record stays.
    private func clearSecretAttention(for destination: Destination, environmentValidated: Bool) {
        if !environmentValidated,
           let existing = stateStore.readSecretAttention(destId: destination.id),
           existing.attention != .secretNotConfigured {
            return
        }
        do {
            try stateStore.clearSecretAttention(destId: destination.id)
        } catch {
            logWarning("BackupEngine: could not clear the secret problem for \"\(destination.label)\": \(error)")
        }
    }

    /// Finds the set that owns `destId` (a destination id is unique across
    /// the whole config — `docs/data-model.md` §Invariants).
    private func locate(destId: UUID) -> (BackupSet, Destination)? {
        for set in config.sets {
            if let destination = set.destinations.first(where: { $0.id == destId }) {
                return (set, destination)
            }
        }
        return nil
    }
}

// MARK: - ProgressReporter

/// Throttled writer for `state/current-run-<setId>.json`.
///
/// In-memory evidence that the pre-spawn audit commit succeeded. Canonical
/// metadata remains authoritative after the process exits; this state exists
/// only so losing that metadata during terminal commit cannot make the same
/// invocation forget that repository mutation may already have occurred.
private final class DestructiveLaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var authorized = false

    var wasAuthorized: Bool {
        lock.withLock { authorized }
    }

    func markAuthorized() {
        lock.withLock { authorized = true }
    }
}

/// One instance per child run: the throttle window is per phase, so the
/// first `status` line of every phase lands immediately and the UI never
/// waits for progress to appear. An independent timer refreshes only the
/// heartbeat fields. `@unchecked Sendable` because the restic stdout callback
/// and timer run on different queues; all mutable state is guarded by `lock`.
///
/// Internal rather than private so the throttle can be exercised directly by
/// `BackupEngineTests` (a set run deletes `current-run` when it ends, so the
/// throttle is not observable from outside once `runSet` has returned).
final class ProgressReporter: @unchecked Sendable {
    private let stateStore: StateStore
    private let setId: UUID
    private let runId: String
    private let kind: RunKind
    private let now: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    private let heartbeatInterval: TimeInterval
    private let heartbeatQueue: DispatchQueue

    private let lock = NSLock()
    private var phase: String
    private var lastProgressWriteAt: Date?
    private var latestState: CurrentRunState?
    private var heartbeatTimer: DispatchSourceTimer?
    private var heartbeatActive = false

    init(
        stateStore: StateStore,
        setId: UUID,
        runId: String,
        kind: RunKind,
        phase: String,
        now: @escaping @Sendable () -> Date,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        heartbeatInterval: TimeInterval = BackupEngine.currentRunHeartbeatInterval
    ) {
        self.stateStore = stateStore
        self.setId = setId
        self.runId = runId
        self.kind = kind
        self.phase = phase
        self.now = now
        self.uptime = uptime
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatQueue = DispatchQueue(label: "net.herila.ResticStation.current-run-heartbeat.\(setId)")
    }

    deinit {
        heartbeatTimer?.cancel()
    }

    /// One unthrottled write announcing the phase, with zeroed counters.
    /// Deliberately does not arm the throttle.
    func writePhaseMarker() {
        beginPhase(phase)
    }

    /// Announces a new child phase immediately and resets its progress. The
    /// same reporter (and heartbeat) spans preflight and the restic command,
    /// so a wedged probe is detectable too.
    func beginPhase(_ newPhase: String) {
        let at = now()
        let heartbeatUptime = uptime()
        lock.lock()
        phase = newPhase
        write(
            percentDone: 0,
            bytesDone: 0,
            totalBytes: 0,
            filesDone: 0,
            totalFiles: 0,
            currentFiles: [],
            at: at,
            heartbeatUptime: heartbeatUptime
        )
        lock.unlock()
    }

    /// Starts a dedicated dispatch timer rather than a child Swift task. A
    /// restic await or a wedged cooperative task must not stop the evidence
    /// that tells health checks whether this helper can still execute.
    func startHeartbeat() {
        lock.lock()
        guard !heartbeatActive else {
            lock.unlock()
            return
        }
        heartbeatActive = true
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        heartbeatTimer = timer
        lock.unlock()

        timer.schedule(
            deadline: .now() + heartbeatInterval,
            repeating: heartbeatInterval,
            leeway: .seconds(1)
        )
        timer.setEventHandler { [weak self] in
            self?.writeHeartbeat()
        }
        timer.resume()
    }

    /// Cancels future writes and waits for any write already in flight to
    /// leave the lock. The set-level cleanup can then delete current-run
    /// without a late heartbeat recreating it.
    func stopHeartbeat() {
        lock.lock()
        heartbeatActive = false
        let timer = heartbeatTimer
        heartbeatTimer = nil
        lock.unlock()
        timer?.cancel()
    }

    /// Internal for deterministic tests; the production timer calls the same
    /// path. A heartbeat changes only its own timestamps, never the visible
    /// progress fields or `updatedAt`.
    func writeHeartbeat() {
        let at = now()
        let heartbeatUptime = uptime()
        lock.lock()
        defer { lock.unlock() }
        guard heartbeatActive, var state = latestState else { return }
        state.heartbeatAt = at
        state.heartbeatUptime = heartbeatUptime
        latestState = state
        persist(state)
    }

    /// Writes one streamed `status` line, at most once per
    /// `BackupEngine.progressWriteInterval`.
    func record(_ status: BackupStatus) {
        let at = now()
        let heartbeatUptime = uptime()
        lock.lock()
        let shouldWrite = BackupEngine.shouldWriteProgress(lastWriteAt: lastProgressWriteAt, now: at)
        if shouldWrite {
            lastProgressWriteAt = at
        }
        guard shouldWrite else {
            lock.unlock()
            return
        }

        write(
            percentDone: status.percentDone,
            bytesDone: status.bytesDone ?? 0,
            totalBytes: status.totalBytes ?? 0,
            filesDone: status.filesDone ?? 0,
            totalFiles: status.totalFiles ?? 0,
            currentFiles: status.currentFiles ?? [],
            at: at,
            heartbeatUptime: heartbeatUptime
        )
        lock.unlock()
    }

    private func write(
        percentDone: Double,
        bytesDone: Int,
        totalBytes: Int,
        filesDone: Int,
        totalFiles: Int,
        currentFiles: [String],
        at: Date,
        heartbeatUptime: TimeInterval
    ) {
        let state = CurrentRunState(
            runId: runId,
            kind: kind,
            phase: phase,
            percentDone: percentDone,
            bytesDone: bytesDone,
            totalBytes: totalBytes,
            filesDone: filesDone,
            totalFiles: totalFiles,
            currentFiles: currentFiles,
            heartbeatAt: at,
            heartbeatUptime: heartbeatUptime,
            updatedAt: at
        )
        latestState = state
        persist(state)
    }

    /// Caller holds `lock`, serializing progress and heartbeat writes so an
    /// older heartbeat snapshot can never overwrite newer progress.
    private func persist(_ state: CurrentRunState) {
        do {
            try stateStore.writeCurrentRun(setId: setId, state)
        } catch {
            logWarning("BackupEngine: could not write live progress for set \(setId): \(error)")
        }
    }
}

// MARK: - Logging

private func logWarning(_ message: String) {
    StandardStream.write(Data((message + "\n").utf8), to: .standardError)
}
