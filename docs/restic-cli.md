# restic CLI contract

Everything in this document was **verified against restic 0.18.1 on macOS (arm64)** — argv, exit codes, and every JSON sample below are captured real output (lightly sanitized paths/hostnames), stored verbatim in [`docs/fixtures/`](fixtures/). The rewrite transcripts were additionally captured against restic 0.19.1 because that command has no JSON mode. Parser implementations MUST be written against these fixtures (copied into `Core/Tests/ResticStationCoreTests/Fixtures/`) and MUST tolerate unknown extra fields (`init(from:)` via keyed containers or plain `Decodable` structs — never `assert` on shape).

## General invocation rules

- The restic binary path is resolved once, at load: `machine.json`'s `resticPath` → the deprecated `AppConfig.resticPath` → discovery (`data-model.md` §machine.json). Always absolute. Never rely on `PATH` — GUI/launchd processes get `/usr/bin:/bin:/usr/sbin:/sbin`.
- Repository selection: always explicit `-r <repoURL>` (equivalently `RESTIC_REPOSITORY`; we use `-r` so argv is self-describing in logs).
- Environment assembled per destination, replacing the inherited env with a minimal one:
  - `HOME`, `USER`, `TMPDIR` passed through (restic/keychain need them)
  - `PATH=/usr/bin:/bin:/usr/sbin:/sbin` — fixed, not inherited; restic's `sftp:` backend locates `ssh` via PATH. Overridable per destination via `nonSecretEnv` (e.g. prepend `/opt/homebrew/bin` for an `rclone:` backend)
  - `RESTIC_PASSWORD_COMMAND` — produced by the active `SecretStore` (T23), **not** hard-coded:
    - keychain backend (macOS default): `/usr/bin/security find-generic-password -s restic-station -a <dest-uuid-lowercase> -w`
    - file backend (Linux default; opt-in on macOS via `RESTIC_STATION_SECRET_BACKEND=file`): `<absolute-helper-path> print-password --dest <dest-uuid-lowercase>`
  - the active `SecretStore`'s `passwordCommandEnvironment` — empty for the keychain backend, and `RESTIC_STATION_DATA_DIR` + `RESTIC_STATION_SECRET_BACKEND=file` for the file backend. **This is load-bearing:** we replace restic's environment, restic's password-command child inherits the replaced environment, and that child is another copy of our own helper which resolves its store from its own environment. Without these two variables it would read the *default* data directory with the *platform-default* backend and fail to find a password this process just read successfully.
  - `RESTIC_CACHE_DIR=~/Library/Caches/net.herila.ResticStation/restic` (expanded)
  - `Destination.nonSecretEnv` entries
  - secret env from the store's `<uuid>-env` item (a JSON dict, fetched by our code and injected as real env vars — restic's password-command mechanism only covers the repo password, not e.g. `AWS_SECRET_ACCESS_KEY`)
- `RESTIC_PASSWORD_COMMAND` is word-split by restic itself (not `sh -c`). Never build it from user input.

  **Splitting rules, verified empirically against restic 0.18.1 (T23)** — restic uses its own shell-like splitter, so the exact capabilities matter once a path can contain a space:

  | Form | Result |
  |---|---|
  | `/usr/bin/security find-generic-password …` (no metacharacters) | works — this is the keychain backend's fixed form |
  | `"/path/with spaces/helper" print-password --dest <uuid>` | **works**; a double-quoted argument may contain spaces, single quotes, `$` and `\` literally, and unquoted arguments may follow it |
  | `'/path/with spaces/helper'` | works — single quotes behave the same |
  | `/path/with spaces/helper` (unquoted) | fails: `fork/exec /path/with: no such file or directory` |
  | `'/path/it'\''s/helper'` (POSIX escape) | **fails** — restic's splitter has no backslash escape |
  | `"/path/with a \" quote/helper"` | fails: `double-quoted string not terminated` — a path containing `"` cannot be expressed at all |

  `FileSecretStore.quoteForRestic(_:)` therefore double-quotes the helper path only when it contains a character outside `[A-Za-z0-9/._+=:,@-]`, so the common case emits the same unquoted shape the keychain backend does. A helper path containing a literal `"` is unrepresentable and is documented as such rather than worked around.
- restic trims a trailing newline from the password command's output, but `print-password` deliberately emits none: a password that legitimately ends in a newline must round-trip through `secret set` → `print-password` unchanged.
- Add `--json` to every command that supports it. `check` and `unlock` have no JSON mode — capture text.
- Never pass `--no-lock`.

## Remote maintenance

For an `sftp:` destination whose `remoteMaintenance.enabled` is true,
standalone pack reclamation runs on the SSH host. The remote login shell
receives every operand single-quote escaped. The repository password is
written only to SSH stdin and remote restic reads it with `-p /dev/stdin`. If
SSH or remote restic is unavailable, prune fails; it never falls back to a
local network prune. Rewrite remains local.

`sshTarget` and `remoteRepoPath` are settings of their own, separate from the
destination's URL, so they can reach a different repository: another one with
the same password, or an old copy of the mirror's files. A **mirror** is pruned only after it was
compared with its primary (§Matching a mirror's snapshots to its primary's), and
that comparison reads the destination's URL. Before both the preview and the
real prune, the helper therefore runs, with the same SSH options and the
password on stdin:
```
<remote restic> -r <remote path> -p /dev/stdin cat config
<remote restic> -r <remote path> -p /dev/stdin list snapshots
```
Both the repository id and the set of snapshot ids must equal the ones just
compared. The id alone is not enough: a copy made with `cp -a`, rsync or a
filesystem snapshot keeps it, and a stale copy differs only in its snapshots.
Any difference refuses, and so does a read with no complete answer within 30
seconds. A snapshot added or removed during the check also differs, so the
message says to try again first.

What this cannot tell: an identical, current copy looks exactly like the
mirror, and a repository replaced on the host between these SSH sessions and
the prune's is not detected. The prune removes only data that no snapshot in
the repository it reaches references. A **primary**
claims nothing about another repository and needs only its password, so its
remote path is not checked: a wrong one reclaims space in the wrong repository,
where it can still remove only data that no snapshot references.

SSH options, and why each is there:

| Option | Reason |
|---|---|
| `BatchMode=yes` | Never prompt. A scheduled helper has no one to answer. |
| `StrictHostKeyChecking=yes` | **Not `accept-new`.** This channel carries the repository password, so trust-on-first-use would hand it to whoever answers the first connection — and that MITM then satisfies the `restic version` preflight. The operator has already ssh'd to the host to configure the destination, so the key is normally pinned; when it is not, the preflight recognises the host-key failure and says to connect once with `ssh` to verify and record the key. |
| `ConnectTimeout=15` | Bounds the handshake. |
| `ServerAliveInterval=15`, `ServerAliveCountMax=3` | Bounds a session that is *established but dead*. `ConnectTimeout` does not cover this: a NAT or firewall dropping an idle flow mid-prune leaves ssh blocked forever, and the helper hangs **holding the set lock**, silently stopping every scheduled backup for that set. A wall-clock timeout is deliberately not used instead — a legitimate prune runs for hours, and only a keepalive distinguishes slow from gone. |

## Exit codes (verified)

| Code | Meaning | Category (see architecture.md) |
|---|---|---|
| 0 | success | success |
| 1 | fatal error (backup: no snapshot created) | terminal |
| 2 | Go runtime error | terminal |
| 3 | backup completed but some source files could not be read — snapshot WAS created | warning |
| 10 | repository does not exist | terminal (distinct message: suggest checking path / init) |
| 11 | repository already locked | retryable once via `unlock` (stale-lock removal), then terminal |
| 12 | wrong password | terminal (distinct message: "check the stored password") |

Verified samples: `exit-codes.txt`, `err-norepo.txt` (`Fatal: repository does not exist: …`), `err-wrongpw.txt` (`Fatal: wrong password or no key found`).

**JSON-mode errors:** with `--json`, fatal errors arrive as an NDJSON line on **stdout**:
```json
{"message_type":"exit_error","code":11,"message":"unable to create lock in backend: repository is already locked by PID 97063 on example-mac.local by user (UID 501, GID 20)\n…the `unlock` command can be used to remove stale locks"}
```
(fixture `locked-error.json` — captured live when a concurrent copy held the lock). Parsers must accept `exit_error` on any streamed command and surface `message`.

**Stale locks:** `restic unlock` (fixture `unlock.txt`: `successfully removed 1 locks`) removes only locks belonging to dead processes — safe to run automatically. On exit 11 during a scheduled operation: run `unlock`, retry once, then fail terminal.

## Commands

### init (primary)
```
restic -r <repo> init --json
```
Output (`init.json`): `{"message_type":"initialized","id":"4c743a24…","repository":"primary"}`. Repo-exists error → exit 1 with message containing `config file already exists`.

### init (secondary, shared chunker — REQUIRED for mirrors)
```
restic -r <secondaryRepo> init --json --from-repo <primaryRepo> --copy-chunker-params
```
plus env: destination's password/env as usual, **and** `RESTIC_FROM_PASSWORD_COMMAND=/usr/bin/security find-generic-password -s restic-station -a <primary-uuid> -w` (and primary's secret env merged in — note: if primary and secondary both need conflicting env like two different `AWS_SECRET_ACCESS_KEY`s, use `--from-password-command` CLI flag for the password; conflicting *other* secret env across two S3 accounts is a known v1 limitation — document in UI as "two S3 destinations in one set must use the same credentials" and revisit post-v1).
Output (`init-secondary.json`): same `initialized` message. Without `--copy-chunker-params` deduplication between primary and mirror is destroyed — the flag is non-negotiable.

### Manual mirror retry

The helper captures both secret environments once. It checks each repository
with its own credentials and then verifies the same repository and snapshot
IDs under the combined settings that the copy will use. A conflicting variable
refuses the retry, except for `RESTIC_HOST`, which selects eligible snapshot
IDs before launch. Store comparisons may veto a retry but never replace the
captured values. The password commands still resolve passwords by destination.

The retry checks the stored password and environment for each repository before
probing it. A successful credential check clears an old store warning even when
the mirror needs no copy. A temporary store failure keeps the warning. Invalid
stored credentials still require attention. Only verified sync clears a missed
copy warning.

### backup
```
restic -r <primaryRepo> backup --json [--dry-run] [--exclude-cloud-files] [--exclude-caches] [--exclude-larger-than <size>] [--exclude <pat>]... [--iexclude <pat>]... <source>...
```
`--dry-run` is passed only by `backup dry-run` (§backup dry-run below); a real backup never carries it.
`--exclude-cloud-files` is included when the set's `onlineOnlyFiles` is `"skip"` (the default; `docs/data-model.md` §v3 → v4), any effective source is under macOS's iCloud Drive (`~/Library/Mobile Documents`) or File Provider (`~/Library/CloudStorage`) roots — after resolving symlinks, and ignoring case on macOS — **and** the launched restic reports version 0.19.0 or newer (`restic version --json`, run immediately before the backup). It prevents restic from opening online-only placeholders and triggering large implicit downloads. The resulting snapshot intentionally contains only files resident on the Mac; the set editor warns about that completeness boundary. restic 0.17 does not know the flag and 0.18 accepts it only on Windows, so with an older or unreadable version the backup runs without it. The run log records a warning, and since #156 those files are still not downloaded: the backup's process is refused them (§Online-only files are refused at the kernel), so restic reports each as an unreadable file and the backup ends as a warning (exit 3). None of this happens on Linux: it has no online-only files, and restic there rejects `--exclude-cloud-files` as an unknown flag (restic registers it only on macOS and Windows). So a Linux backup never passes the flag, never asks for a version and logs no online-only note, even for a source such as `$HOME`, `/home` or `/` that is an ancestor of the two macOS roots (#186; before that fix such a set failed every backup with restic 0.19+). With `onlineOnlyFiles: "download"` the flag is never passed and no version is asked for. The run log notes that online-only files are downloaded, unless the primary repository is itself in cloud storage. In that case the backup runs under the refusal policy below, online-only files are reported unreadable instead of downloaded, and the run log says so.

Sources passed as **absolute paths**. NDJSON stream on stdout (`backup.ndjson`, `backup2.ndjson`):
```json
{"message_type":"status","percent_done":1,"total_files":3,"files_done":3,"total_bytes":65571,"bytes_done":65571}
{"message_type":"summary","files_new":3,"files_changed":0,"files_unmodified":0,"dirs_new":2,"dirs_changed":0,"dirs_unmodified":0,"data_blobs":3,"tree_blobs":3,"data_added":67860,"data_added_packed":67085,"total_files_processed":3,"total_bytes_processed":65571,"total_duration":0.751785042,"backup_start":"2026-07-26T16:57:04.634751-04:00","backup_end":"2026-07-26T16:57:05.386964-04:00","snapshot_id":"e9ffc5cb64395ad443fd14f432751a9823181224978d6b25bf2af1a99ad367fd"}
```
`status` also optionally carries `seconds_remaining`, `current_files: [String]`, `error_count` (not in the small fixture; treat all fields except `message_type` as optional). Other message types that may appear: `error` (`{"message_type":"error","error":{…},"during":"…","item":"…"}`) and `verbose_status` — ignore unknown types gracefully. `percent_done` is 0…1.

Each backup passes `BackupSet.effectiveBackupExcludes` as `--exclude`: `excludes` followed by `purgeExcludes`, deduplicated while preserving first-occurrence order. `purgeExcludes` is the separate history-affecting list: it excludes matching files from new snapshots and is reserved for the workflow that removes matching paths from existing snapshots; removing repository space still requires a later `prune`.

`--exclude-caches`, `--exclude-larger-than` and the `--iexclude` block come from the global exclusion list (`docs/data-model.md` §global-excludes.json) — a built-in catalogue adjusted per host in `global-excludes.json`, supplied by `BackupSet.globalBackupExcludes(applying:)`. `--exclude-caches` is dropped for a run when a source, or a directory above it, carries a `CACHEDIR.TAG`, which restic 0.18.1 treats as excluding the whole source (§global-excludes.json `excludeCaches`). A set with `"usesGlobalExcludes": false` gets none of them, and a set with `"onlineOnlyFiles": "download"` gets all of them except the catalogue's cloud-placeholder patterns (`*.icloud`) — it has asked for the real contents of its evicted files, and the stub is the only record they exist (`docs/data-model.md` §Cloud placeholders).

**`--iexclude`, not `--exclude`, for the catalogue.** It is a list of well-known names rather than something a person typed, so `Library/Caches` must also skip `library/caches` and `*.dmg` must also skip `Installer.DMG`. A pattern the set already names on `--exclude` is **kept** in the `--iexclude` block rather than dropped as a duplicate: the two flags are different rules, so a set naming the common lowercase `node_modules` does not cover `NODE_MODULES`, and dropping the catalogue entry would leave those directories backed up with global exclusions on. The cost is one redundant match in the argv. The `--exclude` block *is* deduplicated, because there this host's `extraPatterns` and the set's own list ride the same flag. Neither flag is version-gated: restic has carried `--exclude-caches` since 0.9 and `--iexclude`/`--exclude-larger-than` since 0.13, unlike `--exclude-cloud-files` above.

Note that an unanchored pattern matches any component of the **absolute** path, including directories above the source — `--exclude tmp` against a source under `/tmp/…` excludes the source itself. `docs/data-model.md` §Pattern shape covers what that rules out of the catalogue.

The global list reaches **`backup` only**; `rewrite --forget` (§rewrite) sees `purgeExcludes` and nothing else, so a pattern that arrives because a newer build shipped a better catalogue can keep files out of the next snapshot and can never delete anything already in a repository.

### backup dry-run
```
restic -r <primaryRepo> backup --json --dry-run [--exclude-cloud-files] [--exclude-caches] [--exclude-larger-than <size>] [--exclude <pat>]... [--iexclude <pat>]... <source>...
```
`restic-station-helper backup dry-run --set <uuid> [--json]` (#78) asks restic what a backup of the set would add right now, and writes nothing to the repository or to run history. (Helper start-up is shared with every command, so a first command on a host can still create `machine.json` or migrate `config.json`; the dry run itself adds nothing to that.) restic reads every source as it would for a real backup, reports the totals, and saves no snapshot. The argv comes from the same builder as §backup, for the set as this machine resolves it (machine overrides applied, a set switched off here refused), so the two cannot disagree about sources, exclusions or `--exclude-cloud-files`; the only argv difference is `--dry-run`, right after `--json`.

The helper takes the set lock, runs the secret pre-flight, refuses as a real backup would when the set uses an unusable global exclusion list, probes the primary (an online-only repository in a cloud-synced folder is refused before restic starts), and then runs that one command. Mirrors and retention are not involved.

**What it never does.** No snapshot, `copy`, `forget`, `prune`, `check`, `init`, purge, or `unlock`: exit 11 is reported as `repository_locked`, never unlocked and retried. No run record or run log, no `current-run`, no `lastBackupStart`, and the probe's result is not written to repo-status. Attention bookkeeping still runs, as for every command, because it describes the destination rather than this run: the secret pre-flight creates or updates `state/secret-attention-<destId>.json` when a password is missing or its store refuses to be read, and removes a stale one when every read succeeds, and a secret or online-only-repository refusal that arrives only at restic's launch, after the probe passed, is recorded the way every command records it (for an online-only repository, repo-status's `reachable: false` and attention).

**Online-only files are never downloaded by a dry run**, even for a set whose `onlineOnlyFiles` is `"download"`. Its process gets the refusal policy (§Online-only files are refused at the kernel), so those files read as unreadable, the result is a warning, and the report says the real backup can add more.

**Two checks that it really was a dry run.** The helper refuses to launch a command whose argv lacks `--dry-run` in that position. And restic ends a dry run with a `summary` line carrying `"dry_run": true` — every release from 0.17.0, the minimum `ResticDiscovery` accepts, through 0.19.1 (checked in restic's `internal/ui/backup/json.go`). The `snapshot_id` on that line names a snapshot that was never saved, and is never published. If the line is missing or does not say `dry_run`, no figures are reported: the command fails with `internal_error` and asks the caller to look at the repository's snapshots. restic has had `backup --dry-run` since 0.12, well below that minimum, so no version probe gates it.

Exit codes: 0 when restic finished (exit 3, some files unreadable, is still 0 with `"outcome": "warning"`), 2 when the set is busy, 3 when the primary is offline, 1 for everything else. `docs/cli-json.md` has the `--json` shape.

### copy (mirror primary → secondary)
```
restic -r <secondaryRepo> copy --from-repo <primaryRepo> [<snapshotID>...]
```
Direction: **`-r` is the DESTINATION, `--from-repo` is the SOURCE.** Env: destination password via `RESTIC_PASSWORD_COMMAND`, source via `RESTIC_FROM_PASSWORD_COMMAND`.

When the primary was purged in this run, scheduled mirroring can copy only snapshots from that purge's launch generation, using their resulting ids. This keeps later snapshots out of the copy. Otherwise the whole primary is in scope. In both cases the mirror's host filter and the snapshots it already holds determine which ids, if any, to supply (see §Copying after a purge).

`copy` has **no `--json`** in 0.18 — output is human text (`copy.txt`):
```
snapshot e9ffc5cb of [/Users/user/example/src] at 2026-07-26 16:57:04…
  copy started, this may take a while...
[0:00] 100.00%  2 / 2 packs copied
snapshot a231ccb7 saved
```
A fully-caught-up copy prints nothing (`copy-noop.txt` is empty) and exits 0. Parse nothing — record the raw log; success = exit 0. Count copied snapshots by counting `snapshot .* saved` lines if wanted for stats.

Before a bounded copy, Restic Station pins one executable, resolves every
terminal purge-output prefix against `snapshots --json`, and selects operands
from the resulting full snapshot ids. An absent or ambiguous resolution,
executable replacement, malformed reply, or failed query fails closed. Exit 0
then proves only that those exact operands arrived: another host can still add
a primary snapshot at any later instant, and the CLI exposes no transaction
that spans both repositories. A bounded copy therefore never advances the
mirror's `lastSyncedAt` and never runs retention on either the mirror or the
primary.

### snapshots
```
restic -r <repo> snapshots --json
```
Single JSON **array** (not NDJSON) — fixture `snapshots.json`. Key fields per element: `id`, `short_id`, `time`, `parent?`, `paths`, `hostname`, `username`, `program_version`, `summary{files_new,files_changed,data_added,total_bytes_processed,backup_start,backup_end,…}`. Copied, tagged and rewritten snapshots additionally carry `original` (see the next section for what it does and does not mean).

`snapshots --json` **leaves out a snapshot file it cannot read, prints one `Ignoring "<id>": …` line on stderr, and exits 0** (0.17.0 and 0.19.1, unless a good copy is still in the local cache). From 0.20.0 it exits 1 instead, and so does `forget --dry-run`, but older versions are supported, so the exit code is not enough. Before a listing decides whether something may be destroyed, compare its ids with the names in storage, which does not read the files:
```
restic -r <repo> list snapshots
```
One complete id per line, no JSON. Any difference between the two refuses.

`snapshots` also takes a default `--host` filter from `RESTIC_HOST`, which `list snapshots` ignores. A destination may set that variable, so reads that need every snapshot run without it. (An empty `--host` is no substitute: 0.17.0 then matches nothing.)

**`RESTIC_HOST` next to snapshot ids.** 0.20 refuses the combination (`explicit snapshot ids are given`, exit 1, nothing done) for `rewrite`, `find --snapshot`, `forget`, `copy`, `stats`, `tag` and `snapshots <id>`. 0.17 and 0.19 ignore the variable for those ids. `ls`, `restore`, `dump` and `diff` accept both in every version. So `ResticCommand` marks each command that picks its snapshots by id (`namesSnapshots`), and `ResticRunner` starts those without the variable, for a purge, its preview, a search inside one snapshot, a copy or deletion by id. The listing that a purge attributes snapshots from keeps the variable: a destination that sets it limits its purge to that machine's snapshots, as before.

### Matching a mirror's snapshots to its primary's
Restic Station prunes a mirror outside a backup run (`maintenance prune`) only when every primary snapshot has a counterpart on the mirror (#111). Checked against restic 0.19.1:

| Command | New id | `original` | `tree` | Everything else |
|---|---|---|---|---|
| `copy` of a snapshot without `original` | yes | the source's id | same | same, except `parent` is dropped |
| `copy` of a snapshot with `original` | yes | the source's **`original`**, not its id | same | same, except `parent` is dropped |
| `tag` | yes | kept if set, otherwise the old id | same | `tags` change |
| `rewrite --exclude … --forget` | yes | the id it replaced, even if `original` was set | changes when a file was excluded | same |

So `original` cannot be the test. A mirror that still holds the unpurged copy shares its `original` with the primary's rewritten snapshot while the contents differ, and a primary and mirror purged separately hold equal content under unrelated `original`s. (In that second case the next `copy` also adds a second snapshot with the same content to the mirror, because the `original`s differ. See §Copying after a purge.)

Two snapshots are counterparts when all of `tree`, `time` (restic's exact string), `hostname`, `username`, `uid`, `gid`, `paths`, `excludes` and `tags` are equal. Those are the fields restic's own `copy` compares, `paths` and `tags` in any order. `tree` is a SHA-256 over the whole snapshot's names, attributes and content chunks; `copy` moves chunks verbatim and writes the snapshot last, so an equal `tree` means the mirror received that content. The mirror may hold more: older snapshots, or both forms of a rewritten one.

The comparison also requires two different repository ids (`cat config`) and at least one primary snapshot, because without them it is true of any mirror.

### Copying after a purge
`copy` skips a snapshot only when the mirror holds one with equal content **and** the same origin: the source's `original` (or its id without one) must be the mirror snapshot's `original` or id. A purge rewrites the primary and the mirror separately, so the origins no longer match, and a plain `copy` adds every purged snapshot to the mirror again. `forget --keep-last N` counts both, so the mirror drops snapshots the primary keeps, until new backups have pushed the duplicates out of its newest N. Seen with 0.17.0, 0.19.1 and 0.20.0 (#238).

So before each copy, Restic Station reads both repositories and compares them by the content rule above:
```
restic -r <primaryRepo>   snapshots --json --no-lock
restic -r <secondaryRepo> snapshots --json --no-lock
```
| What the mirror holds | Command |
|---|---|
| Nothing that `copy` would duplicate | the copy as described in §copy |
| Something it would duplicate | `copy … <id>...` with only the requested snapshots the mirror lacks |
| The same, and it lacks nothing | `copy … <id>` with one snapshot restic will skip, because no id means all |
| Anything, but `RESTIC_HOST` excludes some of the requested ids | `copy … <id>...` without those |
| The mirror's `RESTIC_HOST` excludes every requested id, or every snapshot in a nonempty primary listing for a plain copy | the copy fails before launch with advice to check the variable. The mirror keeps its previous `lastSyncedAt` and skips retention |
| Something it would duplicate, it lacks nothing, and restic would skip none | no copy; the run is recorded as failed and the next backup, which is new to the mirror, copies normally |

- A copy that names ids runs without `RESTIC_HOST`, and Restic Station applies that filter to the ids itself, including the ids a purge of the primary bounded the copy to (#242). 0.20 refuses to combine the two (exit 1, nothing copied). Before 0.20 the filter does not limit the ids, but it hides other machines' snapshots on the mirror from `copy`, which then copies them again. The reads run without it too.
- If either answer fails, is cut short or cannot be parsed, the copy is recorded as failed without running, which also withholds that mirror's retention. Falling back to a plain copy could cause the loss this prevents.
- A plain `copy` lists both repositories itself, under locks that keep other machines from removing snapshots. A copy that named snapshots acted on an earlier reading, so both are read again after it:

  | Copy and second reading | Result |
  |---|---|
  | The mirror has every snapshot that any reading in this run showed on the primary | as after a plain copy |
  | It lacks one that an earlier reading in this run showed on the primary, or either repository cannot be read. This includes one that a later reading no longer shows, because before 0.20 `snapshots` leaves out an unreadable snapshot without an error | the copy is a warning; `lastSyncedAt` stays, and retention is withheld on that mirror and on the primary |
  | restic exited 0 but its output was cut short, so there is no second reading | the copy is a warning; the rest as in the row above |
  | It lacks only snapshots that reached the primary since the first reading | the copy is a success, and those are copied straight away, in up to three rounds per run, each with its own run record. If more keep arriving, or a later round fails: `lastSyncedAt` stays, and retention is withheld on that mirror and on the primary |
  | The first copy failed | as after any failed copy: that mirror's retention is withheld, the primary's is not |
- One copy names at most 8,000 ids. The rest follow with the next backups, and until then the same check withholds retention.
- `--no-lock`, because nothing is deleted on this evidence, and a stale lock is for the copy's own `unlock` and retry to clear.
- A snapshot removed from the primary after the reads is ignored by `copy` before 0.20 and fails it from 0.20.
- Nothing is removed from the mirror. Duplicates made by earlier versions are recognised by `copy` and age out as before.

### rewrite
```
restic -r <repo> rewrite [--forget] [--dry-run] [--exclude <pat>]... <snapshotID>...
```
`rewrite` has no JSON mode. Snapshot ids are required and are passed explicitly;
omitting them rewrites every snapshot in the repository. `--exclude` may be
repeated. `--dry-run` reports the snapshots that would be replaced without
changing the repository (`rewrite-dry-run.txt`); `--forget` replaces the old
snapshots and forgets them (`rewrite-forget.txt`). `--forget` does not reclaim
pack space — only a later repository-wide `prune` does. Exit 0 means the
requested rewrite completed (including a no-op); nonzero is a restic failure.
It runs without `RESTIC_HOST` (§snapshots).

**Summary lines.** `rewrite` ends with exactly one summary, and a parser must
keep the counted, no-op, and unrecognized cases distinct:

| Transcript | Fixture | Meaning |
|---|---|---|
| `modified N snapshots` | `rewrite-forget.txt` | `--forget` changed N snapshots |
| `would modify N snapshots` | `rewrite-dry-run.txt` | `--dry-run` would change N |
| `no snapshots were modified` | `rewrite-noop.txt` | `--forget` changed nothing |
| `no snapshots would be modified` | `rewrite-dry-run-noop.txt` | `--dry-run` would change nothing |
| *(none of the above)* | — | the transcript does not describe the outcome |

restic **never** prints `modified 0 snapshots`; the zero case has its own
wording. Re-running an already-applied `--forget` is therefore a *successful*
run whose summary shares no words with the counted form, and it is the
ordinary outcome of every purge rule after its first application. A parser
that recognizes only the counted form reads that success as an unreadable
transcript. The no-op transcripts still print the `snapshot <id> of [...]`
headers for the snapshots restic examined, with no `saved new snapshot` line,
and **the header order is not stable between runs** — never assert on it.

An unrecognized summary must fail closed: absence of a summary is not
evidence that nothing happened.

### prune
```
restic -r <repo> prune [--dry-run]
```
Standalone repository-wide space reclamation. `--dry-run` reports the work
without changing the repository. Exit 0 means prune completed; nonzero is a
restic failure. Purge previews and purge applies never add `prune` implicitly.
Restic Station exposes it as `maintenance prune --set <uuid> [--dest <uuid>]
[--expected-destination-stdin] [--dry-run] [--json]`; omitting `--dest`
selects the primary. A confirmed app invocation writes its helper-issued
binding to stdin and passes only `--expected-destination-stdin`, so the
capability never appears in argv. The helper refuses a configuration or
stored-secret environment change that would redirect the destructive command.
`--dry-run` issues a new binding and cannot be combined with the selector.
Omitting the selector on a real prune remains the documented unbound
direct-operator path. The retired value-bearing selector is rejected with
exit 64; see `cli-json.md` §Confirmation capabilities for the bounded
43-character input and terminal flow.
It may run with
no retention policy, but refuses a mirror that is not shown to be caught up.
For a mirror, both the dry run and the real run first read, under the set lock
and with the same pinned executable, `cat config`, `list snapshots` and
`snapshots --json` from the primary and then from the mirror, and apply the
rule in §Matching a mirror's snapshots to its primary's. So reclaiming a mirror
needs the **primary's** password and environment and a reachable primary. With
remote maintenance enabled these reads still run on this machine, over the
destination's own URL; only the prune runs on the remote host, after a check
that the repository there has the same id and the same snapshots
(§Remote maintenance).

### ls (lazy directory browsing)
```
restic -r <repo> ls --json <snapshotID> <dir>
```
NDJSON (`ls-src.ndjson`): first line `"message_type":"snapshot"` (full snapshot struct + `struct_type":"snapshot"`), then one `"message_type":"node"` line per entry:
```json
{"name":"binary.dat","type":"file","path":"/src/binary.dat","uid":501,"gid":0,"size":65536,"mode":420,"permissions":"-rw-r--r--","mtime":"2026-07-26T16:57:01.494355014-04:00","…":"…","message_type":"node","struct_type":"node"}
```
`type` is `"file"` | `"dir"` (symlinks: `"symlink"`). `size` absent for dirs. **Critical path semantics (verified):**
- The `<dir>` argument is an **in-snapshot path** — the paths restic prints (e.g. `/src/subdir`), NOT the original filesystem path. When a backup is invoked with absolute source paths (our case), in-snapshot paths mirror the absolute filesystem paths, but code must always navigate using `path` values returned by `ls`, never reconstruct them.
- Without `--recursive`, listing `<dir>` returns the dir's node itself plus its immediate children — exactly right for expand-on-click tree browsing. Start at `/`.
- Omitting `<dir>` entirely lists the whole snapshot **recursively** — never do this on big snapshots.
- A `<dir>` that matches nothing returns only the snapshot header line (`ls-subdir.ndjson` variant) — treat as empty, not error.

### find
```
restic -r <repo> find --json <pattern>
```
Single JSON array, one element **per snapshot with hits** (`find.json`): `{"matches":[{ "path":"/src/subdir/file2.txt","type":"file","size":23,"mtime":"…",…}],"hits":1,"snapshot":"<full id>"}`. Pattern is a shell glob matched against path components (`file2*` matches). Add `--snapshot <id>` to restrict; default searches all snapshots — UI should default to latest snapshot to keep it fast, with "search all snapshots" as an option.

### stats
```
restic -r <repo> stats --json --mode raw-data     # actual repo disk usage
restic -r <repo> stats --json                     # default mode: restore-size
```
Fixtures `stats-raw.json`: `{"total_size":67719,"total_uncompressed_size":69990,"compression_ratio":1.03…,"total_blob_count":9,"snapshots_count":2}`; `stats-restore.json`: `{"total_size":131147,"total_file_count":10,"snapshots_count":2}`. Show raw-data as "repository size on disk", restore-size as "logical data protected".

### forget / prune (DANGER: removes snapshots)
```
restic -r <repo> forget --json [--keep-last N] [--keep-hourly N] [--keep-daily N] [--keep-weekly N] [--keep-monthly N] [--keep-yearly N] [--prune] [--dry-run]
```
JSON output (`forget.json`, captured with `--dry-run`): array of group objects `{"tags":…,"host":…,"paths":…,"keep":[snapshot…],"remove":[snapshot…]|null,"reasons":[…]}`. With `--prune`, prune progress follows as **text** after the JSON — read the first line as JSON, treat the rest as log. Engine rules:
- Refuse to run with an empty policy (no --keep flags would delete NOTHING in restic ≥0.17 by default, but guard anyway).
- Always run with the exact per-set `RetentionPolicy`, mapped flag-per-field, skipping nil fields.
- **The policy covers the whole repository.** No `--host`, `--path` or `--tag` is passed, so in a repository shared by several machines or backup sets it also removes their snapshots: restic applies it to each host-and-paths group separately, and where policies differ a snapshot survives only if every one of them keeps it. This is accepted behavior; the set editor warns about it (`docs/ui-spec.md` §Backup Sets).
- Apply the same policy to secondaries after a successful copy (copy never propagates deletions; without this, mirrors grow forever).
- UI "preview" uses `--dry-run` and renders keep/remove lists. So does the helper's `retention preview` (#80): `restic -r <repo> forget --json <policy> --dry-run`, the configured policy only, never `--prune` (checked again before launch), under the set lock and after the secret pre-flight and reachability probe, recording nothing. A set with no keep rule is refused before restic runs. `snapshots list` (#80) is `restic -r <repo> snapshots --json` after the same pre-flights, without the set lock. Neither runs `unlock` on exit 11. `docs/cli-json.md` has both shapes. `retention plan` (#82) runs the same dry run with `--no-cache` on every destination and then checks that it covers the whole repository (§forget by id).

#### forget by id
```
restic -r <repo> forget --json --prune <full id> [<full id>...]
```
The only deletion manual retention may run (#82). It names the snapshots a person reviewed, so a snapshot added after the review cannot be deleted by it: the policy form decides again when it runs, and removes one more snapshot for every one that has arrived. Verified against 0.19.1 and 0.20.0 unless a version is named:

- **An id switches the policy off.** `forget --keep-last 3 <ids>` ignores `--keep-last` and removes every id it was given. Never combine the two, and never pass an id that should stay.
- Always complete 64-character ids. A short one is a selector to restic, not an identity.
- An id that is not in the repository: 0.19 says `Ignoring` on stderr, removes the others and exits 0 (exit 0 also when *all* are missing, and then it does not prune). 0.20 exits 1 and removes nothing.
- `RESTIC_HOST` in the environment: 0.19 ignores it; 0.20 refuses to combine it with ids (exit 1, nothing removed). So this form always runs without it.
- **The exit code does not say what was deleted.** Exit 3 here means "one or more snapshots could not be removed"; the others are gone and nothing was pruned. It is not the incomplete read that exit 3 means for `backup`. Exit 1 can mean every id is gone and only the prune failed. List the snapshots afterwards to find out.
- 0.19 prints no JSON for this form, 0.20 prints prune's summary. Neither names the removed snapshots, so the output is only logged.
- Exit 11: restic takes its exclusive lock before it removes anything, so a refused lock means nothing changed.
- At most 8,000 ids in one command, about 520 KB. macOS allows 1 MB for arguments and environment together. Removals are not split over several commands, because each one would add a point where a crash leaves half the work done.

**Which snapshots a dry run saw.** 0.19 leaves a snapshot it cannot read out of `forget --dry-run` and `snapshots`, says so only on stderr, and exits 0. 0.20 fails. An empty repository, or a `RESTIC_HOST` that matches nothing, prints nothing and exits 0. So a dry run is a plan only if its keep and remove ids together are exactly `list snapshots`. It must also run with `--no-cache`: both versions otherwise read a snapshot file they have seen before from the local cache, and do not notice that the copy in the repository has been damaged since. Forgetting the good snapshots around a damaged one would leave only the damaged one.

**Equal times.** Two snapshots with the same `time` are ordered differently from one dry run to the next, so a policy that keeps one of the two may name either. A mirror got such pairs after a purge before #238. Comparing two dry runs therefore compares how many are removed at each time, not which. For the same reason a policy can keep one of the pair on the primary and the other on a mirror. The mirror is then behind the primary until the next copy, and retention by hand leaves it out until that has run.

**`list snapshots` and locks.** It answers while a backup is running. After a restic was killed during `forget` its exclusive lock stays behind and the command exits 11; `list snapshots --no-lock` still answers. That variant is only used to report what a finished command did.

### check (integrity)
```
restic -r <repo> check                              # structure + metadata
restic -r <repo> check --read-data-subset=<n>/<t>   # + read & verify slice n of t data packs
```
No JSON. Success: exit 0, output ends `no errors were found` (`check.txt`, `check-subset.txt`). Failure: nonzero exit; record full output. When it found damage or could not read a part of the repository, exit 1 and the last line of stderr is `Fatal: repository contains errors`, after details that can be long (`err-check-damaged.txt`, `err-check-missing.txt`). Slice rotation: persist cursor `n` per set (`schedule-state.json`), increment modulo `t` each scheduled check → deterministic full-data coverage every `t` checks. Note `check` takes an **exclusive** repo lock — never schedule concurrently with backup (per-set lock covers this).

### restore
```
restic -r <repo> restore --json "<snapshotID>:<in-snapshot-subpath>" --target <dir> [--include <pat>]... [--overwrite always|if-changed|if-newer|never] [--dry-run]
```
The `:<subpath>` is optional (whole snapshot) and is an **in-snapshot path** (same rule as `ls` — verified: using the filesystem path fails with `path <x>: not found` unless they coincide). NDJSON: `status` lines then summary (`restore.ndjson`): `{"message_type":"summary","total_files":4,"files_restored":4,"total_bytes":65576,"bytes_restored":65576}`. May emit per-file `error` messages; collect them → `.warning` status. Default `--overwrite` is `always`.

### mount (optional feature)
```
restic -r <repo> mount <emptyDir>
```
Requires macFUSE (`/Library/Filesystems/macfuse.fs` exists). Blocks while mounted; run as a managed child process. Unmount: send SIGINT; if the process doesn't exit in 5 s, run `/usr/sbin/diskutil unmount force <dir>` then SIGKILL. Mountpoint: `~/Library/Application Support/ResticStation/mounts/<destId>/`.

### version / cat config (probes)
```
restic version --json          → {"message_type":"version","version":"0.18.1","go_version":"go1.25.1","go_os":"darwin","go_arch":"arm64"}
restic -r <repo> cat config    → {"version":2,"id":"4c743a24…","chunker_polynomial":"3ec7451ee4546b"}
```
`cat config` (fixture `cat-config.json`) is the cheap remote-reachability probe (10 s timeout). `version --json` (fixture `version.json`) validates a discovered binary; require ≥ 0.17 (first version with the current exit-code contract), warn if < 0.18.

## S3-compatible destinations (first-class)

Repo URL forms:
- AWS: `s3:s3.amazonaws.com/<bucket>[/<prefix>]` or `s3:https://s3.<region>.amazonaws.com/<bucket>/<prefix>`
- Any S3-compatible endpoint (Cloudflare R2, MinIO, Backblaze S3 API…): `s3:https://<endpoint-host>/<bucket>[/<prefix>]` — e.g. `s3:https://<accountid>.r2.cloudflarestorage.com/<bucket>/<prefix>`
- Required env: `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` (secret → keychain env blob). Optional non-secret: `AWS_DEFAULT_REGION` (R2: `auto`).

Local-path destinations include external volumes (`/Volumes/...`) and cloud-sync-mounted folders (iCloud Drive under `~/Library/Mobile Documents/...`, plus OneDrive, SharePoint and other File Provider services under `~/Library/CloudStorage/...`). Cloud storage may evict repo pack files to dataless placeholders. Restic Station checks cloud-backed local repositories (detected the same way as sources) in the local reachability probe — which every probe-first command runs, so the refusal is published as `cloud_repository_not_hydrated` and badges **Error** — and again before every restic invocation — including the source repository of a `copy`, and the app's own `mount`, which does not go through the runner — and refuses to run when any entry is dataless, avoiding an implicit multi-gigabyte hydration. Both checks are scans taken before launch. The guarantee about the running process is the kernel policy below, which covers a file macOS evicts after the scan, including during a long `check`, `prune` or `copy`. It does not cover the app's `mount`, which is launched outside the runner, so a file evicted while a mount is browsed is still downloaded when it is read.

**Online-only files are refused at the kernel (#156).** On macOS every restic process the runner launches is spawned with `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES` set to `OFF` for its whole life (`setiopolicy_np(3)`). Reading a dataless file then fails instead of downloading it. The one exception is the backup of a set whose `onlineOnlyFiles` is `"download"` and whose primary repository is not itself in cloud storage, which is spawned with `ON`. The policy covers the repository's reads too, so a download set backing up into cloud storage stays under `OFF`: repository safety wins over source completeness. macOS has no spawn attribute for this policy, and a thread-scope policy is not inherited. So `OwnedProcess` sets the helper's *process* policy around the single `posix_spawn` call, while holding the lock every spawn takes, and puts back the value it found. Another helper thread reading an online-only file in that window is refused, the fail-safe direction. A policy that cannot be set refuses the launch. The app runs `ResticRunner` in process too, so its own `Foundation.Process` launches (`mount`, `diskutil`, `launchctl`, the helper) go through `SpawnSerialization.run`, which takes the same lock. None of them can inherit a value meant for one restic child.

What a refused read looks like:
- in a backup source, an unreadable-file warning (exit 3), which is what `"skip"` means;
- in a repository during `check`, `prune`, `copy` or `restore`, a restic failure (`restic_failed`), never a download. The read failure feeds no destructive decision of Restic Station's own, and `prune` and `forget` handle their own read failures inside restic.

Non-restic children (`ssh` for remote maintenance, `security`) inherit the helper's policy unchanged. Linux has no dataless files, and the policy is a no-op there. The destination editor surfaces the same warning and directs the user to make the repository available offline first.
