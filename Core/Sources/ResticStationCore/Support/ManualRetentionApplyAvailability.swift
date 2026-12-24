/// Whether **Apply retention now** — the manual, operator-initiated
/// application of a set's retention policy — may run at all.
///
/// It may not, and this type is the single place that says so.
///
/// ## Why
///
/// Deleting snapshots by hand needs the exact plan the operator reviewed to
/// cross the app/helper boundary (#82). That mechanism now exists: a token
/// from ``BackupEngine/planRetention(_:)`` lists the snapshots, and
/// ``BackupEngine/applyRetention(_:token:)`` checks every repository against
/// it and deletes those and no others. It stays closed until the app uses
/// it, the end-to-end tests run against it, and the owner has approved
/// opening it.
///
/// While it is closed, `retention apply` refuses before it reads its token,
/// ``BackupEngine/applyRetention(_:token:)`` refuses before it takes a lock,
/// and `retention plan` returns no token to apply.
///
/// Scheduled retention inside `runSet` is not affected: there is no preview
/// for its policy to drift from. It prunes a mirror only when *this run's*
/// copy to it succeeded, and it orders secondaries before the primary.
///
/// ## What this costs
///
/// Timing, not capability. A mirror that is caught up has its retention
/// applied after the next successful backup run's copy to it, and the primary's is
/// applied at the end of every backup run — scheduled tick and hand-started
/// Back Up Now alike, since `runSet` applies retention regardless of
/// trigger. Repositories do not grow without bound; cleanup is deferred to
/// the next backup run rather than removed.
///
/// One genuine capability exception: retention runs only after a
/// **successful** backup (`runSet` bails — "no copies, no retention" — when
/// the backup child fails). A set whose backups themselves fail, a full
/// destination volume being the canonical case, therefore receives no
/// retention at all, and with this gate closed there is no in-product way
/// to free that space by dropping snapshots ("Reclaim space" only removes
/// packs nothing references). Recovery is `restic forget --prune` by hand
/// against the affected repository, carrying the set's configured `--keep-*`
/// flags — bare `forget` selects nothing, only pruning frees pack space, and
/// substituting a different policy (a bare keep-last, say) would delete
/// snapshots the configured policy meant to retain, so dry-run first. This
/// is deliberate: a break-glass flag here would be a bypass of the very
/// containment this type exists to hold.
///
/// ## Deliberately not configurable
///
/// No environment variable, no `--force`, no preference. A containment that
/// can be switched off by the party it constrains is not a containment.
/// Tests that need the underlying mechanics call the internal
/// `BackupEngine.planRetentionUnchecked(_:issuingToken:)` and
/// `BackupEngine.applyRetentionUnchecked(_:token:)` through `@testable`,
/// which no other module can name.
public enum ManualRetentionApplyAvailability {
    /// Always `false`. Opening it means deleting this type, not making it a
    /// condition.
    public static let isEnabled = false

    /// Operator-facing explanation. Shared by the CLI refusal, the app's
    /// disabled affordance, and `docs/ui-spec.md`, so the three cannot
    /// drift into saying different things about the same posture.
    /// Deliberately says what a backup run *does*, not that one is
    /// imminent. Whether a run will actually happen depends on the
    /// background agent, the operator, and machine scope — none of which
    /// this string can know. "Scheduled, or started by hand" is the whole
    /// truth: `runSet` applies retention regardless of trigger, so a
    /// hand-started backup cleans up exactly as a scheduled one does.
    ///
    /// UI-agnostic on purpose — this is also the helper's stderr message,
    /// so it must not name app buttons. The app's copy names **Back Up
    /// Now**; `docs/cli-json.md` names `--kind backup`.
    /// The failed-backup exception and its recovery, as one sentence every
    /// surface composes rather than paraphrases — the caption, the tooltip,
    /// the agent-disabled branch, and the helper's stderr must not drift
    /// into different claims about the same deadlock. The command is spelled
    /// out because a bare `restic forget` selects nothing without `--keep-*`
    /// flags, and only pruning actually frees pack space.
    /// Names no concrete `--keep-*` values on purpose: substituting a
    /// keep-last-only policy for a configured hourly/daily/weekly one would
    /// permanently delete snapshots the operator meant to keep. The
    /// instruction is to reproduce *their* policy, dry-run first.
    public static let failedBackupRecovery =
        "If backups themselves are failing (for example, a full volume), free space "
        + "by hand: restic forget --prune with the set's configured --keep-* flags, "
        + "dry-run first."

    /// "This delays cleanup; it does not remove it" used to end this
    /// message — deleted because it is false in the one case where the
    /// operator most needs the truth: a set whose backups are failing gets
    /// no retention at all, and the recovery path belongs here, in the
    /// message they are actually reading, not only in the docs.
    /// "When a set has a retention policy" is load-bearing: the helper
    /// refuses before loading any configuration, so this string cannot know
    /// whether the addressed set has a policy — and for one that does not,
    /// `forgetChild` is `.notRequired` and no backup run cleans anything.
    /// The claim must be conditional because the gate cannot verify it.
    public static let reason =
        "Applying retention manually is unavailable in this build while exact-plan "
        + "authorization is completed. When a set has a retention policy, each "
        + "successful backup run — scheduled or started by hand — still applies it. "
        + failedBackupRecovery
        + " Previewing cleanup is read-only and remains available."
}
