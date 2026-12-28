# Architecture

## Components

| Component | Platform | Role |
|---|---|---|
| `ResticStationCore` (Swift package, `Core/`) | macOS + Linux | All logic: config, restic runner + parsers, restic discovery, schedule math, run store, backup engine, secret store abstraction. No UI. |
| `restic-station-helper` (CLI) | macOS + Linux | The single code path for all mutating restic operations. Embedded in the app bundle on macOS; a standalone static binary on Linux (`docs/linux.md`). Subcommand surface differs slightly — `timer` is Linux-only, `fda-check` is a documented no-op off macOS. |
| `Restic Station.app` (SwiftUI, `App/`) | **macOS only** | Menu bar status + management window (sets, runs, restore, maintenance, settings). Nothing under `App/` builds or runs on Linux; on Linux the helper's CLI is the whole product. |

See `docs/linux.md` for what "Linux" means for this project end to end, and `docs/testing.md`'s CI table for exactly which jobs exercise which platform.

The diagram below is the **macOS** process model (there is no app to invoke the helper on Linux, and secrets live in `secrets.json`, not a keychain — see `docs/linux.md` and `keychain-and-fda.md` §5 for the Linux equivalent):

```
┌─────────────────────────┐         ┌──────────────────────────────┐
│  Restic Station.app     │ invokes │  restic-station-helper (CLI) │
│  (SwiftUI)              ├────────▶│  embedded in app bundle      │
│  - MenuBarExtra         │         │  Contents/MacOS/             │
│  - Management window    │         └──────┬───────────────────────┘
│  - StateWatcher (reads) │                │ spawns          ▲
└───────────┬─────────────┘         ┌──────▼──────┐         │ Calendar triggers
            │ read-only queries     │   restic    │      ┌──┴──────┐
            └──────────────────────▶│  (system)   │      │ launchd │
                                    └─────────────┘      └─────────┘
Shared state on disk: ~/Library/Application Support/ResticStation/
Secrets: macOS login Keychain (service "restic-station")
```

1. **`ResticStationCore`** — local Swift package at `Core/`. Contains **all** logic: config model + store, keychain client, restic runner + command builders + parsers, restic discovery, schedule math, run store, file locking, backup engine, reachability, state store. No UI. Uses Foundation and, for macOS job identifiers, CryptoKit (+ swift-argument-parser is *not* here; it's a Helper dependency). `Package.swift` declares `platforms: [.macOS(.v14)]` so `swift test --package-path Core` works standalone.
2. **`restic-station-helper`** — command-line executable target, embedded in the app bundle at `Contents/MacOS/restic-station-helper`. Uses swift-argument-parser. Subcommands: `tick`, `run-set`, `backup dry-run`, `snapshots list`, `retention preview`/`plan`/`apply` (`apply` contained), `purge preview`/token-gated `purge apply`, `init-secondary`, `restore`, `probe-repo`, `unlock`, `fda-check`, `secret`, `config`, `status`, `sets`, `runs`, `timer` (Linux only), `capabilities`, `version`. Each invocation does its work and **exits** — it never daemonizes. launchd runs it on calendar and optional interval triggers; on Linux a systemd `--user` timer does (`timer install`, T26). Four of them (`config`, `status`, `sets`, `runs`, T27) are the headless CLI surface: on Linux, where there is no app, they are the entire user interface for moving a shared `config.json` between machines and observing what happened; they are available and identical on macOS too.
3. **`Restic Station.app`** — SwiftUI app. Regular app (Dock icon + windows) plus a `MenuBarExtra`. Manages one per-user calendar LaunchAgent.

## The single-code-path rule

**Every restic operation that mutates a repository goes through the helper binary.** The app never runs `restic backup`, `copy`, `forget`, `rewrite --forget`, `restore`, `init`, or `unlock` itself — for manual actions ("Back Up Now", restore, purge, prune-now, init-secondary) it spawns the embedded helper with the corresponding subcommand. This guarantees identical behavior for scheduled and manual runs: same locking, same run recording, same state updates. `rewrite --forget` has an additional boundary: it is reachable only through `BackupEngine.runPurge`, using explicit snapshot ids revalidated from a short-lived, single-use local preview token. `forget` has two call sites with the same kind of boundary: with a policy only inside `BackupEngine.runSet`, and by snapshot id only through `BackupEngine.applyRetention`, which takes the ids from a spent `retention plan` token and is contained in this build (`cli-json.md` §Manual retention).

**The one sanctioned exception:** the app MAY execute **read-only** restic queries directly (`snapshots`, `ls`, `find`, `stats`, `cat config`, `version`) for interactive browsing in the Restore and Maintenance screens, using the same `ResticRunner` from Core. Read-only queries take no repository lock that matters and produce no run records.

## Process & threading model

- The helper is short-lived per invocation, except while a backup/copy/check runs (the process lives until the work finishes — this may exceed the gap between calendar events; overlapping ticks are prevented by locks, see `scheduling.md`).
- Long restic operations stream NDJSON progress; the helper writes throttled progress snapshots to `state/` (≤ 1 write per 1–2 s) and appends every line to the run log.
- The app is purely reactive: it reads `state/` and `runs/` and performs the shared live lock-health probe, watching `state/`, `runs/`, `locks/`, `config.json`, and both safety-authoritative schedule-state files for changes via `DispatchSource` watchers plus a best-effort `DistributedNotificationCenter` nudge posted by the helper after each state write. Direct file sources for `config.json`, `schedule-state.json`, and `schedule-state.version-1` catch in-place writes or permission changes that their parent directory sources cannot see; the directory sources discover creation and atomic replacement and then reconcile those direct sources. Notifications are lossy by design; the filesystem watchers are the source of truth. A changed `config.json` is surfaced for explicit reload rather than silently replacing an open editor's draft.

## Dependency injection rule (testability)

**No code in Core calls `Process` directly.** All subprocess execution goes through the `ProcessRunning` protocol (`Core/Sources/ResticStationCore/Support/ProcessRunning.swift`):

```swift
public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
}

public protocol ProcessRunning: Sendable {
    /// Runs argv[0] with argv[1...], replacing (not inheriting) the environment
    /// when `env` is non-nil. `onStdoutLine` receives each complete
    /// newline-terminated line as it arrives (for NDJSON streaming).
    /// Throws ProcessRunnerError.timeout after sending SIGINT (then SIGKILL
    /// after a 10 s grace period) if `timeout` elapses. The deadline races
    /// process *termination*, never pipe EOF (#114).
    func run(
        _ argv: [String],
        env: [String: String]?,
        stdin: Data?,
        currentDirectory: String?,
        onStdoutLine: (@Sendable (String) -> Void)?,
        onStderrLine: (@Sendable (String) -> Void)?,
        timeout: TimeInterval?
    ) async throws -> ProcessResult
}
```

The production implementation (`DefaultProcessRunner`) spawns with `posix_spawn` and reaps the child itself (`OwnedProcess`, #114) rather than using `Foundation.Process`, which offers no process-group control and reaps on its own monitor:

- **Own process group.** The child leads a new group (`POSIX_SPAWN_SETPGROUP`), and the stop sequence — SIGINT, 10 s grace, SIGKILL — goes to the whole group with `killpg`. So `ssh` for the sftp backend or a password command is stopped with restic, and SIGINT reaches a worker even behind a shell that would defer it. When the child exits on its own, anything left in its group gets SIGTERM before the reap.
- **Owned reap.** A waiter thread observes exit with `waitid(…, WNOWAIT)`, which leaves the leader a zombie whose pid (= pgid) cannot be reused, then signals the stragglers, and only then reaps. Every signal is sent under a lock and only while the child is unreaped: **a signal is never delivered to a pid this process has not proven it still owns.**
- **Opt-in inheritance.** Signal dispositions are reset and the mask cleared in the child on every platform (`POSIX_SPAWN_SETSIGDEF`). Only stdin/stdout/stderr and declared leases are inherited: `POSIX_SPAWN_CLOEXEC_DEFAULT` on Darwin, and on Linux a close action for every non-close-on-exec descriptor, found in `/proc/self/fd`. A `currentDirectory` is refused (no caller sets one).
- **Lease (helper death).** A set lock is taken with `FileLock(…, leaseToChildren: true)`, which registers its descriptor in `ProcessLeases` while held; every child receives the registered descriptors as fds 3, 4, … Because a `flock` belongs to the open file description, the set lock stays held while restic — or any descendant that kept the descriptor — is alive, even if the helper is `SIGKILL`ed, so the next tick reads the set as busy instead of overlapping the orphan. A normal `release()` still frees it at once (`LOCK_UN` unlocks the shared description). After a helper crash, a descendant that left the group and kept fd 3 (an `ssh` `ControlPersist` master, say) keeps the set busy until it exits. That is the fail-safe direction, but it is a liveness cost.

Its deadline races the child's termination, not the end of its output: a child that closes stdout and stderr while continuing to run would otherwise cancel its own deadline and be waited out indefinitely with the set lock held. Once the child is gone — or has been told to go and did not — the readers get a bounded grace and are then told to stop, so a descendant that inherited the pipe write ends (`ssh` for the sftp backend, a password command) cannot extend the call by holding them open. **That bound is unconditional, including on the success path.** An `ssh` master with `ControlPersist` outlives its client by design, and a run whose child exited before its deadline would otherwise return a descendant's whole lifetime later — reporting *success*, since the deadline never fired. Only the drain after the child's own exit is bounded; the run still waits as long as its child runs. When that bound stops a reader, it first takes whatever is already in the pipe, without waiting. Everything the child wrote before it exited is in the pipe or already read, so the child's own output is collected even by a reader that was starved until the stop. The reader then reports whether the pipe was empty at that point (`ProcessResult.outputComplete`, #150):
- An idle holder, such as a ControlPersist `ssh` master, cut nothing, and the run reads as complete.
- Data still arriving after a bounded final read means a descendant was writing, and the transcript is marked incomplete.

An exit 0 with an incomplete transcript is `ResticExitClass.successUnverified`, never `.success`:
- Every `== .success` gate treats it as not succeeded. Previews and purge queries fail closed.
- A run record shows it as a warning.
- A purge records it as an `operation_completed_audit_failed` with an unknown repository outcome, because its rewrite mapping is the evidence.
- The reachability probe, which needs only the exit code, still reads it as reachable.
- The CLI publishes it as `internal_error` with `resticExitCode: 0`.

Bytes a descendant writes after the reader stops are not covered. They were never restic's. The readers are interruptible rather than abandoned, and both are awaited to completion, so no `onStdoutLine`/`onStderrLine` callback outlives the call — callers close the run's `LogWriter` on that same return path. Signals go to the child's whole process group (see the list above). Tests inject `FakeProcessRunner` (see `testing.md`). `KeychainSecretStore`, `ResticRunner`, and `Reachability` all take a `ProcessRunning` in their initializers. Secret storage itself is behind the `SecretStore` protocol (`KeychainSecretStore` on macOS, `FileSecretStore` elsewhere — see `keychain-and-fda.md`); `ResticRunner` and `BackupEngine` take `any SecretStore`, not a concrete backend.

## restic discovery

`ResticDiscovery` (`Core/Sources/ResticStationCore/Restic/ResticDiscovery.swift`) finds a usable restic binary. It lives in **Core**, not `App/`: the helper needs it too, and `App/` is macOS-only.

Search order: the platform's well-known package-manager locations first, then one `<dir>/restic` per `PATH` entry.

| Platform | Well-known locations (in order) |
| --- | --- |
| macOS | `/opt/homebrew/bin/restic`, `/usr/local/bin/restic`, `/opt/local/bin/restic` |
| Linux | `/usr/bin/restic`, `/usr/local/bin/restic`, `/opt/restic/bin/restic` |

Three rules, all load-bearing:

1. **A candidate is "found" only if it *ran*.** Existence plus the `+x` bit is a filter, never the answer — a Homebrew shim for an uninstalled formula, an x86 binary with no Rosetta, a distro wrapper for an uninstalled package, and a dangling symlink all pass `isExecutableFile` and fail to execute. Every reported version comes from a real `restic version --json` round trip, compared against the documented minimum (0.17.0, `restic-cli.md` §version).
2. **Per-candidate timeout** (5 s) so a binary on an unresponsive network mount cannot stall onboarding, and a **cap of 24 candidates executed per search** so a pathological `PATH` cannot either.
3. **Only absolute paths.** Relative `PATH` entries (including the empty entry POSIX shells read as the current directory) are dropped: the resolved path is consumed by a helper running headless with an unrelated working directory.

**Who resolves what.** The app persists a user-chosen or discovered path into `config.json`'s `resticPath` and shows the rejected candidates in Settings. The helper resolves independently, in this order:

1. `machine.json` `resticPath` — the per-machine override (T24), preferred whenever it is set.
2. `config.json` `resticPath` — deprecated. `config.json` is shared across machines, so a path correct on one host is wrong on the next.
3. Discovery.

A discovered path is logged once at info level and deliberately **not** written back into `config.json`. When nothing resolves, macOS prints the T10 wording ("restic not configured — open Restic Station"); Linux, where there is no app to open, prints what was searched and how to fix it.

## Error taxonomy

Every failure is classified into one of three categories, which drive both `RunStatus` and retry behavior:

| Category | Meaning | Examples | Effect |
|---|---|---|---|
| **Terminal** | The operation failed; a run record with `.failed` is written; no retry until next scheduled slot or manual trigger | restic exit 1 (fatal), exit 12 (wrong password), exit 10 (repo missing), primary unreachable | run `.failed`, menubar warning state |
| **Warning** | The operation completed with caveats; run record `.warning` | restic exit 3 (some source files unreadable), a copy after which the mirror still lacks a primary snapshot (`restic-cli.md` §Copying after a purge), check found no errors but a slice was skipped | run `.warning` |
| **Retryable** | Environmental/transient; do NOT write a `.failed` run — leave schedule state untouched so the next tick retries | keychain locked (password command fails at pre-login tick), set lock busy (another run in flight), tick lock busy | run `.skipped` (busy) or no record (keychain locked) |

A locked keychain, a destination with **no password stored**, and a
`secrets.json` the store **refuses to read** are all "the pre-flight could
not produce a password", and only the first clears itself at the next tick.
`ResticRunner`'s pre-flight keeps the three apart —
`ResticRunnerError.secretsUnavailable` vs `.secretsNotConfigured` vs
`.secretsStoreUnusable`, from `SecretStoreError.backendFailed` vs
`.itemNotFound` vs `.storeUnusable` — which is what stops the `--json`
envelope advising an agent to retry a request that cannot succeed until
someone runs `secret set` or repairs the file.

The store-side split is by whether **repeating the identical request can
produce a different answer**, judged per throw site rather than by how
serious the condition looks: a bare `errno` wrapper stays retryable (its
errno set is never uniformly permanent, and `EACCES` in particular can be
Full Disk Access that has not been granted *yet*), while a check that has
already decided the file is a symlink, is group-readable, is owned outside
the trust boundary, or does not decode is permanent. The keychain backend's
`security` failures are all transient by the same rule — the pre-login tick
in `keychain-and-fda.md` §2 depends on it, and marking a transient failure
permanent is the more damaging error. See `cli-json.md` §`retryable`.

**The engine follows the same split (#95).** Its own pre-flight — before
the set lock and before any state is written — reads the password and, on
every path that passes it to local restic, the secret environment (remote
maintenance reads only the password, since it spawns with no environment).
A transient failure is still traceless and retried next tick. A permanent
one — `itemNotFound` or `storeUnusable`, which includes an unparseable
`<uuid>-env` blob — is:

- for a **scheduled** backup or check, `.misconfigured`: no run record (a
  2-minute schedule must not write a failed run every tick), the tick still
  exits 0, and `state/secret-attention-<destId>.json` makes the set need
  attention at once, with the reason, in the app, the menu bar and
  `status --json` (`destinations[].secretProblem`). The next pre-flight
  that succeeds removes it;
- for a **manual** restore, prune or init-secondary,
  `ManualRunOutcome.secretRefused`, which the helper reports with the
  repair instead of "try again".

**After the pre-flight, too (#152).** The pre-flight is not atomic with the reads that follow it — the maintenance environment, the runner's own pre-flight and environment assembly, a remote repository's reachability probe, and purge's repository queries, including the ones repeated at launch — so a `secret rm` or a `chmod` can land in between. The rule is that each of those reads, for the destination the operation acts on, publishes and records exactly what the pre-flight would have. It is enforced in three places rather than at each consumer:

- `ResticRunnerError.preflightEquivalent` (exhaustive, no `default:`) classifies a runner error. `BackupEngine.postPreflightSecretError` is the one place that applies it and updates the secret-attention state. A repository with online-only files is recorded on the destination's repo status instead, because nothing would clear a secret-attention record for it (#180). Every runner catch goes through it, and so does every probe, via `probeDestination`. `Reachability.classifiedProbe` keeps the secret error beside the `RepoProbeResult` because `.offline`'s reason is persisted and matched by the app's badges.
- A child run exposes a secret failure only through `ChildRun.verdict`. Its fixed precedence is a run-history failure first, then the secret failure, then the child's own status. A caller cannot report a secret problem over an unwritable run record.
- `PostPreflightSecretSweepTests` fails every read an operation makes, one at a time. Each answer must match the pre-flight's, including its attention record. The sweep also checks that a run-history failure inside the same run wins. A new read site is covered by the sweep without a new test. Since #170 the sweep also requires the attempt stamps (`lastBackupStart`, `lastCheckStart`) to be where the pre-flight leaves them: a refusal after the stamp puts it back, so the next tick retries instead of waiting out the interval.

**An unavailable mirror (#261).** Its skipped copy is a separate history entry in the primary backup group. A later probe can restore reachability, but only a confirmed sync clears the missed copy reason. Manual copy retries run in the helper under the same set lock and never authorize retention.

**A mirror's secrets (#172).** A secondary's probe skips a mirror whose secrets fail, as it skips an offline one, and the group's status is unaffected. Every later read of the mirror's secrets gives the same answer: a copy, mirror retention or structure-only check that a secret read stopped before restic ran keeps its failed run record, and its attention is recorded, but it does not decide the group's status. Only a refusal naming the mirror itself counts: a copy also reads the primary's secrets as its source, and a refusal of those is the primary's, so it still fails the group. A mirror child where restic ran and failed still fails the group, and the check that follows some copies (`restic-cli.md` §Copying after a purge) makes the group a warning if it cannot read either repository, whatever the cause. The sweep's third test fails each of a mirror's reads in turn and requires the group's status of a run with no failure. A mirror's purge before copy is not in that sweep. A fourth test fails each of the primary's reads after its pre-flight alone, and requires a group that would otherwise succeed not to.

Manual restore and init-secondary return `secretRefused`. Prune publishes its pre-flight's skip reason. Purge apply throws `secretRefused`, or `unavailable` for a transient failure, as its pre-flight does. Purge preview reports the secret status rather than `restic_failed`; a transient failure is `secret_unavailable`, from its pre-flight too.

restic exit code mapping (verified against restic 0.18.1 — see `restic-cli.md`): `0` success, `1` fatal, `2` Go runtime error, `3` backup incomplete-read warning, `10` repository does not exist, `11` repository locked, `12` wrong password. Exit 11 on a *scheduled* run: attempt `restic unlock` once (removes only stale locks of dead processes), retry the operation once, then fail terminal if still locked.

The three categories above drive *this app's* behavior. What a **headless caller** sees is a second, finer classification carried in the `--json` error envelope — `set_not_found`, `repository_locked`, `secret_rejected` and the rest — so an agent never has to match English prose to find out what went wrong. The exit-code contract below is unchanged by it. See `cli-json.md` for the code table, the redaction policy, and the versioning rules.

## RunStatus

`success` | `warning` | `failed` | `skipped` | `running`. `skipped` records exist so the UI can show "was due but another run was in flight". A crash mid-run leaves a `running` metadata record with no end time; the next helper invocation that finds a `running` record whose PID is dead rewrites it as `failed` with message "interrupted".

## AppPaths

All runtime paths come from one type, `AppPaths` (in `Config/`), never hard-coded elsewhere. `root` is overridable via init parameter and via the environment variable `RESTIC_STATION_DATA_DIR` (used by tests and the integration script), which takes precedence on every platform. Otherwise it resolves per-platform:

| | macOS | Linux |
|---|---|---|
| `root` | `~/Library/Application Support/ResticStation` | `$XDG_STATE_HOME/restic-station`, else `~/.local/state/restic-station` |
| restic cache | `~/Library/Caches/net.herila.ResticStation/restic` | `$XDG_CACHE_HOME/restic-station/restic`, else `~/.cache/restic-station/restic` |

State — not config — is the right XDG base dir for `root`: `config.json` is the smallest part of it, and the directory is dominated by `runs/`, `state/`, and `locks/`. Per the XDG Base Directory Specification an `XDG_*` value that is not an absolute path is ignored and the fallback applies as if it were unset.

**`root` and the restic cache are the only platform-dependent members.** Everything below `root` is byte-identical across platforms — `config export`/`import` and rsync-ing a data directory between hosts depend on this, and a test asserts it. One caveat when copying a data directory to a second host: delete `machine.json` there and let it regenerate, or both hosts claim the same `machineId` and the same per-machine overrides (`data-model.md` §machine.json).

| Path (relative to `root`) | Contents |
|---|---|
| `config.json` | `AppConfig` (see `data-model.md`) — **shared across every machine** |
| `config.v<N>.backup.json` | untouched copy of the schema-vN `config.json` that a migration or save replaced with another version; `config.v<N>.backup-<n>.json` when a save finds that name taken by other bytes |
| `machine.json` | `MachineConfig`: this host's `machineId` and restic path — **host-local, never copy it between machines** |
| `global-excludes.json` | `GlobalExcludeSettings`: this host's adjustments to the built-in exclusion catalogue — **host-local**, optional, absent on a host that has customised nothing (`data-model.md` §global-excludes.json). The file itself stays platform-neutral (it records group decisions, not paths); only what the catalogue *resolves to* is platform-scoped, so the byte-identical rule above still holds |
| `console.json` | `ConsoleConnection`: the web console this computer reports to and how far its history was sent — **host-local**, absent unless connected (`web-console.md`) |
| `remote-changes.json` | `RemoteChangeLog`: what the web console asked to change here, and what became of it — **host-local**, absent until it asks (`web-console.md`) |
| `runs/<runId>/metadata.json` | one `RunMetadata` per run |
| `runs/<runId>/log.txt` | full streamed log of the run |
| `runs/index.jsonl` | append-only, one summary JSON line per finished run |
| `state/schedule-state.json` | last-start times + check-slice cursors per set |
| `state/schedule-state.version-1` | owner-only monotonic evidence that schedule state has migrated to its checksummed v1 envelope |
| `state/preview-tokens.json` | owner-only (`0600`) short-lived destructive-preview capabilities; never copied into runs or logs |
| `state/current-run-<setId>.json` | live progress plus an independent 30-second awake-time heartbeat (deleted on completion) |
| `state/repo-status-<destId>.json` | reachability + last-synced info per destination |
| `state/fda-check.json` | result of the helper's Full Disk Access probe |
| `locks/config.lock`, `locks/tick.lock`, `locks/destructive-audit.lock`, `locks/run-publication.lock`, `locks/set-<setId>.lock` | config-write, operation-exclusion, and run-publication flock files (see `scheduling.md`) |
| `locks/console.lock` | One connect, hourly job repair, check-in, change from the console or disconnect at a time. No backup waits for it. |
| `locks/health.lock` | stable inode used only by the live `flock(2)` health probe |
| `state/health.lock`, `runs/health.lock` | stable health-only inodes that verify `flock(2)` on separately mounted state/run filesystems |
| `locks/.health/`, `state/.health/`, `runs/.health/` | owner-only scratch directories for fresh create/remove probes on each possibly distinct filesystem |
| `mounts/<destId>/` | `restic mount` mountpoint (see `restic-cli.md` §mount) |

restic's cache is redirected via `RESTIC_CACHE_DIR` to the location in the table above. It is deliberately independent of `root` — it is a regenerable cache, not app state.

`mounts/<destId>/` is defined on both platforms but is macOS-only in practice: `restic mount` requires macFUSE on macOS and FUSE on Linux, which a headless Linux host generally does not have.

`runId` format: `<ISO8601 basic UTC>-<kind>-<first 8 chars of set UUID>`, e.g. `20260726T205704Z-backup-a1b2c3d4`.

## Identifiers

- Bundle id: `net.herila.ResticStation`; helper LaunchAgent label: `net.herila.ResticStation.helper`.
- `BackupSet.id` and `Destination.id` are UUIDs assigned at creation and **never change** — the destination UUID is the keychain account key; changing it orphans the stored password.

## Build system

XcodeGen (`project.yml`) generates `ResticStation.xcodeproj` (git-ignored). The `Restic Station` app and `restic-station-helper` tool both depend on the local package `ResticStationCore`; the `Restic StationTests` unit-test target hosts against the app. The helper is embedded via a Copy Files phase (destination: executables); the LaunchAgent plist is copied to `Contents/Library/LaunchAgents/` via a Copy Files phase (destination: wrapper). The app alone links Sparkle (SwiftPM, exact version) for self-update; `App/Resources/Info.plist` holds its keys and is merged into the generated plist. `Core/` and `Helper/` never depend on it. CI builds with `CODE_SIGNING_ALLOWED=NO`; the app is **not sandboxed** (required for spawning restic/security, PATH-external binaries, and flock in Application Support) and is therefore not App Store eligible — accepted.
