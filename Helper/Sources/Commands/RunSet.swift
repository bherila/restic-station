import ArgumentParser
import Foundation
import ResticStationCore

/// `run-set --set <uuid> [--kind backup|check|copy|prune] [--dest <uuid>]` — the manual-trigger
/// entry point (`docs/tasks/T10-helper-cli.md`): "Back Up Now" and friends
/// from the app spawn exactly this.
struct RunSet: AsyncParsableCommand {
    enum Kind: String, ExpressibleByArgument, CaseIterable {
        case backup
        case check
        case copy
        case prune
    }

    static let configuration = CommandConfiguration(
        commandName: "run-set",
        abstract: "Run one backup set now (manual trigger). "
            + "Exit 0 ok, 1 error, 2 busy (another operation for this set is already running)."
    )

    @Option(name: .long, help: "The backup set's UUID.")
    var set: UUID

    @Option(name: .long, help: "Which operation to run.")
    var kind: Kind = .backup

    @Option(name: .long, help: "For --kind copy only, the enabled mirror UUID. Copies missing snapshots without a backup or retention.")
    var dest: UUID?

    func validate() throws {
        guard (kind == .copy) == (dest != nil) else {
            throw ValidationError("--kind copy requires --dest, and only copy accepts --dest.")
        }
    }

    /// For a copy, bind to the effective set the app showed for confirmation.
    /// Ignored for other actions. An app built before `retention plan` sends it
    /// with `--kind prune`, and should get that kind's own refusal rather
    /// than a usage error.
    @Option(name: .long, parsing: .unconditional, help: .hidden)
    var expectedConfig: String?

    func run() async throws {
        // Before `HelperContext.make()`, deliberately: the refusal must cost
        // no config load, no data-directory creation, no restic discovery or
        // hashing, no secret read, no lock, no run record, and no subprocess.
        // It does not depend on the containment: this kind names no plan, so
        // it can never say which snapshots were agreed to (#82).
        if kind == .prune {
            throw CLIFailure(
                code: .operationNotAllowed,
                message: Self.pruneRefusal,
                details: CLIErrorDetails(setId: set)
            )
        }

        let context = try await HelperContext.make(.migrating)
        // `scheduled`: backup, copy and check are things this machine *does
        // to* a set, so a set disabled here must not run — unlike the
        // repository utilities, which use `addressable`.
        guard let backupSet = context.scheduled.set(id: set) else {
            // The set may exist in the shared `config.json` but not run on
            // this machine (T24). Say which, instead of "no such set" — a
            // per-machine omission is the one thing a scoping mistake looks
            // like from the outside.
            if let omission = context.scheduled.omissions.first(where: { $0.id == set }) {
                HelperExit.fail("\(omission) (\"\(context.scheduled.machineId)\")")
            }
            HelperExit.fail("no backup set with id \(set)")
        }

        switch kind {
        case .backup:
            let outcome = await context.engine.runSet(backupSet, trigger: .manual)
            handle(outcome)
        case .check:
            let outcome = await context.engine.runCheck(backupSet, trigger: .manual)
            handle(outcome)
        case .copy:
            guard let dest else { throw ValidationError("Choose a mirror with --dest.") }
            let paths = context.paths
            let id = backupSet.id
            let store = context.configStore
            let machineId = context.scheduled.machineId
            let machineFingerprint = store.machineFileFingerprint()
            let binding = MaintenanceBinding.effectiveSetFingerprint(
                machineId: machineId, set: backupSet, configFingerprint: try store.currentFileFingerprint(),
                machineFingerprint: machineFingerprint, resticExecutableIdentity: nil
            )
            if let expectedConfig, expectedConfig != binding {
                HelperExit.fail("Settings changed. Reload the set and review the mirror before retrying.")
            }
            let result = await context.engine.retryMirror(set: backupSet, destinationId: dest) {
                let views = try HelperContext.loadViews(paths: paths, configStore: store, access: .inspecting)
                guard views.scheduled.machineId == machineId,
                      store.machineFileFingerprint() == machineFingerprint else { return nil }
                return views.scheduled.set(id: id)
            }
            switch result {
            case .current: print("Mirror is already up to date.")
            case .copied: print("Mirror copy verified.")
            case .busy: HelperExit.fail("Another operation for this backup set is already running.", code: 2)
            case .failed(let reason): HelperExit.fail(reason)
            }
        case .prune:
            // Refused at the top; here only because the switch is exhaustive.
            throw CLIFailure(code: .operationNotAllowed, message: Self.pruneRefusal)
        }
    }

    /// Not ``ManualRetentionApplyAvailability/reason``: this kind stays
    /// refused when that containment ends.
    static var pruneRefusal: String {
        let refusal = "run-set --kind prune never applies retention: it cannot say which snapshots were reviewed. "
            + "Nothing was removed. "
        guard !ManualRetentionApplyAvailability.isEnabled else {
            return refusal + "Use retention plan and retention apply."
        }
        return refusal + "retention plan shows what would be removed, and each successful backup run applies the "
            + "policy. Applying it by hand is unavailable in this build. "
            + ManualRetentionApplyAvailability.failedBackupRecovery
    }

    // MARK: - SetRunOutcome (backup)

    private func handle(_ outcome: SetRunOutcome) {
        switch outcome {
        case .completed(let status, _, let children):
            switch status {
            case .failed:
                HelperExit.fail("backup failed — see the run log")
            case .success, .warning, .skipped, .running:
                // Enumerated (no `default`) so a new `RunStatus` case must
                // choose an exit here rather than silently printing success.
                print("backup \(status.rawValue) (\(children.count) run\(children.count == 1 ? "" : "s"))")
            }
        case .skipped:
            // SetRunOutcome.skipped is unambiguous: it is written only when
            // the set lock was busy (BackupEngine.runSet's doc comment).
            HelperExit.fail("another operation for this backup set is already running", code: 2)
        case .retryable(let reason):
            // Not an error: nothing was recorded, so the next tick simply
            // tries again.
            print("backup deferred (\(reason)) — will retry next tick")
        case .misconfigured(let reason):
            HelperExit.fail("backup set is misconfigured: \(reason)")
        case .infrastructureFailure(let reason):
            HelperExit.fail("this machine cannot run the backup: \(reason)")
        }
    }

    // MARK: - CheckRunOutcome

    private func handle(_ outcome: CheckRunOutcome) {
        switch outcome {
        case .completed(let status):
            switch status {
            case .success, .warning, .running:
                print("check \(status.rawValue)")
            case .failed:
                HelperExit.fail("check failed — see the run log")
            case .skipped:
                print("check deferred — will retry next tick")
            }
        case .skipped:
            HelperExit.fail("another operation for this backup set is already running", code: 2)
        case .retryable(let reason):
            print("check deferred (\(reason)) — will retry next tick")
        case .misconfigured(let reason):
            HelperExit.fail("backup set is misconfigured: \(reason)")
        case .infrastructureFailure(let reason):
            HelperExit.fail("this machine cannot run the check: \(reason)")
        }
    }
}
