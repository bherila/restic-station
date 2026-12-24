# The `--json` contract

**Normative.** The contract in this document is what automated callers of
`restic-station-helper` are entitled to rely on. Implemented by
`Core/Sources/ResticStationCore/Support/CLIError.swift` (classification) and
`Helper/Sources/HelperOutput.swift` (rendering); pinned by
`Core/Tests/…/Support/CLIErrorTests.swift`,
`Helper/Tests/HelperTests/CLIErrorEnvelopeTests.swift`, and
`scripts/headless-cli-test.sh` §8.

## Why it exists

Exit codes are deliberately coarse — `0` ok, `1` error, `2` busy, `3` offline
(`HelperExitCode`). That is the right shape for `&&` in a shell and useless for
an agent that must distinguish "this set does not exist" from "the repository
is locked" from "the password could not be read".

Rather than allocate a new exit code per failure — which would break every
existing caller — the precise classification moves into the JSON payload and
**the exit code stays exactly what it always was**.

## The two envelopes

Every `--json` command emits exactly one document with the same three
top-level keys. `ok` is the only discriminator a caller needs — it never has
to probe for the presence of a key, and never has to know which command it
called to know the shape.

```json
{ "schemaVersion": 1, "ok": true,  "data":  { … } }
{ "schemaVersion": 1, "ok": false, "error": { … } }
```

`schemaVersion` covers both branches: they are one contract, and a caller
that has pinned `1` has pinned both.

The wrapping happens in one place (`CLIJSON.print`), which is what stops it
from being something each command has to remember. `config export` is the
single deliberate exception — it emits the exported `config.json` document
itself, unwrapped, because its output is meant to be fed straight back into
`config import`.

## Command matrix

| Command | `--json` | Payload (`data`) |
|---|---|---|
| `version` | ✅ | `{ name, version, platform, configSchemaVersion }` — the last is the newest `config.json` schema this binary reads and writes |
| `capabilities` | ✅ | `{ capabilitiesVersion, application, platform, configSchema, restic, features, scheduler, secretBackend, safetyClasses, commands }` — see §`capabilities` below |
| `status` | ✅ | `StatusReport` — see `data-model.md` §`status --json` |
| `sets list` | ✅ | array of set entries — `data-model.md` §`sets list --json` |
| `runs list` | ✅ | array of `RunIndexEntry` |
| `runs show <id>` | ✅ | `RunMetadata` |
| `config show` | ✅ | effective-config report |
| `config validate` | ✅ | `{ machineId, errors, warnings, effective, nothingRunsHere }` |
| `excludes show` | ✅ | this host's global exclusion list — `data-model.md` §`excludes show --json` |
| `config upgrade` | ✅ | `{ fromVersion, toVersion, migrated, backupFile, message }` — migrates `config.json` to this binary's schema now; `migrated: false` (with `backupFile`/`message` `null`) when it was already current. A migration that could not be written is `internal_error` |
| `config acknowledge-migration` | ✅ | `{ hadMigration, fromVersion, toVersion, acknowledgedAt }` — clears the warning `status` raises for this machine's last schema migration (`configMigration`); `hadMigration: false` and nulls when none was recorded |
| `probe-repo` | ✅ | `{ setId, destinationId, label, outcome, reachable, reason }` |
| `snapshots list` | ✅ | `{ setId, destination, totalCount, limit, pathsIncluded, snapshots }` — see §`snapshots list` below |
| `retention preview` | ✅ | `{ setId, destination, previewedAt, policy, keepCount, removeCount, pathsIncluded, groups, mirror, fingerprint, warnings }` — see §`retention preview` below |
| `backup dry-run` | ✅ | `{ operation, setId, setName, primary, outcome, resticExitCode, cloudFilesExcluded, excludeCaches, excludePatternCount, summary, warnings }` — see §`backup dry-run` below |
| `secret list` | ✅ | array of `{ destId, label, setName, hasPassword, secretEnvCount }` — only destinations that have something stored, the same set human mode prints |
| `cli status` | ✅ | `CLIInstaller.Status` |
| `fda-check` | ✅ | `{ applicable, granted, probedPath, checkedAt, context }` |
| `purge preview` | ✅ | array of per-destination purge plans: matched/changed/unattributed snapshots and patterns |
| `sync plan` | ✅ | `{ setId, groupId, copies, removals, conflicts, backupSourceCount, previewToken?, changes?, excluded, excludedPaths? }`; paths/hashes only with `--include-paths`, no token when conflicts exist; `excluded` counts the topmost entries left out because the set's backup excludes them, `excludedPaths` names the first 10; a change may carry a `reason` |
| `sync status` | ✅ | `{ groupId, status, operationId?, lastSynchronizedAt?, canCancel, recovery?, warnings }`; local state only, recovery locations and filename mappings only with `--include-paths` |
| `sync apply` | ✅ | same synchronization status, after token-gated reconciliation and full-scope backup |
| `sync recover` | ✅ | same status, after resuming the recorded operation; `--cancel-unstarted` only releases an operation that never entered installation |
| `sync endpoint` | ✅ | Hidden, versioned trusted SSH protocol; not a public automation surface. No repository credentials. |
| `purge apply` | ✅ | `{ setId, status, children }` for the token-gated destructive purge |
| `maintenance prune` | ✅ | `{ setId, destinationId, label, dryRun, status, confirmationBinding, destinationFingerprint }` for standalone pack reclamation; `confirmationBinding` is an opaque, short-lived token present only for a dry run that completed (`success` or `warning`), and `destinationFingerprint` binds that preview to the displayed destination |
| `config export` | — | **Unwrapped by design.** The exported config document itself, so it round-trips into `config import`. An older-schema `config.json` is refused (exit 1, nothing written) with a pointer to `config upgrade` (#191). |
| `timer status` (Linux) | — | **Human-only.** Its report is narrative assembled while probing; the machine-readable equivalent is `status --json`'s `.scheduler`, in the same problem vocabulary. |
| `print-password` | — | Hidden; exists for `RESTIC_PASSWORD_COMMAND` and writes a secret to stdout. |
| `tick`, `run-set`, `restore`, `init-secondary`, `unlock`, `config import`, `secret set`/`set-env`/`rm`, `excludes enable`/`disable`/`add`/`remove`/`set`/`reset`, `cli install`/`uninstall`, `timer install`/`uninstall` | — | Mutating, not inspection. Progress is a human/log concern; the machine-readable record of what happened is the run record (`runs show --json`). |

Two payload notes that are easy to get wrong:

- **`probe-repo` reports offline as a success.** `outcome: "offline"` with
  `ok: true` and exit 3. An unplugged drive is a destination's expected
  state, not a fault — an error envelope would make a sleeping NAS
  indistinguishable from a broken config. Branch on `outcome`. The one
  probe failure that is *not* published this way is a secret pre-flight
  that refused permanently: nothing is stored for the destination, or the
  store will not be read at all. Those get the error envelope
  (`secret_not_configured` / `secret_store_unusable`, exit 1), because
  `ok: true` at exit 3 means "try later" and neither will ever succeed
  unattended.
- **`backup dry-run` publishes no paths.** No source, file name or
  repository URL, and no snapshot id: restic prints a `snapshot_id` for a
  dry run too, for a snapshot it never saved. `outcome` is `success` or
  `warning` (restic exit 3: some files could not be read, and the figures
  leave them out). Every `summary` figure is restic's own, `null` when restic
  left it out. A busy set is `set_busy` (exit 2), an offline primary
  `repository_offline` (exit 3), and a dry run that restic did not confirm
  (`"dry_run": true` on its summary) is `internal_error` — see
  `restic-cli.md` §backup dry-run.

  ```json
  { "operation": "backup-dry-run", "setId": "…", "setName": "Projects",
    "primary": { "id": "…", "label": "Primary" },
    "outcome": "success", "resticExitCode": 0,
    "cloudFilesExcluded": false, "excludeCaches": true, "excludePatternCount": 165,
    "summary": { "filesNew": 2, "filesChanged": 0, "filesUnmodified": 0,
                 "dirsNew": 8, "dirsChanged": 0, "dirsUnmodified": 0,
                 "totalFilesProcessed": 2, "totalBytesProcessed": 8,
                 "dataAdded": 4472, "dataAddedPacked": 3435 },
    "warnings": [] }
  ```
- **`snapshots list` and `retention preview` (#80) leave source paths out
  by default.** Each snapshot carries `pathCount`, and `paths` is `null`
  unless the caller passed `--include-paths`: source paths can reveal
  private structure. Neither publishes a repository URL — `destination` is
  `{ id, label, role }`, `role` being `primary` or `secondary`. Both read
  the **addressable** view (`data-model.md` §Two views), like `restore` and
  `probe-repo`: overrides applied, nothing dropped, so a host that switched
  a set or destination off can still inspect its repository. `--dest`
  defaults to the set's primary.

  A snapshot is `{ id, shortId, time, hostname, username, tags, parent,
  pathCount, paths }`; `tags` is `[]` when there are none, `parent` is
  `null` when restic has none. `snapshots list` orders them newest first
  (ties by `id`) and returns at most `--limit` (default 50, 1–1000);
  `totalCount` is how many the repository holds. It takes no set lock, so
  it answers during a backup.

  `retention preview` runs `restic forget --json <policy> --dry-run` — the
  configured policy, never `--prune`, never arbitrary keep values — under
  the set lock (`set_busy`, exit 2). A set with no policy, or one with no
  keep rule, is `operation_not_allowed` before restic runs. `groups` are
  restic's policy groups (`host`, `tags`, `pathCount`, `paths`); each
  `keep` entry carries restic's `reasons` (`"last snapshot"`,
  `"daily snapshot"`, …) and each `remove` entry `reasons: []`.
  `fingerprint` is `sha256:` over the set, destination, configured
  repository URL, policy and the exact keep and remove ids — not the time,
  and never a secret — so two previews of an unchanged plan match. It
  identifies a plan for comparison; **it is not authorization**. A future
  retention apply (#82) binds to the executable, the resolved repository,
  the addressing environment and a secret snapshot through an opaque,
  single-use token kept helper-side, the way `purge preview` does. For a mirror, `mirror` is
  `{ lastSyncedAt, primaryLastSyncedAt, behindPrimary }` from repo-status
  and `warnings` says that a preview is not evidence the mirror is safe to
  prune (scheduled retention prunes a mirror only after that run's copy to
  it succeeds, and manual apply stays contained — #82); it is `null`
  for the primary. Both commands are read-only: no run record, no
  repo-status write for their probe.
- **`fda-check` has three states, not two.** Off macOS, `applicable` is
  `false` and `granted` is `null`. A caller must check `applicable` before
  reading `granted`, exactly as an absent `state/fda-check.json` means
  *unknown* rather than *denied*.

## `capabilities`

`capabilities --json` (#83) is what an agent calls first. Like `version`, it
never loads configuration and creates nothing: it works with no data
directory, with an unreadable `config.json`, from any working directory, and
it reads no secret, probes no repository and touches no scheduler. The one
process it starts is restic discovery's `restic version` over the
well-known locations and `PATH` (a `resticPath` configured on the host is
not read, because reading it would mean loading configuration).

```json
{
  "capabilitiesVersion": 1,
  "application": { "name": "restic-station-helper", "version": "0.1.3" },
  "platform": "macOS",
  "configSchema": { "current": 6 },
  "restic": { "available": true, "version": "0.19.1", "minimumVersion": "0.17.0", "reason": null },
  "features": {
    "backupDryRun": { "available": true, "reason": null },
    "excludeCloudFiles": { "available": true, "reason": null },
    "onlineOnlyFilesRefusedAtKernel": { "available": true, "reason": null },
    "cloudRepositoryDatalessPreflight": { "available": true, "reason": null },
    "purgeRequiresPreviewToken": { "available": true, "reason": null },
    "manualRetentionApply": { "available": false, "reason": "…" }
  },
  "scheduler": { "kind": "launchd", "managedBy": "app" },
  "secretBackend": { "kind": "keychain", "reason": null },
  "safetyClasses": ["readOnly", "localStateWrite", "configurationWrite", "repositoryWrite", "destructive"],
  "commands": [
    { "name": "snapshots list", "json": true, "safetyClass": "localStateWrite", "available": true, "reason": null }
  ]
}
```

- **`capabilitiesVersion`** is bumped only for a breaking change to this
  shape. A new feature key, command or safety class is additive; callers
  ignore what they do not know.
- **Features describe behaviour, not versions.** Each is `{ available,
  reason }`, from a table in code (`CapabilityDocument.build`):
  `excludeCloudFiles` needs macOS and restic 0.19+ (restic on Linux rejects
  the flag, #186); the two online-only protections exist only on macOS;
  `manualRetentionApply` is `false` while #82 keeps it contained.
- **`restic.version`** is reduced to a dotted triple, like `versionFound`
  (§Redaction). `restic.available: false` comes with a `reason`: none found,
  too old, or found but unusable.
- **`secretBackend.kind`** is `keychain` or `file` as
  `RESTIC_STATION_SECRET_BACKEND` selects it, or `null` with a `reason` when
  the variable names neither or selects the keychain on Linux, which the
  helper refuses there; nothing is read from the store.
- **`commands`** is every command in the binary except the hidden
  `print-password`, from `CommandRegistry`. A command built only for the
  other platform (`timer …` on macOS) is listed with `available: false`.
  The helper's tests fail if a command is registered without an entry, so
  this list cannot fall behind `--help`.

**Safety classes are description, not authorization.** Locks, preview
tokens, config validation and secret boundaries stay authoritative. A
command's class is its own effect; the start-up every configuration-reading
command shares (creating `machine.json`) is not counted. Migrating an older
`config.json` is decided by class (#191): `readOnly` and `localStateWrite`
commands read it as the current schema in memory and never rewrite it
(`config validate` warns, and `status` reports `pendingConfigMigration`).
Every class above them migrates the file on load. `scripts/cli-contract-test.sh`
runs each inspecting command against an older config and fails if the file,
`machine.json`, or the migration backup or record changes.

| Class | Means | Commands |
|---|---|---|
| `readOnly` | Changes nothing. | `version`, `capabilities`, `status`, `sets list`, `runs list`/`show`, `config show`/`validate`, `excludes show`, `secret list`, `cli status`, `timer status` |
| `localStateWrite` | Writes local files only: observations or bookkeeping, or an output file the caller named. Never configuration, secrets or a repository. | `probe-repo` (repo-status), `fda-check`, `purge preview` (mints a token), `config acknowledge-migration`, `config export` (`--out` writes the named file), and the repository previews `backup dry-run`, `snapshots list`, `retention preview`: no repository changes, but their secret pre-flight creates, updates or clears `secret-attention-<destId>.json` |
| `configurationWrite` | Changes configuration, stored secrets, the exclusion list, or host integration. | `config import`/`upgrade`, `secret set`/`set-env`/`rm`, `excludes enable`/`disable`/`add`/`remove`/`set`/`reset`, `cli install`/`uninstall`, `timer install`/`uninstall` |
| `repositoryWrite` | Writes to a repository or restores from one. | `init-secondary`, `restore`, `unlock` |
| `destructive` | Can remove repository data or replace/remove live source files. | `tick`, `run-set` (scheduled retention runs inside a backup), `purge apply`, `maintenance prune`, `sync apply`, `sync recover` |

#83 proposed four classes; `configurationWrite` is the fifth, split from
`localStateWrite` because `secret rm` or `config import` changes every later
backup and must not read as "updates a cache".

### Agent bootstrap

1. `capabilities --json` — what this helper can do here.
2. `config validate --json` — whether the configuration loads, and what runs
   on this machine.
3. `status --json` — health, schedule and destinations.
4. Then the read or guarded write the task needs, lowest class first: the
   repository previews (`backup dry-run`, `snapshots list`,
   `retention preview`) change no repository and only keep attention
   bookkeeping true, so prefer them before anything above `localStateWrite`.

## The error branch

On a handled failure in `--json` mode, stdout contains exactly one document:

```json
{
  "schemaVersion": 1,
  "ok": false,
  "error": {
    "code": "repository_locked",
    "message": "The repository is locked by another operation. If no other backup is running, remove stale locks in Maintenance and try again.",
    "retryable": true,
    "details": { "destinationId": "0a1b2c3d-4e5f-4a1b-8c1d-000000000001", "resticExitCode": 11 }
  }
}
```

`code`, `retryable`, `schemaVersion` and the documented `details` keys are the
stable contract. **`message` is presentation text and may change at any time** —
never match on it. `details` is omitted entirely when empty.

## Codes

| `code` | `retryable` | exit | Meaning |
|---|---|---|---|
| `invalid_arguments` | no | 64 / 1 | Arguments missing, malformed, or out of range. See §Argument-parser failures for the two exit codes. |
| `config_invalid` | no | 1 | A configuration file on this host will not load — `config.json` undecodable, failing `validate()`, or written by a newer build; `machine.json` unreadable; or `RESTIC_STATION_SECRET_BACKEND` naming a backend that does not exist. `message` names which. |
| `set_not_found` | no | 1 | No backup set with that id. |
| `set_disabled_here` | no | 1 | The set exists in the shared config but is switched off for this machine. Emitted by `backup dry-run`. |
| `destination_not_found` | no | 1 | No such destination in that set. |
| `destination_disabled_here` | no | 1 | The destination is switched off for this machine. |
| `run_not_found` | no | 1 | No run record with that id. |
| `set_busy` | **yes** | **2** | Another operation holds this set's lock. |
| `repository_offline` | **yes** | **3** | The destination did not answer — an unplugged drive, a sleeping NAS. Expected, not a fault. |
| `repository_locked` | **yes** | 1 | restic exit 11: another restic process holds the repository lock. |
| `repository_not_initialized` | no | 1 | restic exit 10: nothing is initialized at that location. |
| `cloud_repository_not_hydrated` | no | 1 | A local repository inside a cloud-synced folder (`~/Library/Mobile Documents`, `~/Library/CloudStorage`) has an online-only entry, so restic was not started — reading it would download repository data implicitly. Detected from file metadata, never from restic's stderr: the local reachability probe reports it, so `probe-repo`, `maintenance prune`, `backup dry-run` and `purge preview`/`purge apply` publish it before anything runs restic. `message` names the online-only entry. Make the repository folder available offline in the cloud provider, then retry. |
| `secret_unavailable` | **yes** | 1 | The secret backend answered badly and may answer well later — a locked login keychain at a pre-login tick, a transient I/O error, a lock held by a stuck peer. Every remaining `errno` wrapper in the file backend is here, because no `errno` set is uniformly permanent. A structurally unusable `secrets.lock` is instead non-retryable `internal_error`. |
| `secret_not_configured` | no | 1 | The backend answered "no such item": no password is stored for this destination. Run `secret set`. Also what `ResticRunner`'s pre-flight reports, so the distinction survives to the commands that actually run restic. |
| `secret_store_unusable` | no | 1 | The store could not be consulted at all, and repeating the request cannot change that: a symlinked `secrets.json`, one that is group- or world-accessible, one owned outside the helper's trust boundary, contents that do not decode (the outer document or a stored secret-env blob, on either backend), a document written by a newer format version, a directory another user could replace entries in, or a filesystem that does not honour `chmod`. `message` carries the backend's own refusal, which names the exact `chmod`, `chown`, or move to perform. Reported by every command that reads a secret, `maintenance prune`, `purge preview`/`purge apply` and `probe-repo` included — none of them may report it as retryable or as a restic failure, because restic never ran. One gap is known and tracked: the engine's pre-flight reads only the password, so a destination with a good password beside an unparseable `<uuid>-env` blob is not refused at the pre-flight and surfaces later as a restic failure instead. Closing it means reading the environment on exactly the paths that pass it to local restic (remote maintenance does not), which is engine-pre-flight work — see #95. |
| `secret_rejected` | no | 1 | restic exit 12: the secret was read fine and restic refused it. |
| `restic_not_found` | no | 1 | No restic binary anywhere that was searched. |
| `restic_unsupported` | no | 1 | A restic was found and ran, but is below the minimum or is not restic. |
| `restic_failed` | no | 1 | restic ran and failed. |
| `rsync_not_found` | no | 1 | `sync plan`, `sync apply` or `sync recover` found no usable rsync (protocol 29 or newer) on this computer or the other one. `message` says which computer, how to install it there, and how to continue: preview again when the check ran before anything was reserved; resume with `sync recover` when this computer's rsync is missing during an operation; cancel with `sync recover --cancel-unstarted` when the other computer's saved prepare reply named none, which happens before any protection backup. |
| `operation_timed_out` | **yes** | 1 | The operation exceeded the caller's timeout and was told to stop; restic never reported. A child that survives the stop sequence is abandoned rather than waited out, so the helper does not hang — see `architecture.md` §DI, and #114's process-group half for reaping. A stalled network or a spinning-up remote clears on its own. |
| `preview_expired` | no | 1 | A destructive preview token has expired. Run a fresh preview; the old token can never be applied. |
| `operation_not_allowed` | no | 1 | Refused by a safety invariant — `forget` with an empty retention policy, `prune` on a mirror that live listings do not show to be caught up with its primary (§Confirmation capabilities below). |
| `operation_completed_audit_failed` | no | 1 | A destructive launch crossed its audit boundary, but complete terminal metadata plus its index projection could not be proven. Inspect repository state and reconcile run history; never retry the destructive request automatically. |
| `internal_error` | no | 1 | An unexpected or structurally unrecoverable local failure, including an unusable process-control lock. Also restic exiting 0 when its output, which the command needed, was cut because a descendant kept writing past the drain bound (`resticExitCode: 0`, `architecture.md` §Process model, #150). Bounded; never a serialized object description. |

### `retryable`

Means precisely: **the identical request could succeed later with nobody
changing anything.** It is advice for a backoff loop, not a judgement about
severity.

This is why `secret_rejected`, `secret_not_configured` and
`secret_store_unusable` are split from `secret_unavailable`. A locked keychain
is worth retrying unchanged; a wrong password will fail identically forever
until a human replaces it; a destination with no password stored stays that way
until someone runs `secret set`; and a `secrets.json` that is a symlink, is
group-readable, or does not decode keeps refusing until someone repairs the
file. Collapsing them — as the original issue's taxonomy did — would force one
`retryable` value that is wrong for three of the four.

The dividing line is narrow and mechanical: **can the caller repeat this
identical request and get a different answer?** Not "is this serious?". That is
why a bare `errno` failure stays retryable even when its most likely cause is
permanent — `EACCES` opening `secrets.json` can be Full Disk Access not yet
granted, which does resolve — while a check that has already *decided* the file
is a symlink is not retryable at all. The asymmetry is deliberate: marking a
transient failure permanent breaks the pre-login-tick behaviour
`keychain-and-fda.md` §2 depends on, so the keychain backend's `security`
failures are all classified transient (its two permanent conditions, exit 44 and
an unusable mutation lock, are already separate cases).

The split is by **condition, not by backend**: `SecretStoreError.itemNotFound`
is what the macOS keychain backend reports for `security`'s exit 44 and what
the Linux file backend reports for a missing key, so #81's requirement that the
two backends be indistinguishable to a caller still holds. `secret_store_unusable`
is reachable from **both** backends, and again by condition rather than by
backend: the file backend reaches it through the checks on `secrets.json`
itself, and either backend reaches it through a stored secret-environment blob
that does not parse, since both decode that blob with the same function. What
the keychain backend has no path to is the *file* half — `security`'s own
failures are all classified transient, for the pre-login-tick reason above.

### `details`

Every field is an id, a small integer, or a closed enum value:

| Key | Type | Set when |
|---|---|---|
| `setId` | UUID string | The first detected affected backup set; additional set locks may also be unusable. |
| `destinationId` | UUID string | The failure is about one destination. |
| `runId` | string | The failure is about one run record. |
| `machineId` | string | A per-machine resolution decided the outcome. |
| `resticExitCode` | integer | restic ran and returned it. |
| `resticCategory` | `success` \| `warning` \| `terminal` \| `retryable` | Alongside a restic failure whose run-record category and `retryable` agree. Omitted for `operation_timed_out`, where they do not: the operation did not complete (a `.failed` record is written) *and* repeating it can succeed. |
| `versionFound` / `versionSupported` | string | A version mismatch — schema or restic binary. Reduced to a dotted numeric triple; see §Redaction. |
| `diagnosticReference` | string | A run id or log path worth fetching, when safe. |

## Redaction

`CLIErrorDetails` is a **fixed struct, not a dictionary**, and that *is* the
redaction policy: there is nowhere to put a repository URL, a source path, a
password, a secret environment value, raw keychain output, a subprocess
environment, or an unbounded restic stderr blob. The rule is enforced by the
shape of the type rather than by every call site remembering it.

The fixed key set bounds *what* can appear, not *how much*: `machineId` comes
from `config.json`, where `MachineIdentity` imposes no length limit. So every
free-form value is additionally capped at 128 characters
(`CLIErrorDetails.valueCharacterLimit`), applied when the envelope is
encoded rather than when the value is set — the fields are mutable, and a cap
on the way in can be undone on the way past. A truncated value keeps a
trailing `…` so it reads as truncated rather than as a different id.

`message` is capped at 500 characters (`CLIFailure.messageCharacterLimit`),
ellipsis included — a truncated message is exactly 500, never 501 —
matching `ResticExitClass.summarize`. The cap is not cosmetic: before it, an
unloadable `config.json` printed the whole `DecodingError` description,
including the `NSDebugDescription` that quotes the offending bytes.

`versionFound` is the one `details` value that originates outside this
process: a binary on PATH answers `version` with a JSON object, and
`VersionInfo` accepts any string there because its comparison ignores what it
cannot read. It is therefore published as the dotted numeric triple the
comparison actually used (`CLIFailure.boundedVersion`), never verbatim — the
raw text still reaches a human through `message`, which is capped. This keeps
`details` bounded by construction rather than by trusting what was probed.

Where a path is genuinely useful to a human — `machine.json`'s location, a log
file — it stays in `message` and is kept out of `details`, which is the half of
the envelope that promises to be safe to log.

## Argument-parser failures

A failure to *parse* the command line happens before any command's `run()`, so
no command can report it. `HelperMain.main()` is hand-written for this reason:
it reproduces the one `AsyncParsableCommand` synthesizes and adds the two catch
clauses. Everything it does not own is handed back to `exit(withError:)`, which
is what still prints usage text and exits `--help` cleanly.

Two consequences, both deliberate:

- **`invalid_arguments` can exit `64` or `1`.** A parser failure keeps
  ArgumentParser's `EX_USAGE` (64); a command that validates its own arguments
  (`runs list --limit 0`) exits 1, as it always has. The envelope exists to
  *describe* the exit contract, not to redefine it, so both output modes always
  agree on the code.
- **The mode is guessed, and only here.** With no parsed command there is
  nothing to ask, so argv is scanned for `--json` (ignoring `argv[0]` and
  anything after a `--` separator). A value that is literally `--json` before
  the separator would be counted, and a command with no `--json` flag still
  gets an envelope for its usage error. Both are accepted: the alternative is
  the silent stdout this contract exists to remove, and a caller who typed
  `--json` has already said which shape it can parse. Everywhere else the
  **parsed command** is the authority.

## What is *not* an error

**A nonzero exit is not the same as a failure.** `status --json` exits 1 when
health is `warning` or `critical` — it is documented as a Nagios/Icinga check. That is a
successful report with a nonzero exit and still emits a `StatusReport`, never an
envelope. Callers should branch on the presence of `error`/`ok`, not on the exit
code alone.

`--help` is a clean exit in every mode.

## Coverage today

The JSON-capable commands are listed in the matrix above. The mutating commands remain
human-only and still write prose to stderr — the boundary is stated in the
matrix rather than papered over. `purge apply`, `maintenance prune`, and the source-sync commands are the
exceptions: they mutate, and they carry `--json` because the app drives them.

Every defined code now has a producer. `repository_offline` was wired by #79
and is also emitted by `purge preview`, `backup dry-run`, `snapshots list` and `retention preview` (exit 3); `operation_not_allowed` is
emitted by `purge apply` and `maintenance prune` when a confirmation does not
match the current plan, and by `retention preview` for a set with no keep
rule; it is also the classification behind
`run-set --kind prune`'s unconditional refusal — but `run-set` is
**human-only** (it has no `--json` mode), so that refusal reaches callers as
prose on stderr with exit 1, never as a JSON envelope. Automation should
treat **exit 1 from a successfully parsed** `run-set --kind prune`
invocation as the containment refusal; exit 64 remains ArgumentParser's
usage error (malformed UUID, unknown option — see the exit-code section
above) and must not be mistaken for it. See the containment note below. `preview_expired` is emitted by both when a binding
outlives `PreviewTokenStore.defaultLifetime`.

## Confirmation capabilities use bounded stdin, never argv

`purge apply` requires `--preview-token-stdin`; its 32-byte preview
capability is read from standard input before the helper loads configuration,
opens the token store, or discovers restic. From a terminal it prompts on
stderr with echo disabled; from a pipe or file it reads one bounded payload.
The canonical form is exactly 43 unpadded base64url ASCII characters (32
decoded bytes), optionally followed by one final LF. Whitespace, padding,
CR, embedded newlines, noncanonical encodings, and excess input are refused
without echoing the attempted value. There is no force, yes, or environment
bypass.

For a human flow, `purge preview` displays its shared token **once** and then
prints a token-free command:

```console
$ restic-station purge apply --set <uuid> --preview-token-stdin
Preview token: # paste the displayed token; terminal echo is disabled
```

This avoids placing a capability in shell history or argv. A noninteractive
caller may pipe a protected source into that same command. `purge apply`
never emits the received capability.

The retired `--preview-token=<value>` / `--preview-token <value>` and
`--expected-destination=<value>` / `--expected-destination <value>` forms
are rejection-only compatibility shims: they exit **64** in both human and
JSON mode before context construction, never redeem or reflect the supplied
value, and do not appear in `--help`. This cannot erase a capability that an
old caller already put in its own argv; the guarantee is that new and
app-originated flows never do so.

`run-set --kind prune` (the app's **Apply retention now**) is **contained in
this build and always refuses**, with `operation_not_allowed` and exit 1,
*before* it validates `--expected-config`, loads configuration, resolves or
hashes restic, reads a secret, takes a lock, or writes a run record. Automation
must not treat this as retryable: nothing about the invocation can make it
succeed. The flag is still accepted and still parses; it is simply never
reached.

The reason is that this path forwards no exact keep/remove plan to the helper
(#82), so it can apply a policy to repository state the operator never
reviewed. Its other defect, judging a mirror by recorded times, is fixed
(#111). Re-enabling it is #82's acceptance criterion.

**Retention itself still runs.** `run-set --kind backup` (and every scheduled
tick) applies the policy through `runSet`, which prunes a mirror only after
*that run's* copy to it succeeded and prunes the primary last. Headless callers
that previously drove `--kind prune` should drive `--kind backup` instead, or
wait for the schedule. `maintenance prune` — reclaim space, which does not
change retention — is unaffected.

When it is re-enabled, `--expected-config` resumes its role — which since
#109 is **not** a bare SHA-256 of `config.json`: it is
`MaintenanceBinding.effectiveSetFingerprint`, binding the machine id, the
resolved scheduling-view set, the byte fingerprints of both `config.json`
and `machine.json`, and the restic executable identity. It is computed by
the app and recomputed helper-side against the exact set handed to the
engine; an integrator cannot derive it from `config.json` alone. Retention's
preview runs in the app rather than through the helper, so there is no
helper-issued token to mint; the shared fingerprint is what both processes
can compute identically, and the helper refuses if any input moved between
the preview the operator read and the run they authorised.

`maintenance prune` is deliberately different. `--expected-destination-stdin`
selects an optional helper-issued binding on stdin; omitting the selector on a
real prune preserves the existing unbound direct-CLI behaviour. The app
always sends the binding. A dry run has no selector and issues a fresh binding;
combining `--dry-run` with the selector is invalid. If selected, the binding
is consumed and validated before context construction. Note what prune does
and does not destroy: it removes unreferenced pack data only, so snapshots
stay restorable; what it irrevocably finalises is a purge rewrite that already
happened. The set lock and the mirror check still apply either way.

**The mirror check (#111).** For a mirror, the dry run and the real run each
compare live listings of the mirror and the primary under the set lock
(`restic-cli.md` §Matching a mirror's snapshots to its primary's). Recorded
sync times are not used. The binding does not carry the result, because the
real run always takes its own evidence. Neither refusal runs a prune, writes a
run record, or spends the binding:

- **Shown not to be caught up:** `operation_not_allowed`, exit 1,
  `details.destinationId` is the mirror. The message says how many of the
  primary's snapshots are missing, or that the primary is empty, or that both
  destinations report the same repository id, or that the mirror's remote
  maintenance settings reach a different repository, or one with the same id
  but other snapshots, such as an old copy of the mirror's files (`restic-cli.md`
  §Remote maintenance). A mirror can be missing
  snapshots because it missed a copy, or because a cleanup finished on the
  mirror and then failed before the primary, which always goes last. The next
  backup run that copies to it normally clears both. After a purge, with a
  `keepLast` rule, it can take several successful runs (`restic-cli.md`
  §Matching a mirror's snapshots to its primary's), so do not retry in a loop.
  It never clears while `RESTIC_HOST` in either destination's environment limits
  copies to one machine and the primary also holds other machines' snapshots.
- **Could not be established:** the code that failure has everywhere else, and
  `details.destinationId` names the destination that failed, **which can be the
  primary** rather than the `--dest` you passed. The message names it by label
  too. The codes are `repository_offline` (exit 3), `repository_locked`,
  `repository_not_initialized`, `secret_rejected`, `secret_not_configured`,
  `secret_store_unusable`, `secret_unavailable`, `cloud_repository_not_hydrated`, `restic_failed`,
  `restic_not_found`, `operation_timed_out`, or `internal_error` when restic's
  answer is incomplete or unreadable, which includes a damaged snapshot in
  either repository.

Pruning the primary itself needs no such check and reads no other destination.

## Migrating from the unwrapped shape

Before this contract, the five commands that had `--json` emitted their
payload bare: `status --json` was the `StatusReport` object itself, and
`sets list --json` was a bare array. Every one of them is now wrapped.

The migration is mechanical — prefix the path:

```console
# before
$ restic-station-helper status --json | jq -r '.health'
$ restic-station-helper sets list --json | jq 'length'

# after
$ restic-station-helper status --json | jq -r '.data.health'
$ restic-station-helper sets list --json | jq '.data | length'
```

This was a deliberate break rather than an additive `schemaVersion` key.
Two shapes coexisting — some commands wrapped, some bare, arrays unable to
carry a version at all — would have been permanent, and the alternative cost
is one `.data` in each caller while the tool is pre-1.0.

## Versioning

`schemaVersion` is bumped only for a **breaking change to the envelope's
shape**.

**Adding a `code`, or adding a `details` key, is additive and does not bump
it.** Clients must treat an unrecognised `code` as a failure of unknown class
and must ignore unknown fields — that is what lets #82/#88 add the `preview_*`
family without a version break.

### Codes deliberately absent

From the taxonomy issue #81 proposed, four are not defined, because defining a
code nothing can emit invites callers to branch on a case that will never
arrive:

- **`config_missing`** — a missing `config.json` is not an error.
  `ConfigStore.load()` returns an empty `AppConfig`.
- **`preview_required` / `preview_stale` / `preview_already_used`** — these
  may be useful for a future preview-token operation, but no current path
  produces them. `preview_expired` is defined above because purge does.

`cloud_repository_not_hydrated`, also from #81's taxonomy, was absent until
`ResticRunner` gained a metadata-based pre-flight that detects it without
reading restic's stderr; it is defined above.

Four codes not in that list are defined: `secret_rejected`,
`secret_not_configured` and `secret_store_unusable` (see §`retryable`)
and `run_not_found`
(`runs show <unknown-id>` is a real failure of a `--json` command and had no
code at all).

## Source synchronization

`sync plan --set <uuid> [--group <uuid>]` enrolls private control state on
both copies and issues a short-lived single-use capability only for a
conflict-free plan. It changes no live files or repositories. `--group`
is optional when a set has one sync folder. `--include-paths` deliberately
adds relative paths and version hashes; default output is counts and IDs.
The app requests paths to show a reviewable preview.
Paths the set's backup excludes are outside the sync (`excluded`,
`excludedPaths`; [source-sync.md](source-sync.md) §What a sync covers).
When that scope is not empty and the other computer's helper predates it,
`sync plan` refuses with `config_invalid` and asks for that helper to be
updated.

The `sync apply`, `sync recover` and `sync status` results carry
`warnings`, a list of strings (empty when there is nothing to report). A
backup mirror that was offline or whose copy failed is named there; the sync
itself succeeded, and the mirror catches up at the next ordinary backup. An
older helper's report has no `warnings`, which reads as empty.

`sync apply --set <uuid> [--group <uuid>] --preview-token-stdin` consumes
the same bounded capability input as purge apply. Never put a token in argv
or an environment variable. The token binds inventories, endpoint epochs,
last agreement, effective set, machine settings, configuration revision and
restic executable. The helper holds `config-hold.lock` through apply and
recover, so every config writer refuses meanwhile, and checks
machine/executable evidence at destructive handoffs. It does not hold
`config.lock`: readers wait on that lock for at most 60 seconds, and an
apply runs full backups, so holding it would fail every scheduled tick
and status read until the sync finished.

`sync status` reads local operation state without contacting the peer or
requiring restic; first enrollment can create private local bookkeeping.
`sync recover` resumes the recorded operation without minting a new plan.
Before installation starts, a changed configuration revision, machine
settings or restic executable refuses resume, and `--cancel-unstarted` is
the way out. After that, unrelated changes cannot strand a partly installed
operation: recover rechecks only this set's policy and sync folder, then
binds the rest of the run to the current revision.
A token is already consumed and is never reused. `--cancel-unstarted` is
accepted only before installation has started, including failed transfer,
protection or repository check in the reservation phase. Once installation begins, recover
must finish that same operation and retain all unexpected captured values.

`status` is `ready`, `running`, `synchronized`, `needsRecovery`, or
`backupNeedsAttention`. A failure returns the usual error envelope;
`set_busy` means local contention, `operation_not_allowed` means stale or
incompatible state, `config_invalid` means an unsupported root/configuration,
`restic_failed` means transfer or recovery protection failed, or, for a
plan that only creates, that the primary repository could not be reached
before either copy changed; and
`rsync_not_found` means one of the computers needs rsync installed. Ordinary
`run-set --kind backup` remains available independently of peer state.
See [source-sync.md](source-sync.md) for limits and recovery semantics.
