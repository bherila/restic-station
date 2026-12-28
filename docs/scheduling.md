# Scheduling

## Model: a host-scheduled tick + anacron-style due computation

Restic Station schedules nothing itself. The host's own scheduler fires
`restic-station-helper tick` at the configured times, and **the tick is the entire
scheduling contract** — due-ness, catch-up after downtime, and "backup wins
over check" are all decided inside it from `state/schedule-state.json`, never
from the scheduler's own notion of time. The scheduler only has to fire often
enough.

That is what makes the two supported platforms behaviourally equivalent
despite using completely different mechanisms:

| platform | scheduler | registered by | see |
|---|---|---|---|
| macOS | per-user launchd calendar | the installed app | §launchd below |
| Linux | systemd `--user` timer | the helper, via `timer install` | §Linux below |

The pure vocabulary of both — argv and unit text — lives in
`Core/Sources/ResticStationCore/Support/SchedulerCommand.swift`, conditionally
compiled per platform.

## launchd (macOS)

### Plist

Enable Background Agent creates `~/Library/LaunchAgents/net.herila.ResticStation.helper.plist`.
A single job runs the installed helper in `/Applications/Restic Station.app/Contents/MacOS`
with the argument `tick`. No shell, credentials or backup locations are in the job.
It runs at login and when loaded. For example, two daily sets at 02:30 and 03:30
produce two `StartCalendarInterval` entries and no polling timer. launchd
coalesces missed calendar events on wake. The user must be logged in.

- Only this machine’s resolved sets participate. Hourly entries specify the minute,
  daily entries the hour and minute, and weekly entries add weekday (Sunday 0).
  Identical entries collapse to one. Only relative `everyMinutes` schedules add
  `StartInterval` 120, since manual backups can reset their relative start time.
- If integrity checks are enabled without a relative timer, add one daily check
  opportunity away from backup times, starting at noon. The helper still checks
  weekly eligibility. Repository probes run on ticks when older than 30 minutes.
- New and existing users can configure this from the setup assistant or Schedules.
  Use Calendar Schedule removes the legacy embedded registration first. Both
  use the same label. If conversion fails, check the status and enable again.
- The app regenerates an enabled calendar after relevant saves and reloads.
  It holds a management lock across changes, refuses foreign files and jobs,
  and takes `tick.lock` before unloading. Busy edits retry while the app is open.
  A calendar pass that completes a backup or check immediately re-evaluates
  due work using fresh timestamps, so a long run can span the next slot.
  When a backup or check is temporarily blocked (including a locked login keychain or busy set), the calendar helper releases the tick lock and waits two minutes before another pass. Each pass reads fresh state. Idle jobs exit immediately.
  The previous plist is restored after a failed bootstrap when the job is
  confirmed absent. After a crash or an external edit, inspect Schedules and
  choose Repair Schedule if the active calendar differs from the config.
  A disabled agent is never automatically enabled by a settings edit.
- Check the helper’s Full Disk Access separately. Run Re-check to obtain
  current evidence between widely spaced backups.

### When the older registration blocks the calendar

A login can leave a valid calendar on disk while the earlier embedded agent
owns the same launchd label. Even a job that failed to spawn can occupy it.
In Schedules or setup, choose **Recover Calendar** and confirm. Loading the
saved calendar can start overdue work immediately.

Recovery requires the installed app, its enabled ServiceManagement registration
and a complete launchd description of the submitted interval job, including the
parent bundle, helper and tick arguments. The installer and tick locks protect
the check and unregister step. The app verifies the signed bundle, binds the
helper bytes and requires the managed plist to match this machine's current
plan. It leaves that file in place. With a busy lock, an edited plan, an
unrecognized job or incomplete evidence, it stops.

Only after ServiceManagement reports the registration gone and launchd confirms
the label is free does the app release the tick lock and bootstrap the same
file. It checks the loaded path, helper, arguments and calendar marker and
waits for a fresh helper probe. A probe shows that the helper started. Check
the backup history separately for completion. If interrupted, check Schedules
again. A remaining old registration can be recovered again. If the label is
free, use Repair Schedule. Recovery never boots out an unknown job, restores a
legacy registration or rewrites the calendar after an ambiguous result.

## Linux: systemd user timer

There is no app on Linux, so scheduling is installed from the helper itself:

```
restic-station-helper timer install [--interval <minutes>]   # default 2
restic-station-helper timer uninstall
restic-station-helper timer status
```

`timer` is compiled `#if os(Linux)` and does not appear in `--help` on macOS.
Both subcommands are idempotent: `install` overwrites the units in place (so
re-running with a different `--interval` just changes the interval), and
`uninstall` exits 0 with nothing installed.

### The two units

Shipped as templates in `packaging/linux/systemd/` for hand-installation and
distro packaging; `timer install` renders exactly the same text with
`<HELPER_PATH>` replaced. A unit test asserts the two cannot drift apart.

```ini
# restic-station.service
[Service]
Type=oneshot
ExecStart=<HELPER_PATH> tick
```

```ini
# restic-station.timer
[Timer]
Unit=restic-station.service
OnBootSec=2min
OnUnitActiveSec=2min
AccuracySec=1s
Persistent=true

[Install]
WantedBy=timers.target
```

- **`Type=oneshot`, no `Restart=`.** The tick is a batch job that exits, not a
  daemon. A `Restart=` on a timer-driven oneshot would retry a failing backup
  in a tight loop; a genuinely failing set is retried at its next scheduled
  slot instead (§Due computation).
- **No `[Install]` on the service.** It is activated by the timer. Enabling it
  directly would tick once per boot and never again.
- **`OnBootSec=` + `OnUnitActiveSec=` are what give Linux macOS's catch-up.**
  A machine that was off for a week ticks 2 minutes after it comes back, and
  that tick finds every set overdue from `schedule-state.json` — the same
  single catch-up run macOS gets from launchd coalescing missed
  `StartCalendarInterval` fires on wake.
- **`AccuracySec=1s` keeps the two-minute contract honest.** systemd otherwise
  defaults to a one-minute coalescing window, so a nominal two-minute tick can
  arrive almost three minutes later. A one-second window retains light
  coalescing without adding a full minute to wake/catch-up latency.
- **`Persistent=true` is kept deliberately, and is not what does that.**
  `systemd.timer(5)` scopes `Persistent=` to `OnCalendar=` timers, so with the
  monotonic pair above it has no effect of its own. It stays because it states
  the intent (*missed runs are caught up, never skipped*) and is the switch
  that carries that intent unchanged the moment the interval is expressed as a
  calendar expression. **Do not delete it as dead configuration** — deleting
  it would silently change behaviour for anyone who does make that switch.

### User units, never system units

Units go in `~/.config/systemd/user/` (or `$XDG_CONFIG_HOME/systemd/user/`).
The helper's state is `$HOME`-scoped — `AppPaths.default()` resolves under
`$XDG_STATE_HOME` — and its secrets are `0600` and owned by one user. A
root-run system unit would resolve a *different* data directory and then be
unable to read the secrets it found. Nothing the tick does needs privilege.

**No secrets in a unit or an `EnvironmentFile`.** Unit files are
world-readable; restic credentials come from the secret store at run time. The
only environment variable a unit ever carries is `RESTIC_STATION_DATA_DIR`,
and only when the user had it set in the shell they ran `timer install` from.

### Lingering — the failure mode that generates the bug reports

Without `loginctl enable-linger <user>`, systemd stops a user's units when
that user logs out. On a headless box everything reports healthy right up
until the ssh session ends, and then backups silently stop. `timer install`
checks `loginctl show-user <user> --property=Linger` (falling back to reading
`/var/lib/systemd/linger/<user>`, since `show-user` fails for a user with no
session) and prints a prominent warning with the exact fix:

```
sudo loginctl enable-linger <user>
```

It is **never run automatically**: it needs root, and a backup tool that
escalates privilege behind the user's back is a worse bug than the warning.

### No systemd: the cron fallback

`timer install` detects the absence of systemd — no `systemctl` binary, or
`/run/systemd/system` missing, i.e. `sd_booted(3)`'s own test, because a
container image can ship `systemctl` while PID 1 is something else — and fails
with the fallback rather than a confusing `systemctl: command not found`.
Nothing is written on such a host. The fallback is one crontab line and no
tooling:

```cron
*/2 * * * * /path/to/restic-station-helper tick
```

The one behavioural difference: cron has no equivalent of `OnBootSec=`, so a
tick missed while the machine was off is not replayed at boot — the next
scheduled tick picks it up instead. That delays catch-up by up to one interval
and **loses nothing**, because due-ness comes from `schedule-state.json`, not
from cron slots.

### `timer status`

The headless equivalent of glancing at the menu bar icon: whether both units
exist, whether the timer is enabled and active, the interval actually
installed (read back from the unit, not assumed), the linger state, the next
firing from `systemctl --user list-timers`, and what the tick has been doing
from `state/schedule-state.json` and `runs/index.jsonl`. Exits 0 when
scheduled backups really will happen and 1 otherwise, so it works as a health
check.

An existing but unreadable or checksum-invalid `schedule-state.json` is never
reported as "never run". It is preserved, copied byte-for-byte to the
content-addressed recovery path named in the error when readable, and makes
`timer status`/`status --json` unhealthy until an operator replaces the
canonical file. This prevents lost purge watermarks from silently authorizing
a second rewrite.

The last thing it prints is the verdict it exits on, so the exit code never
has to be inferred from the evidence above it:

```
  VERDICT     scheduled backups will NOT happen on this host (exit 1)
                - lingering is disabled — the timer stops at logout (`sudo loginctl enable-linger <user>`)
```

Every one of these is exit 1 — the question is "will this host keep backing
up", not "does a unit file exist":

| reason | why it stops backups |
|---|---|
| `systemdUnavailable` | nothing is scheduling the tick at all |
| `unitsMissing` | never installed, or `timer uninstall`ed and not reinstalled |
| `unitsIncomplete` | one unit deleted by hand; systemd refuses to start the timer |
| `notEnabled` | will not come back after a reboot |
| `notActive` | not firing now |
| `lingerDisabled` | systemd kills this user's units at logout — the single most common silent stop on a headless box |
| `configUnreadable` | `config.json` will not parse, so every tick exits 1 |
| `scheduleStateUnreadable` | schedule/check/purge bookkeeping failed integrity or safe-file validation, so every tick exits 1 until explicit recovery |
| `dataDirectoryMismatch` | the unit pins a *different* data directory than this command reads — the timer is fine, and ticks somewhere else |
| `dataDirectoryUnpinned` | the unit pins none, so the tick re-derives it from the user manager's environment (a unit written before #48) |

One deliberate exception: a linger state of **`unknown`** — neither
`loginctl` nor `/var/lib/systemd/linger` could be consulted, as inside a
container with no logind — does **not** fail. Nothing logs out of such a
host, so failing would make this check permanently red with no reachable fix.
Only a confirmed `Linger=no` counts.

### `status` and the scheduler

`restic-station-helper status [--json]` reports the same verdict under a
`scheduler` key. Linux uses the same code path as `timer status`; macOS asks
launchd directly whether the backup agent is loaded. A definite `false`
is a finding, while an unavailable probe remains unknown:

| `scheduler` | meaning |
|---|---|
| `{"kind": "unknown", "healthy": null, …}` | no systemd here; the documented fallback is a cron line, which nothing can inspect |
| `{"kind": "systemd-timer", "healthy": false, "problems": [...], …}` | a real finding — `status` exits 1 |
| `{"kind": "launchd-agent", "healthy": true, …}` | macOS launchd reports the backup agent loaded |
| `{"kind": "launchd-agent", "healthy": false, "problems": ["agentNotLoaded"], …}` | macOS launchd cannot find the agent — `status` exits 1 |
| `{"kind": "launchd-agent", "healthy": null, "problems": ["launchctlProbeFailed"], …}` | the launchctl probe failed; state is unknown and does not fail status |

`status`'s **exit code is not `health == "warning"`.** `AppHealth` is a single
glyph for a menu bar, so `running` outranks `warning` there — correctly: while
restic is working, "working" is the more informative thing to show. An exit
code is not a glyph, and a three-hour backup must not be able to hide a
disabled timer from a monitoring script for three hours. `status` therefore
exits on `HealthDerivation.hasWarningConditions`, which is the same rules
without that precedence. Both read one shared predicate, so "what counts as a
problem" has exactly one definition.

An unresolved destructive audit failure is the exception: `critical`
outranks `running`, exits 1, and blocks further destructive launches until
the canonical run evidence is reconciled.

The `null`/`unknown` cases contribute nothing to health, exactly as an absent
`fda-check.json` does. `status` used to assert `backgroundAgentEnabled: true`
on every platform, which read as "the scheduler is fine" and meant a Linux
host whose timer had been uninstalled went on reporting healthy for as long
as its last run stayed inside the staleness window.

## Tick algorithm (`restic-station-helper tick`)

Identical on every platform — this is the code path launchd's calendar
and systemd's `restic-station.timer` both invoke, and neither passes it any
scheduling information.

```
1. acquire locks/tick.lock (flock LOCK_EX|LOCK_NB); busy → exit 0 silently (previous tick still evaluating/running)
2. recover: for any runs/<id>/metadata.json with status "running" whose pid is dead → rewrite as "failed" (message "interrupted")
3. validate schedule-state.json; any unsafe or corrupt existing state → exit 1
4. load config; if no config or no sets → exit 0; if no usable restic → explain and exit 0
5. now = Date()
6. for each set (sequentially, config order):
     if isDue(schedule, lastBackupStart, now) → BackupEngine.runSet(set, trigger: .scheduled)
     if checkPolicy.enabled && checkIsDue(lastCheckStart, now) → BackupEngine.runCheck(set)
7. for each destination of each set: if last probe older than 30 min → Reachability.probe → write repo-status state
8. release tick.lock
9. if this computer reports to a web console: start `check-in --if-due` as a separate process, ignore its result, and on a calendar job go back to step 1 once, as another slot can have come meanwhile
10. exit 0
```

Step 9 also happens every 15 minutes while a tick works, and when an earlier step ends the tick with exit 1. A calendar job does neither: the hourly job beside it reports, and it must not wait. It changes neither the exit code nor any lock (`web-console.md`). On a Mac that is connected, a second LaunchAgent, `net.herila.ResticStation.check-in`, runs `check-in` once an hour. It isn't part of the backup schedule.

Sets run **sequentially** within a tick (restic saturates I/O; parallel sets thrash). The tick holds `tick.lock` for the whole duration including long backups; that is intentional — the per-set lock (below) exists so `Back Up Now` from the app still works for *other* sets while a scheduled run is in flight.

## Due computation (`ScheduleMath` — pure functions, fully unit-tested)

```swift
public enum ScheduleMath {
    /// The first instant strictly after `lastRunStart` at which `schedule` fires.
    /// lastRunStart == nil → .distantPast semantics (immediately due).
    public static func nextDue(after lastRunStart: Date?, schedule: Schedule,
                               calendar: Calendar) -> Date

    public static func isDue(schedule: Schedule, lastRunStart: Date?,
                             now: Date, calendar: Calendar) -> Bool
    // isDue ⟺ nextDue(after: lastRunStart) <= now

    /// Stable elapsed duration used by the first-backup health grace only.
    public static func approximatePeriod(of schedule: Schedule) -> TimeInterval
}
```

Rules (anacron semantics):

1. **Never-run set is immediately due** (`lastRunStart == nil` → due at first tick).
2. **At most one catch-up run.** Missing N slots (Mac asleep for a week with hourly schedule) produces ONE run when next awake, not N. This falls out naturally: after the catch-up run, `lastRunStart` = now, and `nextDue` is computed from the *schedule grid*, not from `lastRunStart + interval` — except `everyMinutes`, which is interval-from-last-start by definition.
3. **Grid definitions:**
   - `everyMinutes(m)`: due when `now ≥ lastRunStart + m minutes`.
   - `hourly(minute)`: fires at `minute` past each hour. Due when the most recent grid point ≤ now is > lastRunStart.
   - `daily(hour, minute)`: grid point once per day at hour:minute (in the user's current calendar/timezone).
   - `weekly(weekday, hour, minute)`: once per week; weekday 1 = Sunday … 7 = Saturday (Calendar convention).
4. **DST:** compute grid points with `Calendar.nextDate(after:matching:matchingPolicy:.nextTime)`. A nonexistent 02:30 on spring-forward day resolves to the next valid time; an ambiguous fall-back time fires once. Tests must cover both (fixed `TimeZone(identifier: "America/New_York")`, injected calendar).
5. **Clock skew:** if `lastRunStart > now` (clock moved backwards), treat as due at the next grid point after `now` (i.e. clamp lastRunStart to now); never go into a fire-loop.

`lastBackupStart` records **attempt** starts (success or failure) — a failing backup retries at the next grid slot, not every 2 minutes. Manual runs also set it. An attempt is one where restic launched, or was stopped by something other than the secrets: when a secret read after the pre-flight refuses before restic starts, the stamp is put back to its previous value, as if the pre-flight had refused, so the next tick retries (#170). Online-only files in a local cloud repository are not a secret-store problem and the pre-flight never checks for them, so a run refused for them keeps its stamp; putting it back would repeat that failed run on every tick. If the schedule state cannot be written to put the stamp back, the run reports an infrastructure failure, since the stamp then holds the retry off. `lastCheckStart` follows the same rule.

**A first backup cannot remain silently overdue forever.** A resolved set with no run history, no `lastBackupStart`, and no current run becomes a health warning after `max(approximatePeriod(schedule), 24 hours)`: 24 hours for every-minutes/hourly/daily schedules and seven days for weekly. The grace is measured from the later mtime of `config.json` and host-local `machine.json`, clamped to `now` for clock skew. If neither mtime can be read, the condition stays off rather than manufacturing a warning. Any attempted or in-flight run disables this first-run condition; ordinary run outcome and destination-staleness rules take over from there.

**Check scheduling:** fixed weekly cadence. `checkIsDue` = `lastCheckStart == nil || now − lastCheckStart ≥ 7 days`, evaluated only when no backup for the same set is due in the same tick (backup wins; check runs on a later tick). Each scheduled check uses `--read-data-subset=<cursor+1 mod t>/<t>` against the **primary**, advancing `checkSliceCursor` on success only. Secondaries are checked structure-only (no `--read-data-subset`) every 4th check *if reachable*.

## Purge-exclusion ordering

When a set has `purgeExcludes` this destination's `appliedPurgeExcludes`
watermark does not already record, a successful scheduled backup run adds a
purge phase for the still-pending patterns. Once every pattern is recorded,
the purge phase is skipped.

**Why the watermark is sufficient authority to skip.** A purge pattern is also
a *forward* exclude: `backup` receives `BackupSet.effectiveBackupExcludes`,
which is `excludes` followed by `purgeExcludes`. After a rule has been applied
retroactively, no snapshot this host writes afterwards can contain it, so the
rewrite is a one-time historical cleanup rather than an obligation to re-run
every tick. Re-running it unconditionally costs a full repository rewrite scan
per scheduled run and — because every purge yields a *bounded* generation, and
a bounded generation withholds `markSynced` and retention — leaves a
purge-enabled set with no reachable clean run: retention and prune stop
permanently and mirrors read as stale forever.

**What this deliberately does not chase.** A peer host still on an older
config can write a snapshot containing the pattern after this host's watermark
is set. That snapshot is attributable here only when the set names the peer in
`machines`. On any destination the peer itself owns, it heals the snapshot from
its own watermark once it picks up the shared config. Under-purging is
recoverable; over-purging is not.

**One case the peer cannot heal, and neither can this host.** A mirror scoped
away from the peer by `machines` is reachable by the peer's *snapshots* but not
by its *purge*. Host A applies rule R everywhere it owns and satisfies its
watermark. Peer B, still stale, writes matching snapshot S to the shared
primary. A's next run has no pending patterns, so its copy is unbounded —
it takes every primary snapshot the mirror lacks — and ferries S to A's mirror
M. B then upgrades and rewrites S on the primary, but B has M disabled and
never purges it; A will not either, because its watermark records R as applied
and manual apply narrows by that same watermark and refuses a token with no
pending pair. S stays on M until ordinary retention forgets it.

This is still the under-purge direction and violates none of the invariants
below, so it is accepted rather than chased: closing it means either an
unbounded rewrite scan per tick (the cost this gating exists to avoid) or
letting a host purge a destination it was configured not to touch. The remedy
is manual and external — `restic forget` against the mirror, or briefly
enabling M for a host that can purge it. Keeping the fleet's config in lockstep
avoids the window entirely.

A lost watermark is likewise recoverable by construction: the pattern reads as
pending again, the next run re-runs the rewrite, restic reports a no-op (see
`docs/restic-cli.md` §rewrite), and the watermark is re-established. Nothing
infers a watermark from historical run records.

The fixed order is:

1. back up the primary with the effective forward excludes;
2. purge the primary with `rewrite --forget` over its currently attributed
   snapshot ids, for the patterns its watermark does not already record;
3. for each reachable secondary, revalidate and purge it first, then copy only
   from the primary snapshot generation produced by step 2;
4. resolve the purge outputs to full primary snapshot ids and select bounded
   copy operands from those allowed by the mirror's host filter. A peer can
   still add a snapshot to the primary, so a bounded copy never advances
   mirror freshness and never authorizes mirror retention. Snapshots the mirror
   already holds from its own purge are left out, in this and every later
   copy, because restic would copy them again
   (`docs/restic-cli.md` §Copying after a purge);
5. run primary retention last only for an unbounded copy generation. A bounded
   generation withholds retention on both mirrors and the primary because a
   peer snapshot omitted from copy must remain recoverable at the source.

### Purge safety invariants

These are the terminating conditions for a purge review: a change that keeps
all four is safe, and a residual race that cannot violate one of them is
bookkeeping, not danger. State which one a new mechanism protects, rather than
adding another layer of revalidation.

1. **Destructive commands name explicit full snapshot ids.** `rewrite
   --forget` never runs against "whatever is in the repository": the ids are
   resolved and revalidated at the spawn boundary. A snapshot that appears
   after the observation is therefore absent from the operands — it is not
   silently included.
2. **A bounded generation withholds retention.** When the copy operands are
   pinned to a specific generation, neither mirror nor primary `forget` runs,
   because a peer snapshot omitted from the copy must stay recoverable at the
   source. Retention resuming is the signal that a run was unbounded. A later
   copy that names snapshots only to avoid duplicates is not pinned: both
   repositories are read again after it, what another machine added meanwhile
   is copied too, and unless the mirror then has every
   snapshot of the primary, retention is withheld on that mirror and on the
   primary (`docs/restic-cli.md` §Copying after a purge).
3. **The watermark is asymmetric.** Losing one costs a single idempotent
   `rewrite --forget` that restic reports as a no-op. *Fabricating* one skips
   real work permanently. So a watermark may only be written from evidence
   observed in this run — a terminal successful purge child, or a plan proven
   to have nothing to rewrite because the repository was observed empty during
   the all-destination planning pass (the case at the end of this section).
   An empty `snapshots` listing alone is not that observation.
   It is never inferred from historical run records, and a lost one is left to
   heal by re-running rather than reconstructed.
4. **Evidence is bound to the thing that consumes it.** Schedule-state reads,
   the companion lock, and every durable publication resolve through one
   retained `state/` descriptor; repository identity is re-read inside the
   runner at the spawn boundary. A check that is merely *recent* is not
   binding (`AGENTS.md` §Safety 1).

Under-purging is recoverable; over-purging is not. Where those trade against
each other, refuse or repeat work rather than widening what a destructive
command may touch.

**Attribution** decides which snapshots a purge is allowed to touch, and is
therefore normative. A `snapshots --json` listing is filtered in Swift. It
covers the whole repository unless the destination sets `RESTIC_HOST`, which
limits it, and so the purge, to that host (`docs/restic-cli.md` §snapshots). A
listed snapshot is attributed to the set when **both** hold:

- every path in the snapshot is a member of the set's source union — the
  shared `sources` plus every machine override's `sources`, since an override
  replaces rather than merges; and
- the snapshot's hostname matches the local machine identity or one of the
  set's `machines` keys, compared after `MachineIdentity.slugify`.

Every other listed snapshot is *unattributed* and is shown as such in the preview rather
than silently skipped. Two consequences are deliberate:

- The machine running the purge is **always** in the hostname set, whether or
  not the set has a `machines` entry for it (`HelperContext` inserts its own
  `machineId`). Its own snapshots are therefore attributable. What no
  `machines` entry protects is a snapshot written by some *other* host: that
  host's name is not in the set, so this machine never purges it.
  Under-purging is recoverable; over-purging is not.
- Membership is by subset, not equality, because a set's `sources` change over
  time and historical snapshots carry the older list. Where several sets share
  one `repoURL` on one machine, a snapshot of set A whose paths all fall inside
  set B's source union is attributable to **both**. The preview lists the exact
  snapshot ids and the confirmation token is bound to that list, so the
  operator sees them — but sets that share a repository should not overlap in
  sources if only one of them is meant to be purged.

The primary purge failure stops mirroring. A secondary purge failure skips
that secondary's copy but allows another mirror to proceed. Copying into an
unpurged secondary would leave its old snapshots alongside the primary's
rewritten replacements, so it is never allowed. The per-destination pattern
watermark advances only after that destination's purge child succeeds, or
when the plan matched nothing **and** nothing was declined — an empty
repository has nothing to rewrite. A plan that matched nothing while snapshots
*were* declined instead fails the complete apply during its all-destination
read-only planning pass, before token consumption or any rewrite/copy launch:
that combination is evidence attribution is wrong, and recording the patterns
as applied would create a false success-shaped outcome.

A plan that listed no snapshot at all proves nothing by itself: `RESTIC_HOST`
may hide every snapshot. So the repository is read once more without the
variable, and its snapshot files are listed by name (`list snapshots`), which
also shows the ones restic cannot read. It counts as empty only when both are
empty (#242). Otherwise nothing is recorded:

- **Unreadable snapshots, or no usable answer:** the purge fails, and like any
  failed purge it skips that destination's copy.
- **Hidden snapshots, in a backup run:** the purge stays due, a warning says so,
  and the run goes on to the copy. Refusing would be permanent for a machine
  that joins a shared mirror with `RESTIC_HOST` set: none of its snapshots are
  there until that copy. The copy obeys the same variable, also when it names
  ids (`docs/restic-cli.md` §Copying after a purge), so it cannot put rewritten
  snapshots next to hidden originals. If the variable excludes the whole
  bounded generation, or every snapshot of a nonempty primary listing on an
  ordinary run, the copy is recorded as failed.
- **Hidden snapshots, in `purge apply`:** refused in the planning pass, with the
  token unspent (`operation_not_allowed`).

A removed pattern stays recorded as history, but only currently configured
patterns are revalidated.

Both manual and scheduled apply narrow each destination to the preview
patterns absent from its watermark, read beneath the held schedule-state
lease, and refuse a token with no pending pair. Divergent primary/mirror
progress therefore neither repeats completed work nor invalidates work another
destination still owes.

Terminal successful purge metadata is durably committed before the watermark.
If the watermark's directory fsync then fails and a crash loses its visible
rename, the pattern simply reads as pending on the next run and the rewrite
re-runs as a no-op. Reconstructing the watermark by inferring it from
historical run records was removed: it derived authority instead of observing
it, for the sole benefit of skipping one idempotent restic invocation.

The repository id is queried inside the runner immediately before the
synchronous executable/token/audit/spawn boundary, and the complete repository
snapshot-id set is re-listed there and compared with the generation observed
during token revalidation. Malformed identity or snapshot JSON retains an explicit
infrastructure reason instead of being collapsed into secret unavailability. A
replacement or stale-host backup in the earlier planning window refuses launch
and restores a first-child token. Every full snapshot id in each destination's
complete launch generation — selected or unattributed — must also have a
unique eight-character prefix,
because those prefixes are the only old-id keys in restic's rewrite transcript;
ambiguity refuses before token consumption or destructive launch.

No run history of any shape can stand in for the watermark. Run records carry
purge metadata as **audit evidence only**: a pattern stays pending until this
host observes that destination's own terminal success, so evidence from a
replaced repository, from a same-id repository restored to a pre-purge
generation, or from a malformed, incomplete, or only partially matching record
cannot suppress the rewrite — it re-runs as a no-op and re-establishes the
watermark. That retained metadata is still bound into the independently
verified index projection, so tampering with the recorded patterns, repository
id, or snapshot mapping stays detectable at audit time.

There is no Restic CLI transaction that can hold the repository lock across
the separate attribution query and `rewrite --forget` spawn. The remaining
cross-host race is contained by the terminal rewrite metadata: it maps every
full snapshot id in the launch-time repository generation to its resulting
short id, including identity mappings for legitimate no-ops and unattributed
snapshots. Scheduled `copy` passes only those result ids as operands. A
snapshot created after the launch observation is absent from the copy argv. It
carries the forward excludes if this host wrote it, and is a peer's snapshot
otherwise — see the multi-host disposition above. Before copying, Restic Station resolves each output
prefix to exactly one live full snapshot id and supplies the full ids as copy
operands; an absent or ambiguous result fails closed. No later primary query
can bind evidence atomically through retention on a different repository, so a
successful bounded copy deliberately withholds both `lastSyncedAt` and mirror
retention. Prefix ambiguity fails before rewrite instead of becoming a
post-mutation audit failure or widening the copy.

## Locking

The operation-exclusion locks use `flock(2)` `LOCK_EX | LOCK_NB` on files under `locks/` (advisory; auto-released by the kernel on process death — no stale-lock cleanup needed; the files themselves persist, their existence means nothing). `AppPaths` creates every fresh internal lock-owning directory (`locks/`, `state/`, and `runs/`) through verified descriptors and pins it to `0700` after umask, so setup cannot create a tree the lock verifier then refuses. Each created or opened lock inode is likewise descriptor-pinned and verified at exact `0600`, including when a restrictive umask stripped owner bits at creation. Existing unsafe `locks/` or `runs/` directory modes are not silently repaired: live health still reports them. `state/` no longer re-tightens an existing mode either: a pre-existing `0755` is left in place, exactly as it is for `runs/` and `locks/`, while a pre-existing group/world-writable `state/` **refuses setup**. Note what that does and does not buy: `FileLock.verifyDirectory` rejects only group/world *write*, so a retained `0755` is not surfaced by live health either — it is accepted, not reported. That is deliberate rather than a gap to close, since a listable directory exposes nothing another uid can act on and the protection inside `state/` is per-file, but it does mean no diagnostic names it. A newly created `state/` is still pinned to `0700`. Not repairing cuts both ways, so a *restrictive* existing mode is refused too: `0500` or `0600` leaves the directory unusable — locks and temp files cannot be created — and is now reported with its own `chmod 700` guidance rather than silently accepted. (Which layer catches a mode without owner search is platform-dependent: Darwin's `O_SEARCH` needs execute so the open fails, while Linux's `O_PATH` opens regardless and the mode check refuses. Both refuse.) Automatic repair is what reintroduces the hazard — a refusal cannot be made atomic with a later `fchmodat`, so a directory that both refuses and repairs still has an interval in which a widen lands after the check and is erased by the chmod. Not repairing removes the interval instead of narrowing it; inside `state/` the protection that matters is per-file anyway. Setup runs long before the safety-authoritative schedule-state read (`Tick` calls `ensureDirectories()` roughly fifty lines earlier), so tightening that mode would erase the very evidence the read fails closed on and leave a healthy-looking tree after an exposure another uid could have written through. The refusal is made on the descriptor in hand rather than on a pathname pre-check, names the mode and the `chmod`, and deliberately leaves the mode in place until an operator acts. Because a scheduled tick exits at that call, it also carries the trusted-copy guidance the schedule-state reader would have given: an operator who only repairs the mode and restarts could otherwise admit a forged, checksum-valid watermark. `state/` is also the immediate lock parent for `schedule-state.lock`, so the schedule-state **read** path applies the same group/world-writable refusal to it that the lock verifier applies — one directory policy however `state/` is reached, rather than a weaker one on the path that publishes quarantine copies. Write bits only: a legacy `0755` `state/` still reads. Companion locks use the same primitive to serialize shared local files:

| Lock | Held by | Purpose |
|---|---|---|
| `config.lock` | a `config.json` write; readers wait up to 60 seconds for it | serialize Restic Station writers; app saves additionally compare the edit-start fingerprint immediately before atomic replacement |
| `tick.lock` | the whole tick | prevent overlapping scheduled evaluations when a backup outlives StartInterval |
| `destructive-audit.lock` | destructive audit verification through terminal commit | serialize the fail-closed audit gate across every set; kernel release distinguishes a live helper from a recycled PID |
| `run-publication.lock` | run-directory publication and destructive-audit verification | prevent a verifier from observing a run directory before its initial metadata; separately serialize verifiers so their contention is never mistaken for a live destructive operation |
| `set-<setId>.lock` | any run touching that set (scheduled or manual, incl. restore & prune) | one operation per set at a time |
| `health.lock` | a live health probe | exercise the backing filesystem's actual `flock(2)` support without contending with production work |
| `state/health.lock`, `runs/health.lock` | a live health probe | exercise `flock(2)` on state/run filesystems when they are separate mounts |
| `console.lock` | `connect`, `check-in`, `remote-changes allow`/`stop`/`review` or `disconnect` | one at a time. A review waits up to ten seconds for it, the others don't; never taken by a backup, and not part of locking health (`web-console.md`) |
| `secrets.lock` | any secret-store mutation | serialize file-backend read-modify-write and keychain capture/update/conditional rollback across app and helper CLI |
| `state/schedule-state.lock` | a schedule-state mutation; for purge, the trusted read through rewrite completion and watermark commit | serialize schedule timestamps, check cursors, and purge watermarks across sets; bind destructive state evidence through use |
| `state/preview-tokens.lock` | a preview-token mutation | preserve single-use destructive capabilities across sets |
| `runs/index.jsonl.lock` | a run-index append | keep append ordering and records intact across sets |

`FileLock` API: `init(path:trustedRoot:leaseToChildren:)` (set locks pass `true`: the lock is inherited by every subprocess while held, so it outlives a helper killed mid-run — #114, `architecture.md` §Process & threading model), `acquire() -> LockAcquireResult`, `probe() -> LockFailure?`, `release()`, RAII deinit-release. Production callers supply the data root as an owner-controlled boundary. Setup first rejects an immediate root parent that gives another uid unprotected write-and-search replacement access. The root is then resolved with `openat(2)` through that verified parent descriptor; the root and the lock's direct parent are opened without following symlinks and verified as directories owned by the effective uid. The direct lock parent must not be group/world-writable, while the root and its parent may use normal sticky-directory protection. This immediate-parent boundary deliberately does not claim to audit every ancestor or filesystem ACL. The lock filename is finally resolved with `openat(2)`. Together these checks prevent another local user from renaming the data root, or unlinking a flocked inode within it, and making another helper acquire a distinct lock tree at the same pathname. Lock files are opened `O_NOFOLLOW | O_CLOEXEC` at `0600`, and an `fstat` on the descriptor requires a regular file owned by the effective uid. A pre-existing broader mode is tightened through the open descriptor; failure to tighten or verify the resulting owner-only mode is a lock failure. `O_CLOEXEC` is descriptor hygiene, not orphan-process supervision: `Foundation.Process` closes unknown descriptors independently, so lock continuity must not depend on accidental inheritance.

**`busy` and `failed` are different answers, and callers must treat them differently** (#110). `acquire()` returns `busy` only for `EWOULDBLOCK`/`EAGAIN` — a peer genuinely holding the lock. Everything else — an uncreatable `locks/`, `EACCES`, a symlink at the path, a lock file belonging to another user — is `failed`, and:

- `tick` exits **non-zero** rather than returning quietly, so launchd/systemd sees a failing unit instead of a clean pass;
- `BackupEngine` records a **`.failed`** index entry, not the benign `.skipped` one, so `HealthDerivation` counts it and the menu bar and `status` both show a warning;
- the polling lock users (`schedule-state`, `runs/index.jsonl`, the secret store) throw **immediately** instead of spending their whole timeout and then blaming contention;
- `status --json` and the app probe independently and live (`LockingHealth`), because the fault usually prevents writing the very record that would report it. The probe takes `flock(2)` on dedicated stable health inodes in `locks/`, `state/`, and `runs/` (contention there also proves locking works), probes every known companion lock without creating it, refuses dangling and live symlinks through descriptor-relative `openat(..., O_NOFOLLOW)`, reports inability to enumerate `locks/`, and uses both a non-mutating `faccessat(..., AT_EACCESS)` check and an actual create/remove on each lock-owning filesystem. Each actual allocation happens inside an owner-only nested `.health/` directory, so it catches full-filesystem and quota failures without triggering the app's parent directory watchers. Health creates and validates those scratch directories; normal operation setup never depends on them. Intrinsic damage confined to a health-only inode or scratch path therefore makes the probe inconclusive (`usable: null`, scope `diagnostic`) without claiming backup, check, restore, or maintenance locks are unusable. A failed `flock(2)` capability check or inability to allocate the fresh scratch inode remains a machine-wide production outage even when the failure is reported at a health-only path, because production lock acquisition needs that same capability. Diagnostic failures still warn and exit non-zero so monitoring never turns falsely green. Only configured set ids are probed; persistent orphaned or malformed set-lock names cannot block work and are ignored. The app keeps direct vnode watches on every existing lock inspected by health because child metadata changes do not reliably surface as parent-directory `.attrib` events; parent watches on `locks/`, `state/`, and `runs/` discover creation and replacement and recover after delete/rename/recreate. A damaged configured `set-<setId>.lock` is scoped to that set; damage confined to mutation-only `secrets.lock` is scoped `administrative`; shared operation-lock and directory failures are probed first and remain machine-wide so a simultaneous broader outage cannot be understated.

Schedule state and run history are part of operation correctness, not logging hygiene. A backup or check does not launch restic unless its attempt timestamp and initial running record can be stored; every later copy, check, retention, purge, restore, and initialization likewise fails as infrastructure if its own initial record cannot be created. A successful purge does not report success unless its watermark can be stored, and a terminal child that cannot be appended to the run index propagates a typed infrastructure failure so `tick` exits non-zero. A manual purge distinguishes failures known to precede the first rewrite from failures after destructive work may have run; the latter require repository inspection rather than encouraging a blind retry. Independent later mirrors and primary retention still run after a secondary-only infrastructure failure, but the aggregate tick remains failed. Otherwise a broken local store could suppress work or repeat backups, checks, or destructive rewrites while both the command and health record looked successful.

These were one `false` until #110, which is how an unusable data directory became a silent, permanent, exit-0 stoppage of every scheduled backup.

A contended `tick.lock` is **not** a failure and still exits 0: `tick` holds it for the whole of any backup it starts, so on a host with a backup longer than `StartInterval` every intervening tick finds it busy. A manual `run-set` finding the set lock busy exits code 2 and writes a `.skipped` index record; the app surfaces "already running".

restic's own repo lock is the last line of defense (exit 11 → auto-`unlock` of stale locks + one retry, see restic-cli.md); ours prevent the normal cases.

## Staleness

For every destination: `stale ⟺ now − lastSyncedAt > stalenessWarningDays` (per-set setting, default 14). Offline secondaries are *expected* to go stale — that is exactly what the warning is for ("your external drive hasn't been plugged in for N days"). Staleness drives: yellow badge in destination lists, menubar warning state, and (T18+) an optional user notification. A destination with no successful sync ever counts as stale once its set has ≥ 1 successful backup.

### Catch up one mirror (macOS and Linux)

A failed mirror probe leaves a skipped copy in the backup group. The successful
primary stays successful. Check the reason in Runs and the last verified sync
in destination status. Reconnecting alone never clears the missed copy reason.

Use **Retry Mirror Copy** in a skipped, failed or incomplete copy's details
on macOS, or run `restic-station-helper run-set --set <uuid> --kind copy --dest <mirror-uuid>`.
This copies all missing eligible snapshots to the selected enabled mirror.
It neither creates a primary snapshot nor changes the backup clock. It never
runs purge or retention. A busy set returns exit 2 without starting a run.

The helper holds the set lock and checks the resolved set and purge watermarks.
Pending purge work needs an ordinary backup first. It verifies distinct repository
IDs, matches the full listings against snapshot storage and selects full IDs
using the effective host filter. No eligible source snapshots means refusal.
It rechecks the inventories, settings and executable at launch. Unlike a copy
of purge outputs, this retry verifies all eligible content again after copying.
Only a complete match advances sync time. A current mirror needs no copy.
An interruption or a changed repository can leave work to retry. No sync time
can authorize later retention.

**If the primary and mirror report the same repository ID**, the retry stops
before copying. Check where both destinations resolve. Two paths can point
to the same storage, and a file-by-file clone also keeps the original ID.
If you cannot rule out two paths to the same storage, pause the schedule
while you check. An ordinary backup can run retention.

If you have verified that the stores are separate, the next ordinary backup
can still [copy eligible snapshots](restic-cli.md#copy-mirror-primary--secondary).
Check the copy result in Runs and look for the missing snapshots on the
mirror. A successful copy leaves the IDs unchanged, so the helper still
refuses manual retries and manual mirror pruning.

When setting up a new mirror, use `init-secondary`
on an empty destination to share chunking parameters while giving the
mirror its own ID.

## What the app does (and doesn't)

The app is macOS-only; on Linux the helper is the whole product.

The app computes launch times. Only the helper decides whether work is due. It renders `schedule-state.json` + `repo-status-*.json` + `nextDue()` (calling ScheduleMath for display only), registers/unregisters the LaunchAgent, and invokes the helper for manual actions. A schedule-state integrity failure makes the menu-bar glyph critical, names the recovery requirement in both menu and window, and disables **every** Back Up Now entry point until the canonical file is explicitly repaired. `AppModel.backUpNow` repeats that guard so a missed or future view cannot spawn the helper:
- `Back Up Now` → `restic-station-helper run-set --set <uuid>`
- kick a tick early (after config edits) → `launchctl kickstart gui/<uid>/net.herila.ResticStation.helper`

The Linux equivalent of that last line is `systemctl --user start
restic-station.service`, but nothing in the project runs it: there is no UI to
edit config from, so there is no moment at which a tick needs forcing.

### Schedule diagnostics on macOS

In Backup Sets → Schedules, Check Now reads settings, history and registration.
When registration is enabled, the app also asks launchd whether it has the job
loaded (`launchctl print` for the helper in this user’s GUI domain). It checks
on activation and approximately every two minutes while the app is open.
A loaded calendar whose schedule identifier disagrees with the resolved configuration reports `agentScheduleMismatch` and exits 1. An unsuccessful query is unverified unless macOS specifically reports the
service missing. When launchd reports `job state = spawn failed`, the app warns even though
registration succeeded. The CLI reports `agentLaunchFailed` and exits 1.
Idle time between ticks is normal. A loaded job does not prove backups succeeded.

The view uses Core’s per-machine due dates. Four minutes
after a due time, a set with no active work is marked overdue. A first backup
still uses the first-backup rule above. A late start can mean sleep, another
long backup, or a failed job. The warning never changes the schedule or
launches work. Enabling the background agent is a separate action and can
immediately start due work. It runs while the user is signed in, independently
of the app. Back Up Now follows the existing manual path.
