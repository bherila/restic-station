import Foundation

// MARK: - CLIErrorCode

/// The machine-readable failure classification carried by every `--json`
/// error envelope (`docs/cli-json.md`, issue #81).
///
/// **Why this exists.** ``HelperExitCode`` is deliberately coarse — 0 ok,
/// 1 error, 2 busy, 3 offline — which is the right shape for `&&` in a shell
/// and useless for an agent that needs to tell "this set does not exist"
/// from "the repository is locked" from "the password could not be read".
/// Rather than allocate a new exit code per failure (which would break every
/// existing caller), the precise classification moves into the JSON payload
/// and the exit code stays exactly what it was.
///
/// **This is a published contract.** The raw values are the stable names
/// callers match on; they are `snake_case` because that is what the envelope
/// puts on the wire, and they must never be renamed. `message` is
/// presentation text and may change freely.
///
/// **Adding a case is additive** and does *not* bump
/// ``CLIErrorEnvelope/schemaVersion``: clients are required to treat an
/// unrecognised code as a failure of unknown class rather than crash on it.
/// That is what let #82 add the retention `preview_*` codes without a
/// version break.
///
/// Deliberately absent, for a reason recorded in `docs/cli-json.md`:
/// `config_missing` (a missing `config.json` is an empty config, not an
/// error — see ``ConfigStore/load()``).
public enum CLIErrorCode: String, Sendable, Codable, CaseIterable, Equatable {

    // ── The request could not be understood ───────────────────────────────

    /// Arguments were missing, malformed, or out of range. Also what a
    /// failure to *parse* the command line reports in `--json` mode.
    case invalidArguments = "invalid_arguments"

    // ── Configuration ─────────────────────────────────────────────────────

    /// A configuration file on this host will not load: `config.json`
    /// could not be decoded, failed ``AppConfig/validate()``, or was written
    /// by a newer Restic Station than this build supports — or `machine.json`
    /// could not be read. `message` names which file it was; see
    /// ``CLIFailure/machineIdentityUnreadable(path:underlying:)`` for why
    /// the two share a code.
    case configInvalid = "config_invalid"

    // ── The thing you named is not here ───────────────────────────────────

    case setNotFound = "set_not_found"
    /// The set exists in the shared config but is switched off for this
    /// machine, so the requested operation has nothing to act on.
    case setDisabledHere = "set_disabled_here"
    case destinationNotFound = "destination_not_found"
    case destinationDisabledHere = "destination_disabled_here"
    /// No run record with this id. Not in issue #81's original list;
    /// `runs show <unknown-id>` is a real failure of a `--json` command and
    /// had no code to report.
    case runNotFound = "run_not_found"

    // ── Transient conditions worth retrying ───────────────────────────────

    /// Another operation holds this set's lock.
    case setBusy = "set_busy"
    /// The destination did not answer. The expected state of an unplugged
    /// drive or a sleeping NAS — not a fault.
    case repositoryOffline = "repository_offline"
    /// restic exit 11: another restic process holds the repository lock.
    case repositoryLocked = "repository_locked"
    /// The repository password or secret environment could not be *read*,
    /// and repeating the identical request can succeed once the backend is
    /// available again — a locked login keychain at a pre-login tick, an
    /// I/O error, a lock held by a stuck peer.
    ///
    /// **Not** a `secrets.json` whose mode has been widened, which this
    /// comment used to name: since #96 that is the non-retryable
    /// ``secretStoreUnusable``, because no repetition of the read performs
    /// the `chmod` the refusal names.
    case secretUnavailable = "secret_unavailable"
    /// The secret was read fine and restic rejected it (exit 12).
    ///
    /// Split from ``secretUnavailable`` because the two need opposite
    /// responses and would otherwise have to share one `retryable` value:
    /// an unreadable keychain is worth retrying unchanged, whereas a wrong
    /// password will fail identically forever until a human replaces it.
    /// Not in issue #81's original list — restic's exit-code contract makes
    /// this distinction reliably detectable, so collapsing it would have
    /// meant publishing a `retryable` that is wrong half the time.
    case secretRejected = "secret_rejected"
    /// Nothing is stored for this destination — the backend answered, and
    /// the answer was "no such item" (``SecretStoreError/itemNotFound``).
    ///
    /// Split from ``secretUnavailable`` for the same reason
    /// ``secretRejected`` is: the two conditions are indistinguishable to a
    /// caller that only sees "the secret could not be read", and they need
    /// opposite retry advice. A keychain that is locked at a pre-login tick
    /// unlocks by itself; a destination whose password was never stored
    /// stays that way until a human runs `secret set`.
    case secretNotConfigured = "secret_not_configured"
    /// The store itself cannot be used until something outside the request
    /// changes — a symlinked or group-readable `secrets.json`, a file owned
    /// outside the trust boundary, contents that do not decode, a document
    /// written by a newer format version, or a directory another user could
    /// replace entries in.
    ///
    /// Not what a bad `RESTIC_STATION_SECRET_BACKEND` reports, even though
    /// the factory raises the same store error for it: both helper entry
    /// points wrap that one as ``configInvalid`` before it reaches here,
    /// because it is a host misconfiguration reached before any store
    /// exists. `cli-json.md` documents it there.
    ///
    /// Split from ``secretUnavailable`` for the third time the same reason
    /// applies (#96): those conditions were published as `retryable: true`,
    /// which told an automated caller to repeat, unchanged and forever, a
    /// request whose refusal message already named the exact `chmod`,
    /// `chown`, or edit a human had to perform. Distinct from
    /// ``secretNotConfigured``, which means the store answered and had
    /// nothing stored — here the store could not be consulted at all.
    case secretStoreUnusable = "secret_store_unusable"

    // ── Repository state ──────────────────────────────────────────────────

    /// restic exit 10: nothing is initialized at this location.
    case repositoryNotInitialized = "repository_not_initialized"
    /// A local repository inside a cloud-synced folder has at least one
    /// dataless (online-only) entry, so restic was not started: reading it
    /// would make macOS download repository data implicitly. Detected from
    /// file metadata by ``ResticRunner``'s pre-flight, never from restic's
    /// stderr. Not retryable: it clears only once someone makes the
    /// repository available offline.
    case cloudRepositoryNotHydrated = "cloud_repository_not_hydrated"

    // ── restic itself ─────────────────────────────────────────────────────

    /// No usable restic binary was found.
    case resticNotFound = "restic_not_found"
    /// A restic binary was found and ran, but is below the supported
    /// minimum or is not restic at all.
    case resticUnsupported = "restic_unsupported"
    /// restic ran and failed.
    case resticFailed = "restic_failed"
    /// The operation exceeded the caller's timeout and was stopped
    /// (`ResticRunnerError.timedOut`) — restic never reported anything.
    ///
    /// Retryable, and split from ``resticFailed`` for that reason: a stalled
    /// network or a spinning-up remote clears on its own, which is what the
    /// human-facing message has always said ("try again"). Reporting it as
    /// `restic_failed` told an agent the opposite of what the same failure
    /// told a person.
    ///
    /// Also `config upgrade` when another process stayed in the way of the
    /// rewrite, which clears on its own in the same way.
    case operationTimedOut = "operation_timed_out"
    /// A destructive-preview capability passed its bounded lifetime. A new
    /// read-only preview is required before anything can be changed.
    case previewExpired = "preview_expired"
    /// `retention apply` was not given a token that authorizes it: unknown,
    /// another operation's, or issued for another machine or set. Purge
    /// answers all of its refusals with one opaque code instead; retention
    /// names them because #82 asks for it, and guessing a 256-bit value is
    /// not practical.
    case previewRequired = "preview_required"
    /// Something the retention plan depended on changed: a snapshot, a
    /// repository, the configuration, the policy, a credential or restic.
    case previewStale = "preview_stale"
    /// The retention token was used, or invalidated by a mismatch.
    case previewAlreadyUsed = "preview_already_used"
    /// Manual retention removed something, or may have, and did not finish.
    /// `details` says which destinations are done and which were not tried.
    case retentionPartiallyApplied = "retention_partially_applied"

    // ── Refused on purpose ────────────────────────────────────────────────

    /// The operation is understood and was refused by a safety invariant —
    /// `forget` with an empty retention policy, `prune` on a mirror that is
    /// behind its primary (`docs/cli-json.md` §Confirmation capabilities).
    case operationNotAllowed = "operation_not_allowed"

    /// A destructive argv crossed its audited launch boundary, but complete
    /// terminal metadata plus the derived index entry could not be proven.
    /// The repository outcome may be known or unknown; either way an
    /// identical destructive retry is forbidden until reconciliation.
    case operationCompletedAuditFailed = "operation_completed_audit_failed"

    // ── Everything else ───────────────────────────────────────────────────

    /// An unexpected failure. Its `message` is bounded and never carries a
    /// serialized object description — see ``CLIFailure/bounded(_:)``.
    case internalError = "internal_error"
}

extension CLIErrorCode {

    /// The process exit code this classification maps onto.
    ///
    /// The mapping is deliberately many-to-one: the exit code stays the
    /// coarse shell contract it has always been, and `code` carries the
    /// precision. Only two classifications leave exit 1.
    ///
    /// - Note: `repositoryOffline` maps to ``HelperExitCode/offline``, which
    ///   `docs/architecture.md` currently describes as "`probe-repo` only".
    ///   No `--json` command emits it yet, so nothing changes today; #79 is
    ///   what widens it, and it updates that sentence when it does.
    public var exitCode: HelperExitCode {
        switch self {
        case .setBusy:
            return .busy
        case .repositoryOffline:
            return .offline
        case .invalidArguments, .configInvalid, .setNotFound, .setDisabledHere,
             .destinationNotFound, .destinationDisabledHere, .runNotFound,
             .repositoryLocked, .secretUnavailable, .secretRejected,
             .secretNotConfigured, .secretStoreUnusable,
             .repositoryNotInitialized, .cloudRepositoryNotHydrated,
             .resticNotFound, .resticUnsupported,
             .resticFailed, .operationTimedOut, .previewExpired, .previewRequired, .previewStale,
             .previewAlreadyUsed, .retentionPartiallyApplied, .operationNotAllowed,
             .operationCompletedAuditFailed, .internalError:
            return .error
        }
    }

    /// Whether repeating the identical request later could plausibly
    /// succeed **without anyone changing anything**.
    ///
    /// This is advice for an automated caller's backoff loop, so it is
    /// deliberately narrow — it means "the identical request could succeed
    /// later with nobody changing anything". ``secretRejected`` and
    /// ``secretNotConfigured`` exist so that a wrong password and an absent
    /// one do not have to share this flag with a locked keychain. It tracks
    /// ``ResticErrorCategory/retryable`` where the two overlap.
    public var retryable: Bool {
        switch self {
        case .setBusy, .repositoryOffline, .repositoryLocked, .secretUnavailable:
            return true
        case .invalidArguments, .configInvalid, .setNotFound, .setDisabledHere,
             .destinationNotFound, .destinationDisabledHere, .runNotFound,
             .secretRejected, .secretNotConfigured, .secretStoreUnusable,
             .repositoryNotInitialized, .cloudRepositoryNotHydrated, .resticNotFound,
             .resticUnsupported, .resticFailed, .previewExpired, .previewRequired, .previewStale,
             .previewAlreadyUsed, .retentionPartiallyApplied, .operationNotAllowed,
             .operationCompletedAuditFailed, .internalError:
            return false
        case .operationTimedOut:
            return true
        }
    }
}

// MARK: - CLIErrorDetails

/// The structured half of an error envelope: identifiers and safe enum
/// values a caller can act on without parsing prose.
///
/// **A fixed shape, not a dictionary — and that is the redaction policy.**
/// Every field below is an id, a small integer, or a closed enum value.
/// There is deliberately no field that can hold a repository URL, a source
/// path, a password, a secret environment value, raw keychain output, a
/// subprocess environment, or an unbounded restic stderr blob. Making the
/// type incapable of carrying those is what keeps the rule from depending on
/// every future call site remembering it.
///
/// Absent fields are omitted rather than encoded as `null` — the envelope is
/// read by machines, and a key that is present only when meaningful is
/// easier to branch on than one that is always there and usually null. This
/// is the one place in the project that omits rather than nulls; see
/// `docs/data-model.md` §Encoding conventions for why the config files go
/// the other way.
public struct CLIErrorDetails: Encodable, Equatable, Sendable {
    public var setId: UUID?
    public var destinationId: UUID?
    public var runId: String?
    public var machineId: String?
    /// restic's own exit code, when restic ran and failed.
    public var resticExitCode: Int32?
    /// restic's failure category (`terminal`, `retryable`, …).
    public var resticCategory: ResticErrorCategory?
    /// The schema/binary version actually found, when a version mismatch is
    /// the failure.
    public var versionFound: String?
    /// The version this build requires.
    public var versionSupported: String?
    /// A run id or log path the caller may fetch for the full story. Only
    /// set when it is both safe to publish and useful.
    public var diagnosticReference: String?
    /// For an unfinished `retention apply` that changed something: the destinations that
    /// finished, with their planned snapshots removed and the space reclaimed.
    /// `destinationId` is the one that stopped the request; its snapshots may
    /// be gone too.
    public var completedDestinationIds: [UUID]?
    /// And the ones it never reached.
    public var unattemptedDestinationIds: [UUID]?

    public init(
        setId: UUID? = nil,
        destinationId: UUID? = nil,
        runId: String? = nil,
        machineId: String? = nil,
        resticExitCode: Int32? = nil,
        resticCategory: ResticErrorCategory? = nil,
        versionFound: String? = nil,
        versionSupported: String? = nil,
        diagnosticReference: String? = nil,
        completedDestinationIds: [UUID]? = nil,
        unattemptedDestinationIds: [UUID]? = nil
    ) {
        self.setId = setId
        self.destinationId = destinationId
        self.runId = runId
        self.machineId = machineId
        self.resticExitCode = resticExitCode
        self.resticCategory = resticCategory
        self.versionFound = versionFound
        self.versionSupported = versionSupported
        self.diagnosticReference = diagnosticReference
        self.completedDestinationIds = completedDestinationIds
        self.unattemptedDestinationIds = unattemptedDestinationIds
    }

    /// `true` when nothing is set, so the envelope can omit `details`
    /// entirely rather than emit an empty object.
    public var isEmpty: Bool {
        self == CLIErrorDetails()
    }

    /// Longest any single free-form string in `details` will be on the wire.
    ///
    /// The fixed shape stops a *repository URL* or a stderr blob from ever
    /// having a field to live in, but it does not stop a field's own value
    /// from being enormous: `machineId` comes from `config.json` and
    /// `MachineIdentity.isValid` imposes no length limit, so "`details` is
    /// bounded by construction" was true of the key set and not of the
    /// document. 128 is generous for every real value — a UUID string is 36,
    /// a machine slug is a hostname, a run id is a timestamp and a suffix.
    public static let valueCharacterLimit = 128

    /// Caps one free-form value, marking it so a truncated id reads as
    /// truncated rather than as a different id.
    static func boundedValue(_ text: String?) -> String? {
        guard let text else { return nil }
        guard text.count > valueCharacterLimit else { return text }
        return String(text.prefix(valueCharacterLimit - 1)) + "…"
    }

    private enum CodingKeys: String, CodingKey {
        case setId, destinationId, runId, machineId
        case resticExitCode, resticCategory
        case versionFound, versionSupported, diagnosticReference
        case completedDestinationIds, unattemptedDestinationIds
    }

    // `encodeIfPresent` throughout — see the omission note above.
    //
    // Every free-form string is capped **here** rather than in the factories
    // that set them. The fields are `public var`, so a cap applied on the way
    // in can be undone by assignment; applied on the way out it holds for
    // every value however it arrived, which is what the published guarantee
    // says. `setId`/`destinationId` are `UUID` and cannot be oversized;
    // `resticExitCode` and `resticCategory` are an integer and a closed enum.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(setId, forKey: .setId)
        try container.encodeIfPresent(destinationId, forKey: .destinationId)
        try container.encodeIfPresent(Self.boundedValue(runId), forKey: .runId)
        try container.encodeIfPresent(Self.boundedValue(machineId), forKey: .machineId)
        try container.encodeIfPresent(resticExitCode, forKey: .resticExitCode)
        try container.encodeIfPresent(resticCategory?.rawValue, forKey: .resticCategory)
        try container.encodeIfPresent(Self.boundedValue(versionFound), forKey: .versionFound)
        try container.encodeIfPresent(Self.boundedValue(versionSupported), forKey: .versionSupported)
        try container.encodeIfPresent(Self.boundedValue(diagnosticReference), forKey: .diagnosticReference)
        try container.encodeIfPresent(completedDestinationIds, forKey: .completedDestinationIds)
        try container.encodeIfPresent(unattemptedDestinationIds, forKey: .unattemptedDestinationIds)
    }
}

// MARK: - CLIFailure

/// A classified failure on its way out of the process.
///
/// Commands throw this instead of writing their own JSON. The renderer
/// (`Helper/Sources/HelperOutput.swift`) decides whether it becomes an
/// envelope on stdout or a sentence on stderr; both consume this same value,
/// so the two modes can never drift apart in what they classify.
public struct CLIFailure: Error, Equatable, Sendable {
    public let code: CLIErrorCode
    /// Presentation text. Not part of the stable contract — but it is what a
    /// human sees, so it still follows the project's "one next step" rule.
    public let message: String
    public let details: CLIErrorDetails

    /// `message` is bounded here rather than at the call sites, so the cap
    /// below is a property of the type and not of every constructor
    /// remembering it. `setDisabledHere` was the counter-example: it
    /// interpolates a machine id, and `MachineIdentity.isValid` imposes no
    /// length limit, so a valid id could carry the message past the bound
    /// this type publishes.
    public init(code: CLIErrorCode, message: String, details: CLIErrorDetails = CLIErrorDetails()) {
        self.code = code
        self.message = Self.bounded(message)
        self.details = details
    }

    public var exitCode: HelperExitCode { code.exitCode }
    public var retryable: Bool { code.retryable }

    /// Longest `message` this type will carry.
    ///
    /// Mirrors ``ResticExitClass/summarize(_:)``'s cap and exists for the
    /// same reason: an unbounded message is how a `DecodingError`'s full
    /// `NSDebugDescription`, or a subprocess's entire stderr, ends up in a
    /// published payload. Nothing reaches the wire without passing through
    /// here.
    public static let messageCharacterLimit = 500

    /// Trims and caps arbitrary text for use as a `message`.
    ///
    /// Applied by ``init(code:message:details:)`` to everything, so calling
    /// it explicitly is only ever belt-and-braces at a site that wants to be
    /// obvious about capping a subprocess's output.
    ///
    /// The ellipsis is counted, not added on top: `messageCharacterLimit` is
    /// published as the longest message this type will carry, and a caller
    /// enforcing it would reject a 501-character one.
    public static func bounded(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > messageCharacterLimit else {
            return trimmed
        }
        return String(trimmed.prefix(messageCharacterLimit - 1)) + "…"
    }

    /// Reduces a version string **reported by a probed executable** to the
    /// dotted numeric triple the comparison actually used.
    ///
    /// `versionFound` is the one `details` field whose value originates
    /// outside this process: it is whatever the binary put in its
    /// `version` field, and `VersionInfo` accepts any string there because
    /// `numericTriple` ignores what it cannot read. Copying it verbatim
    /// would let an arbitrary — arbitrarily long, arbitrarily worded —
    /// payload into the half of the envelope that promises to be bounded
    /// and safe to log, which is exactly the promise `details` being a
    /// fixed struct exists to keep.
    ///
    /// Publishing the triple keeps the field honest rather than merely
    /// short: it is the number the too-old decision was made on. The raw
    /// text still reaches a human through `message`, which is capped.
    public static func boundedVersion(_ raw: String) -> String {
        let triple = VersionInfo.numericTriple(raw).prefix(3)
        guard !triple.isEmpty else { return "0" }
        return triple.map(String.init).joined(separator: ".")
    }
}

// MARK: - Constructors for the cases no typed error covers

/// The named constructors below are the reason command handlers never
/// hand-author an error. "This set does not exist" is not a Core error type
/// — no `throw` site produces it — so without these each command would
/// invent its own code *and* its own wording, which is precisely the drift
/// this contract exists to prevent.
extension CLIFailure {

    /// Error mapping for token-gated destructive operations. Token material
    /// never reaches the envelope; ids make the refusal actionable without
    /// disclosing a capability or repository path.
    ///
    /// Named for the whole purge *operation*, not just apply: `purge
    /// preview` mints the capability and so raises the same errors. While
    /// this was called `classifyPurgeApply` the preview command did not
    /// call it at all, and reported a missing restic binary as
    /// `internal_error` (#118).
    public static func classifyPurgeOperation(_ error: any Error, setId: UUID) -> CLIFailure {
        guard let purgeError = error as? PurgeApplyError else {
            return classify(error)
        }
        switch purgeError {
        case .token(.expired):
            return CLIFailure(
                code: .previewExpired,
                message: "The purge preview has expired. Run purge preview again.",
                details: CLIErrorDetails(setId: setId)
            )
        case .token(.storeUnusable(let detail)):
            // Not the catch-all below. `.storeUnusable` exists precisely to
            // separate "the confirmation store is broken" from "your preview
            // is stale", and routing it here told the operator to run purge
            // preview again — advice no retry can satisfy, which defeated
            // the whole point of the distinction. Same non-retryable
            // data-directory error `MaintenancePrune.issueBinding` uses.
            // Found by review on #117.
            return CLIFailure(
                code: .internalError,
                message: CLIFailure.bounded(
                    "The confirmation store could not be used: \(detail). "
                        + "Check the permissions on the Restic Station data directory."
                ),
                details: CLIErrorDetails(setId: setId)
            )
        case .token(.unavailable), .token(.unknown), .token(.alreadyUsed),
             .tokenDoesNotMatchCurrentPlan:
            // Deliberately one opaque refusal for all four: a caller must not
            // be able to probe the token store for whether a value is
            // unknown, spent, or merely stale. Spelled case-by-case (no
            // `.token` catch-all) so a new `PreviewTokenError` case is a
            // compile error here instead of silently inheriting this
            // fail-closed wording.
            return CLIFailure(
                code: .operationNotAllowed,
                message: "The purge preview does not match the current plan. Run purge preview again.",
                details: CLIErrorDetails(setId: setId)
            )
        case .busy:
            return CLIFailure.setBusy(setId: setId)
        case .resticUnavailable:
            // Named specifically rather than folded into the cause-neutral
            // `.unavailable` advice: unlike secret storage or a failed
            // listing, this one has a single, stateable remedy, and it is
            // the refusal that stops an unbound destructive capability from
            // being minted at all.
            return CLIFailure(
                code: .resticNotFound,
                message: "The restic executable could not be identified, so the purge was refused. "
                    + "Restore the configured restic binary and run purge preview again.",
                details: CLIErrorDetails(setId: setId)
            )
        case .snapshotsHidden(let destinationId, let label, let count):
            return CLIFailure(
                code: .operationNotAllowed,
                message: CLIFailure.bounded(
                    "Nothing was purged: \"\(label)\" holds \(count) snapshot(s), but RESTIC_HOST in its environment "
                        + "hides all of them. If this computer has no snapshots there yet, run a backup first. "
                        + "Otherwise check the host name. Removing RESTIC_HOST can include other computers' "
                        + "snapshots in the purge. Run purge preview again."
                ),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .lockUnusable(let detail):
            // Deliberately not `set_busy`. An agent — and the GUI — treat
            // `set_busy` as "wait and try again", and the lock directory
            // being unopenable is not something waiting fixes (#110).
            return CLIFailure(
                code: .internalError,
                message: CLIFailure.bounded(
                    "The backup-set lock could not be used: \(detail). "
                        + "Check the permissions on the Restic Station data directory."
                ),
                details: CLIErrorDetails(setId: setId)
            )
        case .infrastructureFailure(let reason, let operationMayHaveRun):
            let unresolvedAuditFailure = reason.hasPrefix(CLIErrorCode.operationCompletedAuditFailed.rawValue)
            let message: String
            if unresolvedAuditFailure, operationMayHaveRun {
                message = "The purge may have changed repository data, but its result could not be recorded or trusted: "
                    + "\(reason). Inspect the repositories before retrying."
            } else if unresolvedAuditFailure {
                message = "The purge was blocked by an earlier destructive operation whose audit evidence is incomplete: "
                    + "\(reason). Inspect the repositories and reconcile run history before retrying."
            } else if operationMayHaveRun {
                message = "The purge changed repository data and its run audit is complete, but local state could not be updated: "
                    + "\(reason). Repair the local state before retrying."
            } else {
                message = "The purge did not run destructive work because its local state could not be recorded: \(reason). "
                    + "Check the permissions on the Restic Station data directory."
            }
            return CLIFailure(
                code: unresolvedAuditFailure
                    ? .operationCompletedAuditFailed
                    : .internalError,
                message: CLIFailure.bounded(message),
                details: CLIErrorDetails(setId: setId)
            )
        case .auditFailure(let reason, let operationMayHaveRun, let runId):
            let message = operationMayHaveRun
                ? "The purge may have changed repository data, but its result could not be recorded or trusted: "
                    + "\(reason). Inspect the repositories before retrying."
                : "The purge was blocked by an earlier destructive operation whose audit evidence is incomplete: "
                    + "\(reason). Inspect the repositories and reconcile run history before retrying."
            return CLIFailure(
                code: .operationCompletedAuditFailed,
                message: CLIFailure.bounded(message),
                details: CLIErrorDetails(setId: setId, runId: runId)
            )
        case .destinationOffline(let destinationId):
            return CLIFailure(
                code: .repositoryOffline,
                message: "The destination is offline. Reconnect it and run purge preview again.",
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .secretRefused(let attention, let destinationId, let detail):
            // Unlike `.unavailable` below, the cause here is known and the
            // refusal has already named the repair, so the message carries
            // it and the code is the one the pre-flight actually reported —
            // never a fixed `secret_store_unusable`, which would send an
            // agent to repair a store whose only problem is that nobody
            // has run `secret set` (#96).
            return CLIFailure(
                code: attention.code,
                message: bounded("The purge was refused: \(detail)"),
                // The destination too: an apply spans several, and
                // `secret set` has to name one.
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .unavailable:
            // `.unavailable` covers secret storage, the token index, and a
            // failed `snapshots` listing alike, so the advice stays
            // cause-neutral: naming secret storage sent an agent to the wrong
            // subsystem whenever restic was the one that failed. The code
            // stays retryable, which is true of all three.
            return CLIFailure(
                code: .secretUnavailable,
                message: "The purge could not be prepared. Check the repository and secret storage, then try again.",
                details: CLIErrorDetails(setId: setId)
            )
        }
    }

    /// Compatibility entry point for callers that are specifically
    /// classifying the destructive apply half of a purge. Preview and apply
    /// intentionally share the same taxonomy, but #117 exposed this public
    /// spelling before #118 broadened the classifier's use.
    public static func classifyPurgeApply(_ error: any Error, setId: UUID) -> CLIFailure {
        classifyPurgeOperation(error, setId: setId)
    }

    /// Error mapping for `backup dry-run` (#78). Enumerated with no
    /// `default:`, so a new ``BackupDryRunError`` case has to be given a code
    /// here rather than inheriting one.
    ///
    /// The exit codes follow from the codes: `set_busy` is 2 and
    /// `repository_offline` is 3, the same as `run-set` and `purge preview`.
    public static func classifyBackupDryRun(_ error: any Error, setId: UUID) -> CLIFailure {
        guard let dryRunError = error as? BackupDryRunError else {
            return classify(error)
        }
        switch dryRunError {
        case .noPrimary:
            return CLIFailure(
                code: .configInvalid,
                message: "This backup set has no primary destination.",
                details: CLIErrorDetails(setId: setId)
            )
        case .busy:
            return setBusy(setId: setId)
        case .lockUnusable(let detail):
            // Not `set_busy`, for the reason `classifyPurgeOperation` gives:
            // waiting does not fix an unopenable lock directory (#110).
            return CLIFailure(
                code: .internalError,
                message: bounded(
                    "The backup-set lock could not be used: \(detail). "
                        + "Check the permissions on the Restic Station data directory."
                ),
                details: CLIErrorDetails(setId: setId)
            )
        case .globalExcludesUnusable(let reason):
            // The same refusal a real backup records, and the same repair:
            // `excludes show` explains it, `excludes reset` replaces the file.
            return CLIFailure(
                code: .configInvalid,
                message: bounded("A backup of this set would be refused: \(reason)"),
                details: CLIErrorDetails(setId: setId)
            )
        case .attention(let attention, let destinationId, let message):
            return CLIFailure(
                code: attention.code,
                message: bounded(message),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .secretUnavailable(let destinationId, let message):
            return CLIFailure(
                code: .secretUnavailable,
                message: bounded(message),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .offline(let destinationId, let reason):
            return CLIFailure(
                code: .repositoryOffline,
                message: bounded("The primary destination is offline: \(reason)"),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .probeFailed(let destinationId, let exitClass),
             .resticFailed(let destinationId, let exitClass):
            let failure = classify(exitClass: exitClass, setId: setId, destinationId: destinationId)
            // The generic wording sends the caller to "the run log", which
            // a dry run deliberately never writes. Keep the code, details
            // and restic's own error text; say where the output went.
            let message: String
            switch exitClass {
            case .fatal(let stderrSummary):
                let trimmed = stderrSummary.trimmingCharacters(in: CharacterSet(charactersIn: ". \n"))
                message = (trimmed.isEmpty ? "restic reported a fatal error" : trimmed)
                    + ". A dry run keeps no run log, so this is all of restic's output that was kept."
            case .other(let code):
                message = "restic exited unexpectedly (code \(code)). "
                    + "A dry run keeps no run log, so there is no further output to open."
            case .success, .successUnverified, .warningIncompleteRead,
                 .repoDoesNotExist, .repoLocked, .wrongPassword:
                return failure
            }
            return CLIFailure(code: failure.code, message: bounded(message), details: failure.details)
        case .resticDidNotRun(let destinationId, let runnerError):
            let failure = classify(runnerError)
            var details = failure.details
            details.setId = setId
            details.destinationId = destinationId
            return CLIFailure(code: failure.code, message: failure.message, details: details)
        case .notADryRun:
            return CLIFailure(
                code: .internalError,
                message: "Refused: the command was about to run without --dry-run, which would be a real backup.",
                details: CLIErrorDetails(setId: setId)
            )
        case .unconfirmed(let destinationId, let reason):
            return CLIFailure(
                code: .internalError,
                message: bounded(
                    "The dry run could not be confirmed: \(reason). "
                        + "Check the repository's snapshots before relying on this result."
                ),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        }
    }

    /// Error mapping for `snapshots list` and `retention preview` (#80).
    /// Enumerated with no `default:`, like ``classifyBackupDryRun(_:setId:)``,
    /// whose wording it shares: neither command keeps a run log.
    public static func classifyRepositoryQuery(_ error: any Error, setId: UUID) -> CLIFailure {
        guard let queryError = error as? RepositoryQueryError else {
            return classify(error)
        }
        switch queryError {
        case .busy:
            return setBusy(setId: setId)
        case .lockUnusable(let detail):
            return classifyBackupDryRun(BackupDryRunError.lockUnusable(detail), setId: setId)
        case .noRetentionPolicy:
            // The invariant that `forget` never runs without a keep rule,
            // previewed or not (`cli-json.md` §Confirmation capabilities).
            return CLIFailure(
                code: .operationNotAllowed,
                message: "This backup set has no retention policy with a keep rule, so there is nothing to preview.",
                details: CLIErrorDetails(setId: setId)
            )
        case .attention(let attention, let destinationId, let message):
            return classifyBackupDryRun(
                BackupDryRunError.attention(attention, destinationId: destinationId, message: message), setId: setId
            )
        case .secretUnavailable(let destinationId, let message):
            return classifyBackupDryRun(
                BackupDryRunError.secretUnavailable(destinationId: destinationId, message: message), setId: setId
            )
        case .offline(let destinationId, let reason):
            return CLIFailure(
                code: .repositoryOffline,
                message: bounded("The destination is offline: \(reason)"),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .probeFailed(let destinationId, let exitClass):
            return classifyBackupDryRun(
                BackupDryRunError.probeFailed(destinationId: destinationId, exitClass), setId: setId
            )
        case .resticFailed(let destinationId, let exitClass):
            return classifyBackupDryRun(
                BackupDryRunError.resticFailed(destinationId: destinationId, exitClass), setId: setId
            )
        case .resticDidNotRun(let destinationId, let runnerError):
            return classifyBackupDryRun(
                BackupDryRunError.resticDidNotRun(destinationId: destinationId, runnerError), setId: setId
            )
        case .unreadableOutput(let destinationId, let reason):
            return CLIFailure(
                code: .internalError,
                message: bounded("restic's answer could not be read: \(reason)"),
                details: CLIErrorDetails(setId: setId, destinationId: destinationId)
            )
        case .notAPreview:
            return CLIFailure(
                code: .internalError,
                message: "Refused: the retention command was about to run without --dry-run or with --prune.",
                details: CLIErrorDetails(setId: setId)
            )
        }
    }

    /// A reclaim that could not establish whether `mirror` is caught up
    /// (#111). Same code, exit code and `details` as the same failure in
    /// `snapshots list`; `details.destinationId` names the destination that
    /// failed, which is often the primary rather than the mirror the caller
    /// addressed. The message names it too: "wrong password" beside the
    /// mirror's name alone would have the mirror's correct one replaced.
    public static func classifyMirrorCheck(
        _ error: RepositoryQueryError,
        set: BackupSet,
        mirror: Destination
    ) -> CLIFailure {
        let failure = classifyRepositoryQuery(error, setId: set.id)
        let culprit: String
        if let failed = set.destinations.first(where: { $0.id == error.destinationId }) {
            culprit = failed.isPrimary
                ? "The problem is with the primary, \"\(failed.label)\": "
                : "The problem is with \"\(failed.label)\": "
        } else {
            culprit = ""
        }
        let detail: String
        switch error {
        case .probeFailed(_, .fatal(let stderrSummary)), .resticFailed(_, .fatal(let stderrSummary)):
            // Not the shared wording, which speaks of a dry run.
            detail = stderrSummary.isEmpty ? "restic reported a fatal error" : stderrSummary
        case .probeFailed(_, .other(let code)), .resticFailed(_, .other(let code)):
            detail = "restic exited unexpectedly (code \(code))"
        case .busy, .lockUnusable, .noRetentionPolicy, .attention, .secretUnavailable, .offline, .probeFailed,
             .resticDidNotRun, .resticFailed, .unreadableOutput, .notAPreview:
            detail = failure.message
        }
        return CLIFailure(
            code: failure.code,
            message: bounded(
                "Could not confirm that mirror \"\(mirror.label)\" is caught up with its primary, "
                    + "so it was not pruned. \(culprit)\(detail)"
            ),
            details: failure.details
        )
    }

    /// Error mapping for `retention plan` and for a `retention apply` that
    /// stopped before it spent its token (#82). Nothing was removed.
    public static func classifyRetention(_ error: any Error, set: BackupSet) -> CLIFailure {
        guard let retentionError = error as? RetentionError else { return classify(error) }
        let details = CLIErrorDetails(setId: set.id)
        let newPlan = "Nothing was removed. Run retention plan again."
        switch retentionError {
        case .unavailableInThisBuild:
            return CLIFailure(
                code: .operationNotAllowed, message: ManualRetentionApplyAvailability.reason, details: details
            )
        case .noRetentionPolicy:
            return CLIFailure(
                code: .operationNotAllowed,
                message: "This backup set has no retention policy with a keep rule, so there is nothing to apply.",
                details: details
            )
        case .noPrimary:
            return CLIFailure(
                code: .configInvalid, message: "This backup set has no primary destination.", details: details
            )
        case .busy:
            return CLIFailure(
                code: .setBusy,
                message: "Another operation on this machine is using this backup set, removing data or saving a preview. "
                    + "Nothing was removed.",
                details: details
            )
        case .lockUnusable(let detail):
            return classifyRepositoryQuery(RepositoryQueryError.lockUnusable(detail), setId: set.id)
        case .resticUnavailable:
            return CLIFailure(
                code: .resticNotFound,
                message: "The restic executable could not be identified, so nothing was removed. "
                    + "Restore the configured restic binary and try again.",
                details: details
            )
        case .previewRequired:
            return CLIFailure(
                code: .previewRequired,
                message: "This is not a retention plan token for this backup set on this machine. \(newPlan)",
                details: details
            )
        case .previewExpired:
            return CLIFailure(
                code: .previewExpired, message: "The retention plan has expired. \(newPlan)", details: details
            )
        case .previewAlreadyUsed:
            return CLIFailure(
                code: .previewAlreadyUsed,
                message: "This retention plan was already used, or no longer matched when it was tried. "
                    + "Run retention plan again.",
                details: details
            )
        case .previewStale(let destinationId, let reason):
            return CLIFailure(
                code: .previewStale,
                message: "The retention plan is out of date: \(sentence(reason)) \(newPlan)",
                details: CLIErrorDetails(setId: set.id, destinationId: destinationId)
            )
        case .tokenStoreUnusable(let detail):
            return CLIFailure(
                code: .internalError,
                message: "The confirmation store could not be used: \(sentence(detail)) Nothing was removed.",
                details: details
            )
        case .query(let queryError):
            let failure = classifyRepositoryQuery(queryError, setId: set.id)
            guard let failed = set.destinations.first(where: { $0.id == queryError.destinationId }) else {
                return failure
            }
            return CLIFailure(
                code: failure.code,
                message: "Nothing was removed. The problem is with \(failed.isPrimary ? "the primary, " : "")"
                    + "\"\(failed.label)\": \(failure.message)",
                details: failure.details
            )
        case .refused(let destinationId, let reason):
            return CLIFailure(
                code: .operationNotAllowed,
                message: "Nothing was removed. \(reason)",
                details: CLIErrorDetails(setId: set.id, destinationId: destinationId)
            )
        case .auditBlocked(let reason, let runId):
            return CLIFailure(
                code: .operationCompletedAuditFailed,
                message: "Nothing was removed. An earlier destructive operation has incomplete audit evidence: "
                    + "\(sentence(reason)) Inspect the repositories and reconcile run history before retrying.",
                details: CLIErrorDetails(setId: set.id, runId: runId)
            )
        case .historyUnusable(let reason):
            return CLIFailure(
                code: .internalError,
                message: "Nothing was removed. Run history could not be used: \(sentence(reason)) "
                    + "Check the permissions on the Restic Station data directory.",
                details: details
            )
        }
    }

    /// Error mapping for a `retention apply` that spent its token, or `nil`
    /// when it finished. `unknown` counts as changed: the caller must assume
    /// it, and so must this.
    ///
    /// None of these is retryable, whatever stopped the request: the token is
    /// spent, so the identical request can only be refused.
    public static func classifyRetention(_ report: RetentionApplyReport, set: BackupSet) -> CLIFailure? {
        guard let stopped = report.stoppedAt else { return nil }
        let label = set.destinations.first { $0.id == stopped.destinationId }?.label ?? "a destination"
        // An applied destination whose run record could not be finished is the
        // one that stopped the request, so it is not a completed one.
        let completed = report.destinations.filter { $0.outcome == .applied && $0.finished }.map(\.destinationId)
        let unattempted = report.destinations.filter { $0.outcome == .notAttempted }.map(\.destinationId)
        let changed = report.destinations.contains(where: \.mayHaveChanged)
        let code: CLIErrorCode
        switch stopped.failure {
        case .auditIncomplete:
            code = .operationCompletedAuditFailed
        case .planChanged, .historyUnusable, .failed, nil:
            if changed {
                code = .retentionPartiallyApplied
            } else if stopped.failure == .planChanged {
                code = .previewStale
            } else if stopped.failure == .historyUnusable {
                code = .internalError
            } else {
                code = .resticFailed
            }
        }
        let state = changed
            ? "Retention did not finish: \(completed.count) of \(report.destinations.count) destinations are done, "
                + "\(unattempted.count) were not attempted."
            : "Retention did not run and nothing was removed."
        return CLIFailure(
            code: code,
            message: "\(state) Stopped at \"\(label)\": \(sentence(stopped.message ?? "no reason was recorded")) "
                + "This plan is spent.",
            details: CLIErrorDetails(
                setId: set.id, destinationId: stopped.destinationId, runId: stopped.runId,
                completedDestinationIds: changed ? completed : nil,
                unattemptedDestinationIds: changed ? unattempted : nil
            )
        )
    }

    /// `text` ending in exactly one full stop.
    private static func sentence(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: ". \n")) + "."
    }

    public static func invalidArguments(_ message: String) -> CLIFailure {
        CLIFailure(code: .invalidArguments, message: bounded(message))
    }

    public static func setNotFound(setId: UUID) -> CLIFailure {
        CLIFailure(
            code: .setNotFound,
            message: "No backup set with id \(setId).",
            details: CLIErrorDetails(setId: setId)
        )
    }

    public static func setDisabledHere(setId: UUID, machineId: String) -> CLIFailure {
        CLIFailure(
            code: .setDisabledHere,
            message: "Backup set \(setId) is switched off for machine “\(machineId)”.",
            details: CLIErrorDetails(setId: setId, machineId: machineId)
        )
    }

    public static func destinationNotFound(setId: UUID, destinationId: UUID) -> CLIFailure {
        CLIFailure(
            code: .destinationNotFound,
            message: "Destination \(destinationId) does not belong to backup set \(setId).",
            details: CLIErrorDetails(setId: setId, destinationId: destinationId)
        )
    }

    public static func destinationDisabledHere(
        setId: UUID,
        destinationId: UUID,
        machineId: String
    ) -> CLIFailure {
        CLIFailure(
            code: .destinationDisabledHere,
            message: "Destination \(destinationId) is switched off for machine “\(machineId)”.",
            details: CLIErrorDetails(setId: setId, destinationId: destinationId, machineId: machineId)
        )
    }

    public static func runNotFound(runId: String) -> CLIFailure {
        CLIFailure(
            code: .runNotFound,
            message: "No run with id \(bounded(runId)).",
            details: CLIErrorDetails(runId: bounded(runId))
        )
    }

    public static func setBusy(setId: UUID) -> CLIFailure {
        CLIFailure(
            code: .setBusy,
            message: "Another operation for this backup set is already running.",
            details: CLIErrorDetails(setId: setId)
        )
    }

    /// Classifies a failed restic search.
    ///
    /// The three-way discrimination deliberately mirrors
    /// `ResticPathResolution.resticNotFoundMessage(paths:result:)`, which
    /// builds the prose for exactly these cases — the caller passes that
    /// message straight in rather than having a second, subtly different
    /// wording grow here. Splitting "nothing installed" from "installed but
    /// unusable" is the whole point of issue #50's work; the code must not
    /// re-flatten it.
    public static func resticUnavailable(
        result: ResticDiscoveryResult,
        message: String
    ) -> CLIFailure {
        if let tooOld = result.firstTooOld {
            return CLIFailure(
                code: .resticUnsupported,
                message: bounded(message),
                details: CLIErrorDetails(
                    versionFound: tooOld.version.map(boundedVersion),
                    versionSupported: ResticDiscovery.minimumVersion
                )
            )
        }
        if let first = result.rejected.first, case .unusable = first.outcome {
            // Ran, and is not restic. `versionFound` stays nil — there was
            // no version to find, and inventing one would be a lie a caller
            // could branch on.
            return CLIFailure(
                code: .resticUnsupported,
                message: bounded(message),
                details: CLIErrorDetails(versionSupported: ResticDiscovery.minimumVersion)
            )
        }
        return CLIFailure(code: .resticNotFound, message: bounded(message))
    }

    /// Wraps whatever `ConfigStore.load()` threw. The underlying error is
    /// bounded, not embedded whole: a `DecodingError`'s description carries
    /// an `NSDebugDescription` that quotes the offending bytes.
    public static func configInvalid(underlying: any Error) -> CLIFailure {
        if let configError = underlying as? ConfigError {
            // Classified for its code and details, then re-prefixed: this is
            // the *load* path, and dropping the prefix would both regress
            // human mode (the old `HelperExit.fail` interpolated the same
            // `description` behind it) and leave the message silent about
            // which file failed — `config_invalid` also covers `machine.json`.
            let classified = classify(configError)
            return CLIFailure(
                code: classified.code,
                message: "could not load configuration: \(configError.description)",
                details: classified.details
            )
        }
        // Wording preserved verbatim from the `HelperExit.fail` call sites
        // this replaced, so human mode stays byte-identical. Only the cap is
        // new — and the message it caps is a `DecodingError` description
        // that quotes the offending bytes.
        return CLIFailure(
            code: .configInvalid,
            message: bounded("could not load configuration: \(underlying)")
        )
    }

    /// `machine.json` could not be read.
    ///
    /// Reported as ``CLIErrorCode/configInvalid`` rather than as its own
    /// code: it is a configuration file on this host that will not load, the
    /// caller's remedy is the same class of action, and `message` names
    /// which of the two files it was. A separate code would be a
    /// distinction no caller could act on differently.
    ///
    /// The path stays in `message` and out of `details` — a data-directory
    /// path carries a home directory, and `details` is the half of the
    /// envelope that promises to be safe to log.
    /// `underlying` is optional because one caller reaches this having
    /// already decided the identity is unusable without holding the error
    /// that says why — and a message that names the file is still the right
    /// answer there, just a shorter one.
    public static func machineIdentityUnreadable(path: String, underlying: (any Error)? = nil) -> CLIFailure {
        let reason = underlying.map { ": \($0)" } ?? ""
        return CLIFailure(
            code: .configInvalid,
            message: bounded("could not read this machine's identity (\(path))\(reason)")
        )
    }

    /// A run's `metadata.json` could not be read.
    ///
    /// "Absent" and "corrupt" are different answers to the caller — one
    /// means the id is wrong, the other means this host's state is damaged —
    /// so they are separated here rather than collapsed into one message the
    /// caller would have to read.
    public static func runUnreadable(runId: String, underlying: any Error) -> CLIFailure {
        if isFileNotFound(underlying) {
            return .runNotFound(runId: runId)
        }
        return CLIFailure(
            code: .internalError,
            message: bounded("could not read run \"\(runId)\": \(underlying)"),
            details: CLIErrorDetails(runId: bounded(runId))
        )
    }

    /// A local state file this host owns could not be read. Not the
    /// caller's fault and not something a retry fixes.
    public static func stateUnreadable(_ message: String) -> CLIFailure {
        CLIFailure(code: .internalError, message: bounded(message))
    }

    /// Whether an error means "that file is not there", across both
    /// Foundation implementations. `CocoaError` is what `Data(contentsOf:)`
    /// throws on Darwin *and* on swift-corelibs-foundation, so one check
    /// covers macOS and Linux.
    static func isFileNotFound(_ error: any Error) -> Bool {
        (error as? CocoaError)?.code == .fileReadNoSuchFile
            || (error as NSError).domain == NSCocoaErrorDomain
            && (error as NSError).code == NSFileReadNoSuchFileError
    }
}

// MARK: - Mapping Core's typed errors

extension CLIFailure {

    /// The single place a typed domain error becomes a classified failure.
    ///
    /// Everything Core can `throw` on a path a CLI command reaches goes
    /// through here, so a new error case shows up as one edit rather than as
    /// a wrong code in whichever command happened to catch it. Anything
    /// unrecognised lands on ``CLIErrorCode/internalError`` with a bounded
    /// message rather than being guessed at from its English text.
    public static func classify(_ error: any Error) -> CLIFailure {
        switch error {
        case let failure as CLIFailure:
            return failure

        case let configError as ConfigError:
            return classify(configError)

        case let runnerError as ResticRunnerError:
            return classify(runnerError)

        case let secretError as SecretStoreError:
            return classify(secretError)

        case let storeError as ConfigStoreError:
            // A failed rename during save. Not "your config is invalid" —
            // the config was fine and the filesystem was not.
            return CLIFailure(code: .internalError, message: bounded(storeError.description))

        default:
            return CLIFailure(code: .internalError, message: bounded("\(error)"))
        }
    }

    static func classify(_ error: ConfigError) -> CLIFailure {
        switch error {
        case .newerVersion(let found, let supported):
            return CLIFailure(
                code: .configInvalid,
                message: error.description,
                details: CLIErrorDetails(
                    versionFound: String(found),
                    versionSupported: String(supported)
                )
            )
        case .remoteMaintenanceRequiresSFTP, .notExactlyOnePrimaryDestination,
             .duplicateIdentifier, .emptySources, .relativeSourcePath,
             .emptyPurgeExcludePattern, .invalidSchedule,
             .invalidStalenessWarningDays, .invalidReadDataSubsetSlices,
             .invalidMachineIdKey, .relativeOverrideSourcePath,
             .nonCanonicalSourcePath, .nonCanonicalOverrideSourcePath,
             .notExactlyOnePrimaryDestinationForMachine:
            // Every other case is a validation failure of a config this
            // build *can* read. They are one code on purpose: a caller
            // fixes them all the same way — edit config.json — and the
            // per-field detail is in `message`, which is where a human
            // needs it. Enumerated (no `default`) so a future `ConfigError`
            // case must be classified here deliberately rather than
            // inheriting this collapse by omission.
            return CLIFailure(code: .configInvalid, message: bounded(error.description))
        }
    }

    static func classify(_ error: ResticRunnerError) -> CLIFailure {
        switch error {
        case .secretsNotConfigured(let destinationId):
            return CLIFailure(
                code: .secretNotConfigured,
                message: error.userFacingMessage,
                details: CLIErrorDetails(
                    destinationId: destinationId,
                    resticCategory: error.category
                )
            )
        case .secretsUnavailable(let destinationId):
            return CLIFailure(
                code: .secretUnavailable,
                message: error.userFacingMessage,
                details: CLIErrorDetails(
                    destinationId: destinationId,
                    resticCategory: error.category
                )
            )
        case .secretsStoreUnusable(let destinationId):
            return CLIFailure(
                code: .secretStoreUnusable,
                message: error.userFacingMessage,
                details: CLIErrorDetails(
                    destinationId: destinationId,
                    resticCategory: error.category
                )
            )
        case .cloudRepositoryNotHydrated(let destinationId, _):
            return CLIFailure(
                code: .cloudRepositoryNotHydrated,
                message: error.userFacingMessage,
                details: CLIErrorDetails(
                    destinationId: destinationId,
                    resticCategory: error.category
                )
            )
        case .launchFailed:
            return CLIFailure(
                code: .resticNotFound,
                message: error.userFacingMessage,
                details: CLIErrorDetails(resticCategory: error.category)
            )
        case .timedOut:
            // `resticCategory` is deliberately not published here, and this
            // is the one case where it would have to be. It answers "does
            // this write a `.failed` run record" — the engine's question,
            // and for a timeout the answer is yes, the operation did not
            // complete. `retryable` answers "can the caller repeat the
            // identical request" — and for a timeout the answer is also
            // yes. Publishing `terminal` beside `retryable: true` would read
            // as advice it is not.
            return CLIFailure(code: .operationTimedOut, message: error.userFacingMessage)
        }
    }

    static func classify(_ error: SecretStoreError) -> CLIFailure {
        // The acceptance criterion is that the macOS keychain backend and
        // the Linux file backend map to the *same* logical code — and they
        // do: this split is by condition, not by backend. It is `retryable`
        // that forces it, and the question each case answers is the same
        // one: can the caller repeat this identical request and get a
        // different answer?
        //
        //   - `backendFailed` — yes. The backend answered badly and may
        //     answer well later (a locked login keychain at a pre-login
        //     tick, a transient I/O error, a lock held by a stuck peer).
        //   - `itemNotFound` — no. A stable fact about this host until
        //     someone runs `secret set`.
        //   - `storeUnusable` — no. The store cannot be consulted at all
        //     until a file, mode, owner, format, or environment variable
        //     changes (#96). Before it existed these arrived as
        //     `backendFailed`, so a refusal that had already printed the
        //     exact `chmod` to run was published as `retryable: true`.
        //   - `lockUnusable` — no, and deliberately not `set_busy` for the
        //     same reason (#110): waiting does not fix it.
        //
        // The backend's own diagnostic text stays in `message`, bounded,
        // and never reaches `details`.
        switch error {
        case .itemNotFound:
            return CLIFailure(code: .secretNotConfigured, message: error.description)
        case .lockUnusable:
            return CLIFailure(
                code: .internalError,
                message: bounded(
                    "The secrets mutation lock could not be used: \(error.description). "
                        + "Check the permissions on the Restic Station data directory."
                )
            )
        case .storeUnusable:
            return CLIFailure(code: .secretStoreUnusable, message: error.description)
        case .backendFailed:
            return CLIFailure(code: .secretUnavailable, message: error.description)
        }
    }

    /// restic ran to completion and reported a failure.
    ///
    /// Separate from ``classify(_:)-(any Error)`` because a ``ResticExitClass``
    /// is not an `Error` — it is a *result*, and only the caller knows
    /// whether a given one counts as a failure at all
    /// (``ResticExitClass/warningIncompleteRead`` is a successful backup).
    public static func classify(
        exitClass: ResticExitClass,
        setId: UUID? = nil,
        destinationId: UUID? = nil,
        diagnosticReference: String? = nil
    ) -> CLIFailure {
        let code: CLIErrorCode
        var resticExitCode: Int32?
        switch exitClass {
        case .repoDoesNotExist:
            code = .repositoryNotInitialized
            resticExitCode = 10
        case .repoLocked:
            code = .repositoryLocked
            resticExitCode = 11
        case .wrongPassword:
            code = .secretRejected
            resticExitCode = 12
        case .other(let raw):
            code = .resticFailed
            resticExitCode = raw
        case .fatal:
            code = .resticFailed
            resticExitCode = 1
        case .successUnverified:
            // restic exited 0, but the output a caller needed was cut by the
            // bounded drain (#150). A local process-plumbing failure, not
            // restic's; the real exit code is kept.
            code = .internalError
            resticExitCode = 0
        case .success, .warningIncompleteRead:
            // Not failures. Reaching here means a caller asked for a
            // classification of something that succeeded; say so plainly
            // rather than inventing a plausible-looking code.
            code = .internalError
            resticExitCode = nil
        }
        return CLIFailure(
            code: code,
            message: bounded(exitClass.userFacingMessage),
            details: CLIErrorDetails(
                setId: setId,
                destinationId: destinationId,
                resticExitCode: resticExitCode,
                resticCategory: exitClass.category,
                diagnosticReference: diagnosticReference
            )
        )
    }
}

// MARK: - CLISuccessEnvelope

/// The exact document a `--json` command writes to stdout when it succeeds
/// (`docs/cli-json.md`, issue #79).
///
/// ```json
/// { "schemaVersion": 1, "ok": true, "data": { … } }
/// ```
///
/// Deliberately the same three top-level keys as ``CLIErrorEnvelope``, with
/// `data` where that has `error`. A caller reads `ok` once and knows which
/// key to look in — it never has to probe for the presence of `error`, and
/// never has to know which command it called to know the shape.
///
/// **This replaced a bare payload**, so it is a breaking change for anyone
/// who was reading `.health` rather than `.data.health`. The migration note
/// is in `docs/cli-json.md` §Migrating from the unwrapped shape.
public struct CLISuccessEnvelope<Payload: Encodable>: Encodable {

    /// Shared with ``CLIErrorEnvelope/schemaVersion`` on purpose: the two
    /// are one contract with two branches, and a caller that has pinned
    /// `schemaVersion: 1` has pinned both. Bumping one without the other
    /// would mean a document whose version says nothing about half the
    /// shapes it can take.
    public static var schemaVersion: Int { CLIErrorEnvelope.schemaVersion }

    public let schemaVersion: Int
    /// Always `true`. Present so `ok` is the single discriminator rather
    /// than "does an `error` key exist".
    public let ok: Bool
    public let data: Payload

    public init(_ data: Payload) {
        self.schemaVersion = Self.schemaVersion
        self.ok = true
        self.data = data
    }
}

// MARK: - CLIErrorEnvelope

/// The exact document a `--json` command writes to stdout when it fails.
///
/// ```json
/// {
///   "schemaVersion": 1,
///   "ok": false,
///   "error": {
///     "code": "repository_locked",
///     "message": "The repository is locked by another operation. …",
///     "retryable": true,
///     "details": { "destinationId": "…" }
///   }
/// }
/// ```
///
/// `ok` is always `false` — an envelope is only ever produced for a failure.
/// It is present so a caller can branch on one field without first checking
/// whether `error` exists, and so the success shapes #79 introduces can
/// carry the same discriminator.
public struct CLIErrorEnvelope: Encodable, Equatable, Sendable {

    /// Bumped only for a **breaking** change to the envelope's shape.
    /// Adding a ``CLIErrorCode`` case or a ``CLIErrorDetails`` field is
    /// additive and does not bump it — see the note on ``CLIErrorCode``.
    public static let schemaVersion = 1

    public struct ErrorBody: Encodable, Equatable, Sendable {
        public let code: CLIErrorCode
        public let message: String
        public let retryable: Bool
        public let details: CLIErrorDetails?
    }

    public let schemaVersion: Int
    public let ok: Bool
    public let error: ErrorBody

    public init(_ failure: CLIFailure) {
        self.schemaVersion = Self.schemaVersion
        self.ok = false
        self.error = ErrorBody(
            code: failure.code,
            message: failure.message,
            retryable: failure.retryable,
            details: failure.details.isEmpty ? nil : failure.details
        )
    }
}
