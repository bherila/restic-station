# UI specification

**This document is macOS-app-only.** Everything below describes `Restic Station.app` — the SwiftUI menu bar app and management window. There is no GUI on Linux; `restic-station-helper`'s CLI is the entire Linux user interface (`docs/linux.md`). Nothing in this file applies to Linux, and nothing on Linux is expected to match anything described here.

This spec fixes **information architecture, controls, states, and copy**. Visual layout, spacing, and composition are left to the implementing agent's judgment — build idiomatic macOS SwiftUI (forms, tables, inspectors, sheets) that would feel at home next to System Settings. Use SF Symbols throughout. Support light + dark mode (automatic — no custom colors that break either).

## Shell

- `NavigationSplitView`. Sidebar sections: **Backup Sets**, **Runs**, **Restore**, **Maintenance**, **Settings** (Settings also reachable via the standard ⌘, Settings scene).
- Window title "Restic Station". Min size ~ 900×560.
- `AppModel` (ObservableObject, injected via environment) owns: `AppConfig` (via ConfigStore), live state (via StateWatcher), and helper invocation. All mutations go config-edit → save → (if schedule-relevant) kickstart tick.
- If `config.json` changes while the app is open, retain the current in-memory config and show a global "Settings changed on disk" banner with **Reload Settings**. Saving an editor whose edit-start fingerprint no longer matches is refused; explicit reload adopts the latest valid file but does not bless already-open stale drafts.
- If `config.json` **cannot be read** — at launch or on a reload — the banner instead names the problem (`ConfigFileProblem`): a config written by a newer Restic Station ("Backup sets need a newer Restic Station", with **Check for Updates…**), or an unreadable file. When a reload failed after a good load, the banner says the list shows the last settings that could be read and that editing is disabled. The problem also raises app health to at least warning, and shows as a line at the top of the menu bar extra in place of "No backup sets yet" (#162).
- If `config.json` is at an **older schema**, the app does not migrate it on its own (#161): the banner reads "config.json uses schema vN; this version of Restic Station writes vM. Settings are read-only until you upgrade the file." with **Upgrade…**, which confirms ("Every machine that shares this config, including Linux hosts, must run a Restic Station that reads vM, or backups stop there. The background helper on this Mac may upgrade it on its next run even if you don't."). Saving is refused until then.
- After **any** process on this Mac upgraded the file, a separate banner states the fleet warning, when and by which process, with **They're Upgraded** to acknowledge it; until then app health is at least warning and the menu bar extra shows "Upgrade every machine sharing config.json (now schema vM)".
- If `schedule-state.json` exists but fails its schema, checksum, monotonic migration marker, or safe-file checks, show a global red **Schedule state needs recovery** banner. Its help text names the unchanged canonical path and exact-byte recovery copy. Every **Back Up Now** control (menu bar, Runs toolbar, Backup Sets context menu, and Restore suggestion) shows the same unavailability reason and stays disabled until explicit repair; the model action itself enforces the same guard.

## Menu bar (`MenuBarExtra`, style `.menu`, `isInserted:` bound to `showMenuBarIcon`)

Icon (template, SF Symbols):
- Critical: `externaldrive.badge.xmark` (an unresolved destructive-operation audit failure or schedule-state integrity failure; outranks running and warning)
- Idle/healthy: `externaldrive.badge.checkmark`
- Running: `externaldrive.badge.timemachine` (any run in flight)
- Warning: `externaldrive.badge.exclamationmark` (last run of any set failed, OR any destination stale, OR a first backup is overdue, OR FDA/agent problem)

Menu content (top to bottom):
1. If schedule state needs recovery, a disabled `"Schedule state needs recovery"` line whose help text contains the preserved paths, then a divider.
2. One line per set (disabled item): `"<SetName> — <relative last backup> <✓|⚠|✕>"`, e.g. "Projects — 2 hours ago ✓". Never run: "Projects — never backed up". A set whose **primary** destination's secrets cannot be produced (#95) shows the reason instead: "Projects — skipped: password not stored ⚠" or "… skipped: secrets unreadable ⚠". A **secondary** with that problem does not stop the backup, so the usual line gets " · mirror password not stored ⚠" (or "… secrets unreadable") appended. A local cloud repository with online-only files (#180) does the same, from its repo status rather than a secret record: "… failing: repository not downloaded ⚠" for the primary (not "skipped": each attempt fails and keeps its stamp, #170), " · mirror not downloaded ⚠" for a secondary. It clears when a later probe finds every file local. The failed run it causes still names the download needed in its summary (#171).
3. If a run is in flight: `"Backing up <SetName>… 42%"` (disabled, updates on menu reopen — NSMenu items don't live-update reliably while open; accepted).
4. Divider. `Back Up Now ▸` submenu with one item per set (disabled while that set is running/busy or schedule state needs recovery).
5. Divider. `Open Restic Station` (activates app, opens main window), `Check for Updates…` (Sparkle; disabled while a check or install is in flight — `docs/release.md` §Updates), `Quit Restic Station`.

Quitting the app does NOT stop scheduled backups (they're launchd's job) — the Quit item's tooltip/help says so.

## Backup Sets

**List** (sidebar selection → content): table/list of sets: name, source count, primary destination label + kind icon, schedule summary ("Daily 02:30"), last run status badge, next due time (via ScheduleMath, display only). Toolbar: add set, delete set (confirmation: "Deletes the backup set configuration. Repositories and snapshots are NOT touched."). Empty state: short explainer + "Create your first backup set" — only when `config.json` was actually read. If it could not be read, the list shows that problem instead (title, explanation, the path to `config.json`, and **Check for Updates…** for a newer schema), with no create action; **Add Backup Set** is disabled until the file loads, because every write is refused.

**Schedules** in the toolbar switches between the table and a schedule review.
The list and menu flag missing registration, a missing or unverified loaded
job, and overdue backups. The list warning offers **Manage Schedules**.
The review shows the last agent check, **Check Now**, the same agent controls
as Permissions, and each set’s effective schedule, last backup, next due time,
**Back Up Now** and **Edit Backup Set**. Machine-disabled sets offer editing
only. See [Schedule diagnostics](scheduling.md#schedule-diagnostics-on-macos).
The menu icon warns when otherwise idle and preserves critical and running states.

Double-clicking a recorded status in the **Last backup** cell opens that exact backup run in **Runs**, with its warning/error reason and full log. The set context menu and status accessibility action also offer **Open Run Details**. Double-clicking other cells still opens the set editor. Running and never-run statuses have no completed-run shortcut.

The toolbar's **Effective Plan** sheet lists the union of machine IDs referenced anywhere in `config.json`, plus this host's `machineId`. Picking a machine previews every effective source, schedule, repository URL, enabled destination, and exclusion reason. This is a preview of the shared configuration only; it never changes the host-local `machine.json`.

**Set editor** (form):
- Name.
- **Sources**: list of absolute paths; add via `NSOpenPanel` (directories + files, multi-select), remove; warn inline (yellow) on nested/duplicate paths. A source under `~/Library/Mobile Documents` or `~/Library/CloudStorage` (symlinks resolved) is marked "Cloud-synced folder — follows the set's Online-only Files setting." (also in the machine-override sources editor).
- **Online-only files** (shown only while a source — shared or in any machine override — reaches cloud storage, including a source such as the home directory that contains a cloud folder): segmented picker *Skip* / *Download* bound to `onlineOnlyFiles`; the footer explains the selection — *Skip*: left out of snapshots instead of downloaded (restic 0.19 or newer), keep the folder available offline if every file must be backed up; *Download*: the provider downloads each online-only file first, snapshots are complete at the cost of the download and disk space — unless the primary repository is itself in cloud storage, in which case nothing is downloaded (`docs/restic-cli.md`, #156).
- **Excludes**: "Apply global exclusions" toggle (`BackupSet.usesGlobalExcludes`, on by default — Settings → Exclusions is where the list itself lives), then an editable string list; caption linking restic exclude-pattern syntax (`https://restic.readthedocs.io/en/stable/040_backup.html#excluding-files`). Empty state with the toggle on: "Everything under the sources is backed up, apart from the global exclusions."; with it off: "Everything under the sources is backed up." Footer adds "This set also skips the global exclusions from Settings → Exclusions." or, when opted out, "This set ignores the global exclusions from Settings → Exclusions, including CACHEDIR.TAG directories. Only this set's own patterns are skipped — the ones above, plus anything listed under Purge."
- **Purge Excludes**: separate editable string list using the same restic exclude-pattern syntax. Empty state: "Nothing is marked for removal from existing snapshots." Footer: "Purge excludes are reserved to remove matching files from existing snapshots. They are also excluded from new backups. Space is not reclaimed until a prune runs." A blank pattern surfaces inline: "Remove the blank pattern — every entry here must be a real path or glob."
- **Schedule**: picker for kind (Every N minutes / Hourly / Daily / Weekly) with contextual fields (N stepper ≥5; minute; hour+minute; weekday+hour+minute).
- **Machine overrides**: choose any known machine profile or add a valid machine ID, then inherit/enable/disable the set and optionally replace its complete sources list or schedule. Replacement arrays are labeled as replace-not-merge. Removing an override restores inheritance.
- **Staleness warning**: stepper, days, default 14.
- **Retention** (optional section, off = never forget): steppers/optional fields for keep-last/hourly/daily/weekly/monthly/yearly; default suggestion when enabling: 7 daily / 4 weekly / 12 monthly / 2 yearly. Footnote: "Applied to the primary after each backup, and mirrored to each secondary after it syncs." While retention is on with at least one rule, an inline warning says: "These rules apply to the whole repository. If other machines or backup sets use the same repository, their old snapshots are deleted too, even if they are set to keep more." It is always shown, because the editor cannot tell who else uses a repository without querying it.
- **Integrity checks** (optional): toggle + slice count (default 20). Footnote: "Weekly `restic check`; over 20 weeks the entire repository's data is read and verified."
- **Destinations**: table (label, repo, kind badge, PRIMARY tag, status dot reachable/offline/stale + "last synced N days ago"; a destination whose secrets the engine cannot produce shows a red "Password not stored" or "Secrets unreadable" ahead of any reachability state, and a local cloud repository with online-only files a red "Not downloaded" (#180), with the repair as help text, which says whether the set's backups are skipped (primary; for "Not downloaded", that they fail) or only copies to that mirror fail (secondary) — #95). Exactly-one-primary enforced by radio-style selection; changing primary shows an explanatory confirmation (new primary must already contain the data or the next backup re-uploads everything).
  - **Destination editor** (sheet): label; kind picker driving the form:
    - **Machine overrides**: inherit/enable/disable this destination and optionally replace its complete repository URL or non-secret environment dictionary. Secret environment values and passwords stay in the local secret store and are never copied into shared config.
    - *Local folder*: path picker; inline warning if under `~/Library/Mobile Documents` or `~/Library/CloudStorage` ("Cloud storage may evict repository files to online-only placeholders. Restic Station will not use the repository while any file is online-only, rather than download it unexpectedly — keep this folder available offline in the cloud provider (for example “Always Keep on This Device” or “Keep Downloaded”). Sync folders replicate deletions — treat this as a convenience copy, not your only backup."); note when under `/Volumes` ("Removable volume — will be skipped when not mounted" — for secondaries this is normal).
    - *S3-compatible*: endpoint URL (placeholder `https://<accountid>.r2.cloudflarestorage.com` / empty = AWS), bucket, path prefix, region (optional, "auto" hint for R2), Access Key ID (→ keychain env blob), Secret Access Key (SecureField → keychain env blob). The form assembles `repoURL = s3:<endpoint>/<bucket>/<prefix>`; show the assembled URL read-only.
    - *SFTP / REST / Other*: raw repo URL field + free-form non-secret env key/value table + secret env key/value table (values in SecureFields → keychain blob). Caption: "Anything restic accepts after `-r`." SFTP additionally offers remote maintenance settings and a *Test remote maintenance* action; remote prune is opt-in and uses SSH stdin for the password.
    - Repository password: SecureField + "generate" button (32 random chars) + **prominent copy**: "Store this password somewhere safe outside this Mac. Without it the backup is unreadable. Restic Station keeps it in your login keychain only."
    - Buttons: *Test connection* (probe-repo via helper; spinner → reachable/version or error), *Initialize repository* (primary: plain init; secondary: init --from-repo primary --copy-chunker-params via helper `init-secondary`, progress sheet). If probe says "repo does not exist" (exit 10), surface Initialize prominently.
  - Adding a secondary when it's not initialized → offer initialization; a secondary that was never initialized shows an error badge.

## Runs

- **List**: newest-first, grouped by `groupId` (a scheduled run shows backup + its copies/prunes nested). Columns: time, set, kind icon, destination, status badge, duration, data added. Filter bar: set, kind, status. A `running` run shows a progress bar fed by `current-run-<setId>.json`.
- **Detail**: metadata header (status, trigger, snapshot id monospaced+copyable, files new/changed/unmodified, data added (packed), total processed, duration); scrolling selectable monospaced native text view with noncontiguous layout for long logs — tail -f while running (re-read on StateWatcher events). Displayed text retains the existing one-million-character cap; truncated output is marked and the complete file remains available through Finder. "Reveal log in Finder" button.
- Toolbar: **Back Up Now** (per-set picker or context), disabled with explanation while that set is busy.

## Restore

Flow: pick destination (any repo, incl. secondaries — grouped picker "Set ▸ Destination") → snapshot list (`snapshots --json`, newest first: time, short id, paths summary, data added; copied snapshots show "mirrored" badge via `original`) → **browser**: lazy expandable tree starting at `/` via `ls --json` (folder icons, name, size, mtime; expand loads children on demand); multi-select; breadcrumb path.
- **Search** field above the browser: runs `find --json` (default: within the selected snapshot; toggle "search all snapshots"); results list (path, size, snapshot) → select for restore.
- **Restore action** (sheet):
  - Target: "Original location" or "Choose folder…" (NSOpenPanel).
  - Overwrite mode picker mapping to `--overwrite`: Always / Only if changed / Only if newer / Never overwrite. Default **Always**.
  - If target = original location: warning banner "Files at the original location will be overwritten." + inline suggestion with button: "Consider backing up first — Back Up Now". Restoring to a chosen empty folder shows no warning.
  - Runs helper `restore`; progress from status NDJSON; completion shows files/bytes restored + "Reveal in Finder".
- **Mount** section: if macFUSE present (`/Library/Filesystems/macfuse.fs`): "Mount snapshot browser" button → `restic mount` child process, path shown + "Show in Finder" + "Unmount". If absent: disabled card: "Mounting requires macFUSE (macfuse.github.io). You can browse and restore without it." Mount is per-destination, one at a time.

## Maintenance

Per set (picker or sections):
- **Repository size cards** per destination: raw-data total_size ("on disk"), restore-size ("protected data"), snapshot count; Refresh button (stats are cached in-memory per app session, cheap staleness).
- **Retention and space**: shows the set's policy (edit jumps to set editor); **Preview cleanup** (forget --dry-run → keep/remove table); **Apply retention now** is **disabled in this build** (containment for #82 — see below); its affordance is greyed with the posture explanation both as tooltip and as a visible caption in the section. When re-enabled it presents a confirmation listing counts from a dry-run first ("This will permanently delete N snapshots from <dest>."; then helper `run-set --kind prune`). **Reclaim space** first runs an unrecorded read-only `maintenance prune --dry-run` and then, in the same destructive-confirmation flow, runs `maintenance prune`; it never changes retention and is available even when the set has no `RetentionPolicy`. A destination under `~/Library/Mobile Documents` repeats the iCloud warning: fully materialize every pack locally before pruning, because prune downloads and re-uploads rewritten packs. When `purgeExcludes` are pending, an orange purge-plan warning names the pending destinations and explains that rewrite removes historical file data but reclaiming pack space is a separate step.

> **Manual retention apply is contained.** `ManualRetentionApplyAvailability.isEnabled` is `false`, and the helper refuses `run-set --kind prune` before it builds a context — no config load, no restic hashing, no secret read, no lock, no run record, no subprocess. Core's `BackupEngine.runPrune` refuses independently for direct callers. The reason: the manual path forwards no exact keep/remove plan to the helper (#82), so it can apply a policy to repository state the operator never reviewed. (Its other defect, judging a mirror by recorded times, is fixed: #111.) Retention inside `runSet` does not have that defect — it prunes a mirror only when *this run's* copy to it succeeded, and it orders secondaries before the primary — and stays enabled for every backup run, scheduled tick and hand-started Back Up Now alike (`runSet` applies retention regardless of trigger). **Preview cleanup remains available; it is read-only.** For a set whose backups succeed, the cost is timing, not capability: a behind mirror is refused by the manual path's own mirror check, and a caught-up one is cleaned after the next successful backup run's copy to it — scheduled, or Back Up Now. The genuine exception: retention only follows a *successful* backup, so a set whose backups fail (canonically, a full destination volume) receives no retention at all and there is no in-product way to free that space by dropping snapshots — recovery is a by-hand `restic forget --prune` carrying the set's configured `--keep-*` flags (dry-run first), deliberately, since a break-glass flag would bypass the containment. **Reclaim space** stays enabled: it removes only unreferenced packs, a different risk class from `forget`. For a mirror, its preview and its confirmed run each compare live listings of the mirror and the primary, so reclaiming a mirror needs the primary connected and its password stored, and with remote maintenance the SSH path must reach the same repository, with the same snapshots, as the destination's address; the refusal shown is the helper's message, which names whichever repository needs attention (`cli-json.md` §Confirmation capabilities). Re-enabling manual retention is #82's acceptance criterion.

- **Integrity**: last check result + date per destination; **Check now** (structure-only toggle vs with-data-slice); shows slice cursor progress "verified slices 7/20".
- **Staleness**: per-destination "last synced" with stale highlighting.
- **Unlock**: small footer utility "Repository reports locked? Remove stale locks" → helper runs `restic unlock` (safe: only removes locks of dead processes).

## Settings

- **General**: show menu-bar icon toggle; launch at login note (the *agent* runs regardless; this is only about the app UI); **Updates** section with "Check for updates automatically" (Sparkle's daily background check) and `Check for Updates…`. An update that changes the shared config schema asks first (`docs/release.md` §Updates).
- **restic binary**: discovered path + version chip; "Locate manually…" file picker; states: OK (green, "restic 0.18.1"), too old (yellow, "0.16 found — 0.17+ required"), missing (red, "Install with `brew install restic`").
- **Exclusions**: the global exclusion list this machine applies to every backup set that has not opted out (`docs/data-model.md` §global-excludes.json). Master toggle "Apply the global exclusion list"; "Skip directories tagged CACHEDIR.TAG"; "Skip files larger than" (a checkbox plus a size field, off by default, seeded at `10G`, showing "Not saved: use a number followed by k, m, g or t — for example 500m or 10G." while the typed value is incomplete); one toggle per built-in group with its title, one-sentence summary and the pattern count that applies on this platform; an editable string list of this machine's own extra patterns (caption linking the same restic exclude-pattern syntax the set editor does); and a footer showing the `global-excludes.json` path, the resolved pattern count, and "Restore Built-in Defaults". Footers: "These patterns are skipped by every backup set unless the set turns off “Apply global exclusions”. They only affect new snapshots — nothing already backed up is removed."; "CACHEDIR.TAG is a marker some tools (Cargo, Go) write into their own cache directories to say “do not back this up”."; "A size cap is off by default. Every other rule here names a folder of things that come back on their own; a size cap can skip one irreplaceable file — a video, a disk image — with nothing to point at afterwards."; "Turning a group off backs its paths up again from the next run. A newer version of Restic Station can add a group, and it applies unless you turn it off here."; "This file is not shared between machines and is never included in an exported configuration — a cache path belongs to a machine, not to a fleet." An unusable `global-excludes.json` shows a red banner above everything else, with: "Backups refuse to run until this is fixed, rather than falling back to the built-in defaults: the defaults may skip more than you had configured, which would quietly stop backing up directories you had kept. Restoring, unlocking and checking a repository are unaffected — this list only ever applies to a backup."
- **Permissions & background**:
  - FDA card: two badges — App: granted/denied; Background agent: granted/denied/unknown (from `fda-check.json`; "Re-check" button kickstarts the helper). "Open Full Disk Access settings" button (deep link). Show helper instructions whenever access is unverified (add helper binary manually — path shown, copyable).
  - Background agent card: offer Enable Background Agent, Use Calendar Schedule (legacy registration), Repair Schedule or Remove, plus Login Items guidance. Show the loaded calendar separately from helper access. Removal must not interrupt scheduled work.

## Onboarding (first launch, no config)

Sheet/wizard, 4 steps, skippable except where noted: 1) Welcome + restic discovery (blocks if restic missing — install instructions); 2) Enable background agent (calendar install or migration, Login Items guidance and status check); 3) Grant Full Disk Access (both probes, helper path with Copy and Show Helper in Finder, Re-check); 4) "Create your first backup set" → opens set editor. Re-runnable from Settings → "Setup assistant…".

## Copy/tone rules

Plain, specific, no jargon-for-jargon's-sake; restic terms (snapshot, repository, prune) are used and briefly explained in captions on first use per screen. Destructive confirmations state exactly what is and is not deleted. Every error surfaced to the user includes: what failed (set/destination), the mapped reason (from ResticError), and one next step.

## Optional live-folder synchronization

A backup set's Sources section remains its entire backup selection. The
optional Keep in sync section below it selects specific folders and another
local or SSH copy. Adding a child does not narrow its parent's backup or
require moving folders into separate sets. The folder chooser provides the
label and coordinating machine automatically; remote helper and coordinator
details live under Advanced. Initial support is a manual pair; sync-enabled
sets must retain all backup history and have no purge exclusions.

A configured set's primary manual action is Sync & Back Up. It opens a
review sheet showing both scopes, directional copy/removal/conflict counts,
and expandable relative filenames. When the backup excludes some entries in
a folder, an expandable "N paths not synchronized: excluded from backups"
row names the first ten and how many more (#202). A conflict or an unavailable peer leaves
Back Up Only available. The action uses the same helper/opaque stdin
capability as the CLI; no source mutation occurs in the app process.
Interrupted work is shown before another plan is made, with Resume & Back
Up and, only before installation, Cancel Pending Plan. The sheet stays open
with the failure reason and a refresh action when work needs attention.
When a backup mirror was offline or its copy failed, the finished folder shows
an orange warning naming it beneath "Synchronized and backed up" (#197); the
sync itself succeeded.
Scheduled runs remain ordinary backups; synchronization is manual.

The set list keeps Last backup and Folder sync separate. Folder sync opens
the review/recovery sheet and distinguishes not run, synchronized, running,
and needs attention; a successful ordinary backup does not hide an
interrupted synchronization. Recovery details map original filenames to
private preserved-copy locations and show the protection snapshot.
