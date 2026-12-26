# Data model

All persisted JSON uses `JSONEncoder` with `.sortedKeys` + `.prettyPrinted` (except JSONL lines: compact, one per line) and ISO 8601 dates (`.iso8601` with fractional seconds encoder/decoder). All writes are atomic: write to a temp file in the same directory, then `rename(2)` over the target. Safety-authoritative schedule state additionally completes the temp write, `fsync`s it, renames through a held directory descriptor, and `fsync`s the directory before reporting success.

Three files hold configuration, and the split matters:

| File | Scope | Shared? |
|---|---|---|
| `config.json` | every backup set, destination, schedule and retention policy | **Yes** — one file, the same on every machine |
| `machine.json` | this host's identity and its restic binary path | **No — never copy it between machines** |
| `global-excludes.json` | this host's adjustments to the built-in exclusion list | **No** — a cache path is a property of a machine |

`config.json` is the file a user syncs, exports, or checks into a private repo. `machine.json` is what tells a given host *which* of that shared config applies to it. `global-excludes.json` is optional and absent on most hosts, because the list it adjusts ships in the binary. See §machine.json, §global-excludes.json and §Per-machine scoping.

Every Restic Station writer serializes `config.json` through `locks/config.lock`. The app also saves with compare-and-swap semantics: an editor carries the byte fingerprint it loaded, and the save is refused if the on-disk fingerprint has changed. A fleet-sync replacement therefore remains intact and is surfaced in the UI for explicit reload; it is never silently overwritten by a stale draft.

## config.json — `AppConfig`

The example below is a schema-v5 config with **no** `machines` keys — the shape most installs have, and the one the compatibility guarantee is about: absent `machines` means inherit and run everywhere. `resticPath` is shown for completeness; it is deprecated (see §machine.json) and migration clears it.

```json
{
  "version": 5,
  "resticPath": "/opt/homebrew/bin/restic",
  "showMenuBarIcon": true,
  "sets": [
    {
      "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
      "name": "Projects",
      "sources": ["/Users/user/proj", "/Users/user/.gitconfig"],
      "excludes": ["node_modules", ".build", "*.tmp"],
      "purgeExcludes": ["DerivedData"],
      "onlineOnlyFiles": "skip",
      "usesGlobalExcludes": true,
      "schedule": { "kind": "daily", "hour": 2, "minute": 30 },
      "retention": {
        "keepLast": null, "keepHourly": null, "keepDaily": 7,
        "keepWeekly": 4, "keepMonthly": 12, "keepYearly": 2
      },
      "checkPolicy": { "enabled": true, "readDataSubsetSlices": 20 },
      "stalenessWarningDays": 14,
      "destinations": [
        {
          "id": "0A1B2C3D-...-PRIMARY",
          "label": "iCloud",
          "repoURL": "/Users/user/Library/Mobile Documents/com~apple~CloudDocs/Backups/proj.restic",
          "isPrimary": true,
          "nonSecretEnv": {}
        },
        {
          "id": "1B2C3D4E-...-MIRROR1",
          "label": "R2 mirror",
          "repoURL": "s3:https://accountid.r2.cloudflarestorage.com/my-bucket/proj",
          "isPrimary": false,
          "nonSecretEnv": { "AWS_DEFAULT_REGION": "auto" }
        },
        {
          "id": "2C3D4E5F-...-MIRROR2",
          "label": "External HDD",
          "repoURL": "/Volumes/BackupDisk/proj.restic",
          "isPrimary": false,
          "nonSecretEnv": {}
        }
      ]
    }
  ]
}
```

### Swift types (Core/Sources/ResticStationCore/Config/Models.swift)

```swift
public struct AppConfig: Codable, Equatable {
    public var version: Int            // the schema it was read at; a save writes the lowest that fits (§Versioning)
    public var resticPath: String?     // DEPRECATED — see machine.json; nil = not set
    public var showMenuBarIcon: Bool   // default true
    public var sets: [BackupSet]
}

public struct BackupSet: Codable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var sources: [String]           // absolute paths
    public var excludes: [String]          // restic --exclude patterns
    public var purgeExcludes: [String]     // history-affecting restic --exclude patterns (v3)
    public var onlineOnlyFiles: OnlineOnlyFiles // v4; .skip | .download — cloud placeholders under cloud-synced sources
    public var usesGlobalExcludes: Bool    // v5; false opts the set out of §global-excludes.json
    public var schedule: Schedule
    public var retention: RetentionPolicy? // nil = never forget
    public var checkPolicy: CheckPolicy?   // nil = no scheduled checks
    public var stalenessWarningDays: Int   // default 14
    public var destinations: [Destination] // invariant: exactly one isPrimary
    public var machines: [String: BackupSetMachineOverride]?  // v2; nil = runs everywhere
}

public struct Destination: Codable, Equatable, Identifiable {
    public var id: UUID                    // keychain key — never regenerate
    public var label: String
    public var repoURL: String             // restic -r value, verbatim
    public var isPrimary: Bool
    public var nonSecretEnv: [String: String]  // extra env, non-secret only
    public var machines: [String: DestinationMachineOverride]?  // v2; nil = used everywhere
    public var remoteMaintenance: RemoteMaintenance? // sftp-only remote prune settings

    public var kind: DestinationKind { /* derived, not encoded */ }
}

public struct RemoteMaintenance: Codable, Equatable {
    public var enabled: Bool
    public var sshTarget: String?       // default: target parsed from sftp URL
    public var remoteRepoPath: String?  // default: path parsed from sftp URL
    public var remoteResticPath: String? // default: "restic"
}

// Per-machine overrides (v2). Keyed by MachineConfig.machineId.
// Every field is optional; nil = inherit. Overrides REPLACE, never merge.
public struct BackupSetMachineOverride: Codable, Equatable {
    public var enabled: Bool?          // false = skip this set entirely on this machine
    public var sources: [String]?      // replaces BackupSet.sources wholesale
    public var schedule: Schedule?     // replaces BackupSet.schedule
}

public struct DestinationMachineOverride: Codable, Equatable {
    public var enabled: Bool?          // false = this machine never uses this destination
    public var repoURL: String?        // replaces Destination.repoURL
    public var nonSecretEnv: [String: String]?  // replaces Destination.nonSecretEnv wholesale
}

public enum DestinationKind: Equatable {
    case localPath      // no scheme prefix; includes /Volumes/... and iCloud paths
    case sftp           // "sftp:" prefix
    case rest           // "rest:" prefix
    case s3             // "s3:" prefix (AWS or any S3-compatible endpoint, e.g. R2)
    case otherCloud     // b2:, azure:, gs:, swift:, rclone:
}

public enum Schedule: Codable, Equatable {
    case everyMinutes(Int)                       // {"kind":"everyMinutes","minutes":30}
    case hourly(minute: Int)                     // {"kind":"hourly","minute":15}
    case daily(hour: Int, minute: Int)           // {"kind":"daily","hour":2,"minute":30}
    case weekly(weekday: Int, hour: Int, minute: Int) // weekday 1=Sunday…7=Saturday (Calendar convention)
}

public struct RetentionPolicy: Codable, Equatable {
    public var keepLast: Int?
    public var keepHourly: Int?
    public var keepDaily: Int?
    public var keepWeekly: Int?
    public var keepMonthly: Int?
    public var keepYearly: Int?
    public var isEmpty: Bool { /* all nil */ }   // engine refuses to forget with empty policy
}

public struct CheckPolicy: Codable, Equatable {
    public var enabled: Bool
    public var readDataSubsetSlices: Int   // t in --read-data-subset=n/t; default 20
}
```

`Schedule` encodes with a `kind` discriminator (custom Codable). Unknown `kind` on decode → throw (config version gates compatibility).

**Encoding conventions.** Optionals are encoded as explicit JSON `null` (never omitted) so the file stays diffable — with two deliberate exceptions, both about *absence being meaningful*: `onboardingCompleted`, and every `machines` key (on sets, on destinations, and on the fields inside an override). `purgeExcludes` is non-optional and always encoded, including as `[]`; missing or explicit `null` decodes as `[]` solely for pre-v3 compatibility. `onlineOnlyFiles` (`"skip"` or `"download"`) is likewise always encoded; missing or `null` decodes as `"skip"`, and any other string refuses to load rather than guess. `usesGlobalExcludes` is always encoded; missing or `null` decodes as `true`. Absent `machines` means "runs everywhere", so a config with no per-machine overrides — which is every config written before v2, and most configs after it — is byte-identical apart from its `version` number instead of gaining a `"machines": null` on every set and destination. Inside an override, `"sources": null` would read like "override to no sources" when it means the opposite, so sparse overrides are written sparsely.

### Invariants (enforced by `AppConfig.validate() throws`, called on every save and after load)

1. Each set has **exactly one** destination with `isPrimary == true`.
2. Set and destination UUIDs are unique across the whole config.
3. `sources` non-empty for every set; every source is an absolute path, and carries no `.` or `..` component. restic records the lexically cleaned path in a snapshot while `PurgePlan` deliberately does not resolve those components — it has no filesystem access, and resolving `..` lexically is wrong across a symlink — so a source written that way makes its own snapshots unattributable, and purge fails closed at run time. Repeated and trailing separators stay legal: both sides are normalized for those.
4. `Schedule` fields in range (minute 0–59, hour 0–23, weekday 1–7, everyMinutes ≥ 5).
5. Every `purgeExcludes` pattern is non-empty. A blank plain `excludes` entry is harmless noise, but a blank pattern must never become a history-changing purge rule.
6. `stalenessWarningDays ≥ 1`; `readDataSubsetSlices` in 2...100.
7. Every `machines` key is a valid `machineId` (see §machine.json for the charset), and every value an override supplies gets the same check as the field it replaces: override `sources` entries get the whole of invariant 3's path rule (absolute, no `.`/`..`), an override `schedule` must be in range. **Exception:** an override `sources` of `[]` is legal where a top-level `[]` is not — it is how a machine says "nothing to back up here", and resolution drops the set with a recorded reason rather than running a source-less backup.
8. **Per machine:** if a set runs on a machine, exactly one of its destinations must be a primary that is enabled there. Disabling the primary is never a valid way to say "do not run here" — disable the whole set for that machine instead. Checked for every `machineId` the config mentions; machines with no overrides see the shared values, which invariant 1 already covers.

A `machines` key that no `machine.json` in the fleet claims is **not** an error — machines come and go, and the config is shared. It is a warning surfaced by `config validate` (T27).

## machine.json — `MachineConfig`

```json
{ "version": 1, "machineId": "studio-mac", "resticPath": "/usr/bin/restic" }
```

```swift
public struct MachineConfig: Codable, Equatable {
    public static let currentVersion = 1     // versioned independently of AppConfig
    public var version: Int
    public var machineId: String             // the key config.json's `machines` maps use
    public var resticPath: String?           // this host's restic binary; nil = fall back
}
```

**Never copy this file between machines.** Two hosts sharing a `machineId` both claim the same overrides, which means the second one silently backs up the first one's directories. If you rsync a data directory to a new host, delete `machine.json` there and let it regenerate. (`config.json` is the file that is *meant* to be shared.)

- **`machineId`** is generated on first load from the hostname: lowercase, every character outside `[a-z0-9-]` becomes `-`, runs of `-` collapse, leading/trailing `-` are trimmed. `Studio-Mac.local` → `studio-mac-local`. The hostname's dots are not special-cased into a domain strip — that would be a guess, and a `machineId` is a stable key. If the hostname is empty or slugifies to nothing, a fresh lowercased UUID is used instead (itself a valid slug). Rename it by hand whenever you like; it is just a key.
- **Validation:** non-empty and `[a-z0-9-]` only. A file with an invalid `machineId`, or one written by a newer build, is a hard error rather than a silent regeneration — a `machineId` that matches no `machines` key resolves to "no overrides", which is exactly the silent-wrong-backup failure this design exists to prevent.
- **`RESTIC_STATION_MACHINE_ID`**, when set and non-empty, replaces the `machineId` for that process. It is applied after the file is read and **is never written back**, so it is safe for tests and for a user who wants two profiles on one host.

  Every write to `machine.json` that is not *creating or deliberately renaming* an identity must go through **`MachineStore.savePreservingIdentity(_:)`**, which re-reads the on-disk `machineId` and keeps it whatever the value it is handed says. `MachineStore.save(_:)` writes its argument verbatim and is only for those two identity cases; `MachineStore.persistentIdentity(paths:)` is the override-blind store the former builds on.

  The rule matters because the damage outlives the variable: a load-mutate-save round trip through the override-aware store bakes a temporary profile id into the file, and the host then keeps resolving that profile's `machines` overrides forever after — silently backing up the wrong sources, or nothing at all, unattended. It is also reached without anyone asking to save: restic discovery fires from the Settings pane's `.task` and persists whatever it finds.
- **`resticPath`** lives here because a binary path is inherently host-local. `AppConfig.resticPath` remains in the schema as a deprecated fallback (see §Versioning & migration); the helper's full resolution order is `machine.json` → `AppConfig.resticPath` → discovery.
- **Auto-creation** on first load is best-effort: a host whose data directory is not writable still gets a usable identity in memory, and the generated id is a deterministic function of the hostname, so it stays stable across runs anyway.

## global-excludes.json — the global exclusion list

Some paths are not worth a snapshot on any machine: browser caches, build output, package-manager downloads, half-finished files. Naming them in every backup set, on every host, is busywork that goes stale, so Restic Station ships a **built-in exclusion list** and applies it to every set by default.

The list has three parts, and each lives where its scope actually is:

| Part | Where | Scope |
|---|---|---|
| The catalogue of patterns | compiled into the binary (`GlobalExcludeCatalog`) | every install of a given build |
| Which groups apply, plus this host's own extra patterns | `global-excludes.json` in the data directory | this machine, or this user — see below |
| Whether a given set uses the list at all | `usesGlobalExcludes` in `config.json` | the fleet |

**Why the catalogue is compiled in.** A list seeded into a file on first run goes stale the moment a build learns about a new build system, and improving it would need a migration on every host. Shipping it in code means an upgrade improves the defaults everywhere, and `global-excludes.json` stays what it should be: the short list of decisions *this host* made that differ from the defaults. The tradeoff is stated plainly — **a build can add a group, and a host that says nothing about it picks it up on upgrade**. That is the point of the feature, and `excludes show` prints the catalogue version a host last saved against so the change is visible rather than mysterious.

**Machine level or user level is decided by the data directory, not by a second search path.** `global-excludes.json` is `root`-relative like every other file (`docs/architecture.md` §AppPaths), so a per-user install keeps it under that user's data directory and a system-wide one — a service whose `RESTIC_STATION_DATA_DIR` points at, say, `/var/lib/restic-station` — keeps it machine-wide. There is deliberately no `/etc` fallback layered under the per-user file: two files that merge need precedence rules, and a rule nobody can recite is how a directory silently stops being backed up.

### Shape

```json
{
  "version": 1,
  "catalogVersion": 13,
  "enabled": true,
  "excludeCaches": true,
  "excludeLargerThan": null,
  "groups": { "virtual-machine-images": true },
  "extraPatterns": ["*.iso"]
}
```

- **`version`** — the file's own schema, versioned independently of `AppConfig` and of the catalogue (`GlobalExcludeSettings.currentVersion`, currently 1).
- **`catalogVersion`** — the `GlobalExcludeCatalog.version` this file was last written against. Diagnostic only; it gates nothing.
- **`enabled`** — the master switch. `false` contributes no patterns at all while leaving the group decisions underneath it intact.
- **`excludeCaches`** — pass `restic backup --exclude-caches`, which skips any directory its own creator tagged `CACHEDIR.TAG` (the Cache Directory Tagging Specification). Cargo, Go and others write that tag, so it catches caches no pattern list knows the name of. Default `true`. **Held back for a run whose source is tagged, or sits under a tagged directory.** restic 0.18.1 honours a tag *above* a source and processes zero files (verified: a source at `.cache/project` under `.cache/CACHEDIR.TAG`; 0.19.1 backs it up), and a tag in the source itself leaves only the tag on every version. The operator named that directory as a source, so before each backup the engine checks every source and each directory above it (as configured, and with symlinks resolved), drops the flag for that run if a valid tag turns up, and says so in the run log. A tag that exists but cannot be read as a plain file counts as a tag, since holding the flag back only backs up more. That includes a FIFO: restic 0.18.1 opens a tag blocking and would wait forever for a writer. It also includes an online-only (dataless) tag in a cloud-synced folder, which is never read (and not opened, unless it is evicted in the instant between the check and the `open`): the helper is not covered by the policy that keeps restic from downloading files (§Cloud placeholders), so reading the tag would download it whatever the set's `onlineOnlyFiles` says. A FIFO named `CACHEDIR.TAG` *below* a source still hangs restic whenever `--exclude-caches` is on. That is restic's own behavior, and this check does not reach it. A tag *below* a source is what the flag is for and changes nothing.
- **`excludeLargerThan`** — `restic backup --exclude-larger-than <size>` (`500m`, `10G`, …), or `null` — the default — for no cap. Validated as `<digits>[kKmMgGtT]` when it is saved, so a typo fails there rather than at 3 a.m. when the backup refuses to start. **Opt-in, deliberately.** Code42's equivalent list caps at 10 GB by default; every other rule here names a *directory* of regenerable things, while a size cap can drop one irreplaceable file — a video, a dataset, a disk image — with no pattern anyone could point at afterwards.
- **`groups`** — **only the decisions that differ from the built-in default.** A group absent from this map takes `GlobalExcludeGroup.enabledByDefault`, which is what lets a later build add a group and have it take effect without rewriting anyone's file.
- **`extraPatterns`** — this host's own patterns. Unlike the catalogue these may be absolute, and they reach restic as case-sensitive `--exclude` rather than `--iexclude`, because a person typed them and meant the case they typed. They are deduplicated **only against each other**, never against the catalogue: the same text under two different flags is two different rules, and the catalogue's copy may be held back for a set (§Cloud placeholders) while the host's is not. An entry starting with `!` is **refused** on save and on read: these patterns follow the set's `purgeExcludes` in the same `--exclude` list, and restic lets a later `!` pattern re-include what an earlier one in that list excluded, so a negation would bring a purged file back into every new snapshot while the purge watermark says it is gone (`appliedPurgeExcludes`, §state/schedule-state.json).

**Writes are compare-and-swap, under a lock.** `GlobalExcludeStore.loadFingerprinted()` returns the byte fingerprint the caller read, and `save(_:ifUnchangedFrom:)` refuses if the file has changed since — the same rule `config.json` saves follow (§config.json), for a sharper reason. The Settings pane holds this file while it is open, so without it a `restic-station excludes disable …` run in a terminal is erased by the pane's next toggle; and the decision most likely to be lost is a *disabled* group, which silently re-enables it and drops paths the operator meant to keep. The app surfaces the refusal and reloads rather than overwriting. A save is also refused if the encoded file would exceed the 4 MiB the reader accepts, so the store never installs a file that every later load, and every backup applying the list, would refuse.

The comparison and the write it guards are **one critical section**, held across `locks/global-excludes.lock` for the whole read-compare-write-rename. Without the lock the compare-and-swap does not do its job: two `excludes` runs can fingerprint the same bytes, both pass, and the loser's decision is gone — and they share one fixed `global-excludes.json.tmp`, so one can rename the other's half-written bytes into place. `save` returns the fingerprint of what it wrote, taken inside the lock, so an editor that stays open never re-reads the file to learn its own fingerprint and never inherits another writer's.

`excludes reset` and the pane's **Restore Built-in Defaults** take the same lock: without it a save can land between the existence check and the unlink, leaving a host carrying an adjustment right after being told it is back on the defaults. The pane's removal is a compare-and-swap against the bytes it loaded, like its saves. The exception is a pane whose load failed (the file is malformed, oversized or not a regular file): it has no snapshot to compare against, so it removes the file unconditionally, as `excludes reset` does. Otherwise the one visible way out of a state where every backup refuses could not work.

Every caller that read the file first must pass the fingerprint it read. A save that re-read the file to supply its own would compare it against itself and overwrite anything written since the load; `ExcludesCLIContext.Loaded` carries the two together so a subcommand cannot separate them.

**An absent file is a defined state** — the built-in defaults, unmodified — so the file is never auto-created. "Absent" means *no directory entry*, tested with `lstat` rather than `FileManager.fileExists(atPath:)`, which follows symlinks: a **dangling symlink** at the settings path is a present entry whose target is missing, and answering "no file here" for it would fall back to the defaults exactly when a host's real settings are unavailable. It reads as unreadable instead, and `excludes reset` removes the entry rather than reporting there was nothing to remove. **A present but unusable file is fatal to `backup`**: a decode error, an unknown group id, a blank `extraPatterns` entry, a newer `version`, or a file another user owns or can write (it decides what gets backed up, so it follows the same trust rule as the secret and lock files; a hand-edited `0644` file is fine) refuses the backup with a reason rather than falling back to the defaults. The direction of the failure is why. Falling back would apply *more* exclusions than a host that had turned groups off, so every run afterwards would silently skip directories someone had deliberately kept — an under-backup nobody discovers until a restore. An unknown group id is refused for exactly the same reason: "disable this group" is a request to back up more, and quietly ignoring a typo leaves a person believing a directory is protected.

**Fatal to `backup`, and to nothing else.** The exclusion list reaches exactly one operation (§How it reaches restic), so exactly one operation refuses on it. `restore`, `unlock`, `probe-repo`, `purge`, `check`, `init-secondary` and `status` keep working on a host whose `global-excludes.json` has a typo in it — putting a mistyped exclusion file between someone and their data in an emergency would be a worse failure than the one being guarded against. The refusal is raised in the engine, per set, and a set with `usesGlobalExcludes: false` is not refused at all. It is reported as an *infrastructure* failure rather than a misconfiguration so a scheduled `tick` exits non-zero: a tick that printed the fault and exited 0 is the silent-stoppage shape of issue #110.

**The refusal is recorded, not silent.** It happens after the set lock and after `lastBackupStart`, and writes a failed backup record. An earlier revision refused before both, "leaving no trace" by analogy with the secret pre-flight — wrong in two ways. That pre-flight is *retryable*, a transient condition a later tick may resolve; an unusable exclusion file is persistent and only a person can fix it, so it belongs in the run history where `status` and health derivation already look, rather than letting a host report its last successful run while every backup refuses. And leaving `lastBackupStart` untouched kept the set permanently due, so `tick`'s backup-wins branch suppressed its scheduled repository check forever — starving the one operation that could still have run.

### Pattern shape

Every catalogue pattern is **relative and unanchored**: no leading `/`, no `~`, no `$VAR`. restic matches a relative pattern against the trailing path components, so `Library/Caches` skips `~/Library/Caches` wherever the home directory is, and `node_modules` skips one at any depth. A `*` inside a component matches exactly one component — `bin/*/Debug` reaches `bin/x64/Debug` but not `bin/Debug`, which is why the catalogue carries both — and `**` spans several (`*.imovielibrary/**/Render Files`). `extraPatterns` is exempt from all of this — a host adding one of its own may anchor it however it likes.

**The hazard that shapes the whole list.** An unanchored pattern is matched against every component of the *absolute* path, **including directories above the source**. `--exclude tmp` against a source under `/tmp/…` therefore excludes the source itself and produces an empty snapshot — verified against restic 0.18.1 while this catalogue was written. A single-component pattern must name something nobody has above their data: `node_modules` is safe, `tmp`, `var`, `data`, `bin` and `target` are not. The guard understands `**` as zero or more components, because the catalogue uses it (`*.imovielibrary/**/Render Files`) and treating it as a single `*` left exactly the ancestors it is meant to catch undetected.

**The engine closes this hazard for every pattern, rather than the catalogue guessing at it.** Before a backup, `BackupSet.globalBackupExcludes(applying:)` drops any pattern that would match one of that set's sources or a directory above it (`GlobalExcludeAncestorSafety`), and the run log names each one held back. Two catalogue-level rules were tried first and both were unsound: a denylist of dangerous names, which did not contain `Pods`; and an allowlist exempting anything with a glob, which missed that `*.tmp` matches a directory called `project.tmp` exactly as happily as a file called `draft.tmp` — verified against restic 0.18.1, where a source at `/srv/project.tmp/work` produced `total_files_processed: 0`. Dropping is the safe direction: the set backs up *more* than the catalogue intended, never less.

`GlobalExcludeCatalogTests` still holds a catalogue-level rule as an **allowlist**: a bare single-component pattern must either be self-evidently machine-generated (a leading dot, or a glob) or be listed by name with its reason. The denylist it replaced could only encode mistakes already made, and it did not contain `Pods` — an ordinary English word that a folder of podcast assets above a source would match, emptying that source's snapshot.

A related rule: **a default-enabled group never names a directory whose contents someone authored**, however generated the name sounds. The one deliberate exception is `.DocumentRevisions-V100` (`system-caches` below), which holds earlier revisions of files the set already backs up, a history restic's snapshots keep for them. `xcuserdata` is a developer's unshared schemes and breakpoints, which no build reproduces — only the `UserInterfaceState.xcuserstate` blob inside it is generated, and that is what the catalogue names. `GlobalExcludeCatalogTests` pins both this and the rule below.

That is also why a pattern is never a bare name that is *both* a project's scratch directory and a user home full of authored configuration. `.gradle` was exactly that — a project build directory, and the Gradle user home whose `gradle.properties` and `init.d/` hold repository credentials, signing settings and init scripts someone wrote by hand. The catalogue names the regenerable subdirectories on both sides instead (`.gradle/configuration-cache`, `.gradle/daemon`, …), the way it already did for `.cargo`, `.m2` and `.docker`. `GlobalExcludeCatalogTests` pins that too.

That is also why generic build-directory names are avoided. A bare `target`, `bin` or `obj` would skip a folder of 3-D models, a directory someone named "target", or — worst — a directory *above* the source. The catalogue names the build configuration underneath them instead, in both the flat (`target/debug`, `obj/Release`) and architecture-qualified (`target/*/release`, `bin/*/Debug`) forms, and leaves the rest to `--exclude-caches`, which Cargo's own `CACHEDIR.TAG` already answers.

### Platform scoping

Patterns carry a platform scope, the way [Code42's list](https://mimecastsupport.zendesk.com/hc/en-us/articles/42666059024403-Files-excluded-from-backup-by-default) prefixes its rules `mac:`, `linux:` and `win:`. A Linux host has no `~/Library`, a Mac has no `~/.local/share/Trash`, and carrying either into the other's argv is noise in the run log and in `excludes show`.

The rule is deliberately narrow: **a pattern is scoped only when its *path shape* cannot exist on the other platform.** `Library/…` and the Xcode/Apple-bundle directories are `.mac`; XDG directories and the Linux browser profile roots are `.linux`. Anything that is a file or directory *name* rather than a home-directory layout stays unscoped, because it turns up on either host — `.DS_Store` on a Samba share, `Thumbs.db` and `System Volume Information` on an attached NTFS drive, an `*.photoslibrary` bundle on a NAS, `node_modules` anywhere. `GlobalExcludeCatalogTests` asserts that rule rather than leaving it to review.

There is no `windows` scope, because Restic Station has no Windows build and a scope that can never activate is dead weight. The useful half of Code42's `win:` rules is exactly the removable-media debris above, and that is unscoped.

`GlobalExcludePlatform.current` is the **only** OS branch in this machinery. It is legitimate here where it would not be in `AppConfig.resolved(for:)`: the catalogue is host-local by construction, while config resolution must return the same bytes for a given `machineId` on either OS (§Per-machine scoping).

**The residual cost, stated plainly:** a Linux host backing up a *Mac's* home directory over a mount does not get the `.mac` patterns, so that machine's `~/Library/Caches` would be backed up. It is rare, it is visible in `excludes show` (which prints the platform it resolved and how many patterns it left to the other one), and `excludes add` puts them back.

**The catalogue reaches restic as `--iexclude`, not `--exclude`.** It is a list of well-known names rather than something a person typed, so `Library/Caches` should skip `library/caches` and `*.dmg` should skip `Installer.DMG`; Code42's equivalent list is entirely case-insensitive for the same reason. A backup set's own `excludes` keep the case-sensitive `--exclude` they have always had, so nothing about an existing config changes meaning.

### Groups

| id | Default | What it skips |
|---|---|---|
| `browser-caches` | on | Cached pages, images, compiled scripts and GPU shaders for the Chromium and Gecko families, plus the same cache directory names inside Electron apps. Bookmarks, history, passwords and profile settings are not in it. |
| `system-caches` | on | Per-user cache, log and trash directories, the index/metadata sidecars either OS leaves on removable media, iCloud placeholder stubs (but see §Cloud placeholders), a Time Machine destination or local snapshot store (backing up a backup), and a Mac volume's `.DocumentRevisions-V100` Versions store. That store holds earlier revisions of documents, so it is the one entry here that is not rebuilt. It is excluded because the set backs up the documents themselves and restic's snapshots are their history. A revision saved and superseded between two snapshots is not kept. **Not** `lost+found`: after an `fsck` that directory holds files recovered from a damaged filesystem, frequently the only surviving copy, so excluding it would skip exactly the data most in need of the backup. |
| `temporary-files` | on | Editor swap files, partial downloads, crash dumps, anything already named as scratch. |
| `developer-build-artifacts` | on | Swift, Xcode, Rust, .NET, Node, Python, JVM and CMake output trees, including the hidden framework directories (`.next`, `.nuxt`, `.vercel`, `.turbo`, …) and the architecture-qualified layouts (`bin/x64/Debug`, `target/<triple>/release`). |
| `package-manager-caches` | on | npm/yarn/pnpm/bun, cargo, Go module, Gradle, Maven, NuGet, pip, Homebrew, CocoaPods, Playwright and Hugging Face caches. |
| `media-app-caches` | on | Thumbnails, previews and render/analysis files that Photos, Lightroom, Final Cut, iMovie and iTunes rebuild from the originals. |
| `container-engines` | **off** | Docker Desktop, OrbStack, colima, podman and Lima machine storage. Off because these roots hold named volumes and writable container state as well as images: a database living in a volume exists nowhere else, and unlike an image no registry has a copy. A host whose volumes are backed up another way turns it on with `excludes enable container-engines`. |
| `virtual-machine-images` | **off** | Parallels, VMware, VirtualBox, UTM, QEMU and Vagrant disk images and suspended state. Off because, unlike a container image, a VM someone built by hand may exist nowhere else. |
| `installers-and-disk-images` | **off** | `.dmg`, `.iso`, `.pkg`, `.msi`, sparse and Time Machine bundles. Off because an image you built yourself may exist nowhere else. |
| `game-and-media-caches` | on | A launcher's download staging and shader caches, and a media server's transcoder cache. Re-downloaded or regenerated on demand; no installed game, save, mod or uploaded artwork is in it. |
| `game-and-media-libraries` | **off** | Steam, Epic, GOG and Battle.net installation roots, plus a Plex server's `Metadata` and `Media` stores — routinely the largest thing on the disk. Off because each can hold the only copy of something: saves, configuration and hand-installed mods live beside a game's executable, and a poster or background uploaded through Plex lives in its metadata store. Neither comes back from a re-download or a re-scan. |

`excludes show` prints the catalogue this build carries, which groups apply here, and the exact resolved pattern list; `excludes show --patterns` adds every individual pattern. That command — not this table — is the authority for what a given build excludes.

### What the catalogue deliberately does not exclude

The list above is modelled on [Code42's default exclusions](https://mimecastsupport.zendesk.com/hc/en-us/articles/42666059024403-Files-excluded-from-backup-by-default), which is the most thoroughly exercised list of its kind. Five of its rules are **not** ported, each for the same underlying reason — Code42 preserves *files*, while a restic snapshot has to restore a *working system*:

| Theirs | Why not |
|---|---|
| `\.lock$` | Also matches `Cargo.lock`, `yarn.lock`, `poetry.lock`, `flake.lock` — the files a rebuild depends on most. |
| `\.db$`, `\.sqlite$` | Enormous blast radius. Plenty of a person's own data lives in a SQLite file they named themselves. |
| `/\.git/` | `.git` *is* the history. Excluding it turns a repository into a working tree and silently drops every local branch, stash and unpushed commit. |
| `*.photoslibrary/(database\|resources)/` | A Photos library restored without its database is one the Photos app refuses to open. Only `resources/derivatives` and `Thumbnails` are skipped. |
| `/tmp/`, `/Temp/` | Unanchored, these match an ancestor — see §Pattern shape. |

`*.vmx`/`*.vmxf` are likewise kept where Code42 drops them: they are the few kilobytes that describe a virtual machine, and a disk image restored without them is harder to revive, not easier.

### Cloud placeholders

`*.icloud` is a *placeholder*: the stub a sync client leaves behind for a file it has evicted from local storage. Skipping it is right for almost every set — the stub has no contents and restoring it restores nothing.

It is wrong for one: a set with `onlineOnlyFiles: "download"` (§config.json) has explicitly asked for its online-only files to be materialised and captured. Applying the placeholder pattern there would remove the last filesystem trace of those files from a snapshot the operator has been told is complete. So the catalogue marks the pattern (`GlobalExcludePattern.isCloudPlaceholder`), the plan carries it in its own list, and `BackupSet.globalBackupExcludes(applying:)` drops it for a downloading set and applies it to every other. `excludes show` reports the same patterns under `cloudPlaceholderPatterns` as well as in `patterns`, and the backup log says when a set had them held back.

This is a per-*set* policy meeting a per-*host* list, which is why the split lives in the plan rather than in the catalogue's group decisions: the same host can back up one set each way.

### How it reaches restic

`backup` receives two exclusion blocks, split by **matching rule rather than by origin**. The case-sensitive `--exclude` block carries the set's own `effectiveBackupExcludes` (its `excludes` followed by its `purgeExcludes`) and then this host's `extraPatterns`, because `excludes add` documents those as ordinary restic `--exclude` patterns — folding them into the catalogue's block would make `*.TMP` also drop `draft.tmp`, silently excluding more than was asked for. The case-insensitive `--iexclude` block carries the catalogue, via `BackupSet.globalBackupExcludes(applying:)`.

**Nothing is dropped from the `--iexclude` block as a duplicate, not even identical text.** The two blocks are different rules: `--exclude node_modules` is case-sensitive and `--iexclude node_modules` is not. A set naming the common lowercase spelling would otherwise suppress the catalogue entry and go on backing up `NODE_MODULES` with global exclusions on and no pattern to point at. The cost of keeping it is one redundant match in the argv. The `--exclude` block *is* deduplicated against the set's own list, because there both halves ride the same case-sensitive flag and identical text really is the same rule. `--exclude-caches` and `--exclude-larger-than` are added when the host asked for them and the set has not opted out. The full argv order is pinned in `docs/restic-cli.md` §backup.

**The list is forward-only and never becomes a purge pattern.** `restic rewrite --forget` sees `BackupSet.purgeExcludes` and nothing else — never `effectiveBackupExcludes`, never the global list. The asymmetry is the whole safety argument: a pattern that arrives because a newer build shipped a better default can keep files out of the *next* snapshot, and can never delete anything already in a repository. Removing a global pattern likewise restores nothing to snapshots written while it applied; that is ordinary forward-only exclude behaviour, not a purge.

Resolution happens **once**, where the host-local file is read (`HelperContext.makeTolerant`), and the engine receives a `Result<GlobalExcludePlan, Error>`. Nothing downstream re-reads the file, so a settings edit during a long backup cannot make two children of one run disagree about what was skipped. The success value defaults to `GlobalExcludePlan.none`, so a construction site that has not wired it can only ever back up *more* than intended, never less; the failure travels the same way so the refusal happens where the list is consumed, and only there (see above).

Every backup log records one line saying how many patterns applied to *that set* — after the exact-match drop and the cloud-placeholder rule, so the number matches the argv beneath it — or that the set opted out — so "why is this file missing from my snapshot?" is answerable from the run log rather than by working out which build shipped which catalogue.

### Opting a set out

`usesGlobalExcludes: false` in `config.json` (schema v5) turns the whole list off for one set — patterns and `--exclude-caches` alike. It lives in the shared file rather than the host-local one because it is a fleet-wide fact: a set whose whole job is to archive build output should not have build output skipped, and that is true on every machine.

Opting out is all-or-nothing on purpose. restic's `!` re-include works only within one flag's list, and the catalogue rides `--iexclude` while a set's own patterns ride `--exclude`, so "everything except one group" cannot be expressed by cancelling a pattern (and host patterns may not start with `!` at all, above). A set that needs a narrower arrangement opts out and lists what it does want in `excludes`.

## Preview tokens

`state/preview-tokens.json` holds the short-lived capabilities behind the destructive commands that need a review first: `purge apply`, `maintenance prune` and manual retention (#82). Owner-only (`0600`), one entry per token, keyed by a random 256-bit value that never appears in a run record, a log, an error or argv. Each entry records the machine, the set, a configuration fingerprint, the creation, expiry (15 minutes) and use times, and what was reviewed. Entries stay for 24 hours after they expire, so a replay is recognised.

A write is durable before it is acted on: the file is synced, renamed into place, and its directory synced. A **missing** file is an empty index. A file that is damaged, unreadable or open to other users is a permanent fault (`internal_error`, naming the file), and so is one that cannot be written. Only a lock held by another helper is worth a retry.

**Manual retention** adds one optional object, `retention`:

| Field | Meaning |
|---|---|
| `version` | `1`. Any other value refuses this token, and nothing else in the object is read, so the other tokens in the file stay usable. A new field here must raise it, because an older build would drop the field silently. An older build that rewrites the file also empties a later entry and leaves only its `version`, so a later version must treat missing fields as an unusable token, not as a damaged file. |
| `policy` | The keep rules the plan was made with. |
| `resticExecutablePath`, `resticExecutableIdentity` | Canonical path and SHA-256 of the restic that made the plan. Never absent. |
| `environmentFingerprint` | SHA-256 over `HOME` and `USER`, which select the ssh, rclone and cloud configuration. The contents of those files are not covered. |
| `destinations` | In execution order, mirrors first and the primary last. Each has `destinationId`, `isPrimary`, `repositoryId` (from `cat config`), `effectiveDestinationFingerprint` (a digest over the resolved URL, both environments and the restic binary), and the complete `keepIDs` and `removeIDs`. |

Such a token has `patterns: ["retention-apply:v1"]` and an empty top-level `destinations`. Purge and reclaim treat it as unknown, and retention treats theirs as unknown. If an older helper rewrites the index it drops `retention`; the token then authorizes nothing.

Three invariants, in the direction of deleting nothing when in doubt:

1. Manual retention removes only snapshot ids that one unexpired, unspent token lists for that exact repository.
2. No repository changes until every destination in the token has been compared with it under one unbroken hold of the set lock.
3. A token leads to at most one attempt. It is spent before the first deletion and never restored, and a definite mismatch spends it too. A mismatch is reported as such only once that is recorded.

In this build no token of this kind is ever issued: applying retention by hand is unavailable (`docs/cli-json.md` §Manual retention).

## Per-machine scoping

One `config.json` describes the whole fleet. Each machine reads it through `AppConfig.resolved(for:)`, which produces a `ResolvedConfig`: an effective, **override-free** `AppConfig` plus the list of things this machine does not act on and why.

**Resolution happens once, at load.** `BackupEngine`, `ScheduleMath`, `RunStore`, the helper subcommands and the app's health derivation all consume the resolved config and never see a `machineId`. Every `machines` map is stripped from the resolved value, so it cannot be resolved twice, and cannot be saved back over the shared file's overrides.

### Two views

"What do I back up here?" and "which repositories can I address from here?" are different questions, and answering the second with the first is a real bug — so there are two named accessors, and `ResolvedConfig.scope` says which one a value is.

| | `AppConfig.resolved(for:)` — `.scheduling` | `AppConfig.addressable(for:)` — `.addressable` |
|---|---|---|
| Overrides applied | yes | yes |
| `enabled: false` drops things | **yes** | **no** |
| `omissions` | populated | always empty |
| Used by | `tick`, `run-set` (backup/check), `retention plan`/`apply`, `backup dry-run`, health/staleness derivation | `restore`, `probe-repo`, `unlock`, `init-secondary`, `snapshots list`, `retention preview`, the restore browser, maintenance sizes and `forget --dry-run`, "Initialize repository" |

`enabled: false` means "do not back this up here". It does not mean "pretend this repository does not exist": a host set up as a restore/mirror target by disabling every set must still be able to restore from, probe, and unlock every repository in the shared config — that is the whole point of the arrangement. Both views apply *identical* overrides, so they can never disagree about what a repository **is**, only about which ones this machine backs up.

Anything that builds a restic invocation must go through one of these two views. Reading the raw `AppConfig` there would address the *shared* `repoURL` rather than this machine's — browsing, measuring, or initialising a different repository than the one the scheduler writes to.

### The algorithm

For each set, in config order:

1. Start from the top-level values.
2. Apply `set.machines[machineId]` if present — **replacing** each field it specifies. An override `sources` array replaces the top-level array wholesale; it is never merged. (Merging produces surprising unions and offers no way to express a removal.)
3. Drop the set if its effective `enabled` is `false`. Nothing about its destinations is even evaluated.
4. For each destination, in config order: apply `destination.machines[machineId]` the same way, and drop the destination if its effective `enabled` is `false`.
5. Drop the set if it ends up with zero enabled destinations, or with zero sources while still enabled.

Steps 3–5 are the `.scheduling` view only; `.addressable` stops after step 2 (plus the destination-override half of step 4).

Every drop in 3–5 is recorded as a `ResolvedOmission` (`disabledForMachine` | `noEnabledDestinations` | `noSources`) so the CLI can *explain* the omission instead of silently doing nothing. `tick` prints one line per omission.

Absent `machines`, or no entry for this machine, means **inherit and run**. That is why an existing single-machine setup behaves exactly as it did before v2, and why adding a second machine is purely additive.

**Resolution depends only on `machineId`, never on the host OS.** There is no platform branch, no filesystem access and no environment lookup in it: `config.resolved(for: "linux-nas")` returns the same bytes whether it runs on macOS or on Linux. A test asserts this on both platforms.

Automatic path rewriting (`/Users/bwh` → `/home/bwh`) was considered and **rejected**: it is implicit, silently wrong at the edges, and backups are the wrong place for magic. Per-machine overrides are explicit.

### Worked example 1 — Linux as a source

The NAS backs up its own directories, on its own schedule, to its own copy of the repository. The Mac's external scratch drive is not something the NAS can see, so it is disabled there.

```json
"sets": [{
  "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
  "name": "Documents",
  "sources": ["/Users/bwh/Documents"],
  "schedule": { "kind": "daily", "hour": 2, "minute": 30 },
  "machines": {
    "linux-nas": { "sources": ["/srv/data"], "schedule": { "kind": "daily", "hour": 4, "minute": 0 } },
    "old-laptop": { "enabled": false }
  },
  "destinations": [
    { "id": "0A1B…0001", "label": "Big Drive", "repoURL": "/Volumes/Big/docs.restic", "isPrimary": true,
      "machines": { "linux-nas": { "repoURL": "/mnt/big/docs.restic" } } },
    { "id": "2C3D…0003", "label": "Scratch HDD", "repoURL": "/Volumes/Scratch/docs", "isPrimary": false,
      "machines": { "linux-nas": { "enabled": false } } }
  ]
}]
```

| | `studio-mac` | `linux-nas` | `old-laptop` |
|---|---|---|---|
| Set runs? | yes | yes | **no** (`disabledForMachine`) |
| `sources` | `/Users/bwh/Documents` | `/srv/data` | — |
| `schedule` | daily 02:30 | daily 04:00 | — |
| Primary `repoURL` | `/Volumes/Big/docs.restic` | `/mnt/big/docs.restic` | — |
| Scratch HDD | used | **dropped** (`disabledForMachine`) | — |

### Worked example 2 — Linux as a mirror/restore target only

A host that stores copies and can restore from them, but has nothing of its own to back up. Every set is disabled there; the machine still reads the same `config.json`, so `restore`, `probe-repo` and `unlock` know every repository — it simply never runs a backup.

```json
"sets": [
  { "id": "…", "name": "Documents", "machines": { "mirror-box": { "enabled": false } }, "…": "…" },
  { "id": "…", "name": "Photos",    "machines": { "mirror-box": { "enabled": false } }, "…": "…" }
]
```

`tick` on `mirror-box` prints one `skipping backup set "…" is disabled on this machine` line per set and exits 0.

**Everything else still works there**, because every repository utility reads the `.addressable` view: `restore --set … --dest …` finds its repository, `probe-repo` reports reachability, `unlock` clears a stale lock, and the app's Restore and Maintenance screens list and measure all of it. Only backing up is off. A host whose `machines` entries also override `repoURL` gets those overrides in both views, so what the Restore browser lists is the same repository the scheduler writes to.

Note the alternative spelling — disabling every *destination* instead — is rejected by invariant 7: it would leave a set that runs with no primary to write to, which is the silent failure the invariant exists to catch.

## Keychain items (see keychain-and-fda.md for access mechanics)

| Item | Service | Account | Value |
|---|---|---|---|
| Repo password | `restic-station` | `<destination UUID lowercased>` | the restic repository password (UTF-8) |
| Secret env | `restic-station` | `<destination UUID lowercased>-env` | JSON object of secret env vars, e.g. `{"AWS_ACCESS_KEY_ID":"…","AWS_SECRET_ACCESS_KEY":"…"}` |

Secret-env item is optional (absent for local/sftp destinations without credentials). Non-secret env (region names, endpoint hints) lives in `Destination.nonSecretEnv` in config.json. When both define the same key, the keychain value wins.

## runs/index.jsonl — one compact line per finished run

```json
{"runId":"20260726T205704Z-backup-6f9619ff","kind":"backup","setId":"6F9619FF-...","destId":"0A1B2C3D-...","status":"success","start":"2026-07-26T20:57:04Z","end":"2026-07-26T20:58:11Z","trigger":"scheduled","snapshotId":"f391ba97c096...","filesNew":3,"filesChanged":1,"dataAdded":67860,"errorSummary":null,"purgeEvidenceDigest":null}
```

`kind`: `backup` | `copy` | `check` | `prune` | `purge` | `restore` | `init`.
A scheduled set run produces **multiple** index lines: one `backup` (primary),
one `purge` per applicable destination whenever active `purgeExcludes` exist
(one per destination whose watermark still has that pattern pending), one
`copy` per attempted secondary (one skipped record if its probe refused, up to three when
snapshots kept arriving, `restic-cli.md` §Copying after a purge),
and one `prune` per repo where retention ran. They share a `groupId` field (=
the backup's runId) so the UI can nest them. A purge whose launch carries
recovery evidence also projects `purgeEvidenceDigest`, a SHA-256 binding over
a versioned, length-framed sequence of its repository config id, exact purge
patterns, and sorted terminal old-to-new snapshot mapping; other and legacy
records encode it as `null`. Audit verification recomputes this digest from
canonical metadata, so changing any recovery field without the independently
published index line is an audit mismatch and cannot authorize a watermark
shortcut. Each append uses a complete-write loop that retries `EINTR`, then
`fsync`s the index (also retrying `EINTR`) before releasing `index.jsonl.lock`;
creation of the first index also syncs the `runs/` directory entry. Before
appending, the writer reads only the final byte in the normal newline-terminated
case. An unterminated corrupt tail triggers a bounded backward scan and is
truncated to the last complete line (or a complete newline-less JSON record is
terminated), so a recovery line cannot be concatenated onto corrupt JSON
without making every normal append reread the full history. Recovery performs
that repair before decoding its index snapshot, so a torn multibyte UTF-8
scalar cannot hide or duplicate the valid prefix. Decoding happens
independently at byte-line boundaries, preserving valid records on either side
of a newline-terminated line with invalid UTF-8. History readers take the last
decodable projection for each run and order runs by canonical start time; an
older repaired record therefore cannot masquerade as the latest run.

## runs/<runId>/metadata.json — `RunMetadata`

Canonical superset of the index data, plus: `pid`, `resticExitCode`, `argvRedacted` (argv with env not included), `stats` (full decoded summary message where applicable), `destructiveAuditContractVersion`, `destructiveLaunchAuthorizedAt`, `auditFailureReason`, the optional two-phase marker `indexPublicationPending`, and `publicationDurabilityContractVersion`. The index's `purgeEvidenceDigest` is recomputed from the canonical source fields rather than duplicated here. A purge launch additionally binds its exact `purgePatterns` and the live restic config id as `purgeRepositoryId`; a successful purge carries `purgeSnapshotRewrites`, a complete launch-time repository generation mapping from every old full snapshot id to its resulting short id. Restic omits per-snapshot output for a selected snapshot that is already a no-op, so that entry maps the old full id to its own unchanged short id; unattributed snapshots receive the same identity representation without entering the destructive argv. An exit-0 rewrite whose modified count and changed mappings cannot establish this complete result is recorded as `repository_outcome_unknown` and blocks another destructive launch. The mapping is an audit record of what a destructive rewrite actually did. It is **not** consumed as authority to advance a watermark: a lost watermark heals by re-running the pending rewrite, which restic reports as a no-op. The recovery fields remain bound into `purgeEvidenceDigest` so terminal evidence stays tamper-evident. Metadata is written once at start (`status: "running"`, no `end`) and atomically rewritten on completion. The temp file is completely written, `fsync`ed, and renamed with `renameat(2)` against a held directory descriptor; the containing directory is then `fsync`ed before success is reported. A newly created run directory is likewise made durable in `runs/` before `begin` returns. On a fresh hierarchy, every newly created `runs/`/data-root ancestor entry and the first pre-existing parent are synced bottom-up before initial run publication, so a later crash cannot lose the entire canonical history path. `begin` also confirms `runs/`, the data root, and its parent when a scheduler setup path created them first. If initial publication fails, removing its fresh directory and discarding a safely unstarted run both sync `runs/` before reporting success; a cleanup sync failure is surfaced as indeterminate instead of claiming a durable rollback.

Purge result prefixes must be unique across the complete mapping. A duplicate
cannot become terminal recovery authority: current output is classified as
`repository_outcome_unknown`, and recovery ignores ambiguous legacy history
and executes the live purge plan.

### Normative destructive-operation audit contract

`runs/<runId>/metadata.json` is the canonical record. `runs/index.jsonl` is a
derived, append-only projection used for history queries; it never overrides
metadata. Reconciliation therefore proceeds **from metadata toward the
index**, never the reverse.

For `prune` (retention or standalone pack reclamation) and `purge`,
"operation started" means the helper has passed secret, executable and
confirmation preflights, persisted `destructiveLaunchAuthorizedAt`, and is
about to hand the exact argv to the process runner. Before that boundary the
run is safely unstarted. The run directory and initial metadata must exist,
`log.txt` must be open, and the exact redacted argv must be persisted in the
same metadata rewrite as the marker before the marker may be written. Failure
of any of those prerequisites refuses process creation. Every successful
metadata publication crosses the crash-durability boundary described above;
those mechanics do not weaken this ordering or the fail-closed launch rule.

New destructive records persist `destructiveAuditContractVersion: 1` in their
initial metadata, making a markerless current-version record affirmative
evidence that launch has not yet been authorized. A markerless `running`
record with a missing or unknown contract version predates that guarantee and
fails closed as an unknown repository outcome until an operator reconciles it.

One machine-wide `locks/destructive-audit.lock` serializes verification,
launch, and terminal audit commit across every set. The helper acquires it
before checking for unresolved evidence and holds it until terminal metadata
and its index projection are committed. This closes the cross-set race in
which two helpers could both pass verification before either recorded an
audit failure. A single manual retention request holds the gate across its
primary and every eligible mirror, so contention cannot turn a partially
applied multi-repository request into an apparent success. A separate
`locks/run-publication.lock` serializes audit scans
with the directory-plus-initial-metadata publication performed by every run,
so a verifier cannot mistake the writer's own mkdir-to-metadata interval for
corruption. It also serializes read-only verifiers; contention between two
scans therefore cannot be mistaken for ownership of the destructive gate. A
terminal metadata rewrite and its index append, including crash recovery,
hold that same publication lock as one verifier-visible transaction. A scan
therefore cannot observe the canonical half of an ordinary finish without
its derived projection. Audit readers snapshot the index bytes and canonical
metadata bytes under the lock, then release it before decoding and comparing
the full history. Publishers wait for that finite snapshot without timing
out; a read-only health scan must never cause a post-operation terminal audit
commit to fail. A failed first metadata write removes the unpublished run
directory before releasing the lock, so it cannot leave permanent
directory-shaped audit wreckage. A running launch marker is considered live
only while the kernel-released
destructive gate is held and its helper PID exists; PID existence alone is
never trusted because PIDs are reusable. For run directories using the current
documented runId format, the operation kind encoded in metadata must match the
independently encoded kind in the directory name before a non-destructive
record may be excluded from this audit scan. Older directories without an
encoded kind remain readable; their fully decoded destructive metadata is
still subject to the same audit rules.

Repository outcome and audit outcome are independent axes:

| Repository outcome | Audit complete | Audit incomplete |
|---|---|---|
| Not started | terminal failed/skipped evidence may be recorded; retry follows the ordinary typed error | infrastructure failure, but no destructive work may have run |
| Known success, warning, or failure | terminal metadata plus exactly one matching index projection; normal policy applies | `operation_completed_audit_failed`; nonzero helper exit, critical health, never automatic retry |
| Unknown after the launch boundary | terminal `auditFailureReason: repository_outcome_unknown` preserves that uncertainty | `operation_completed_audit_failed`; nonzero helper exit, critical health, never automatic retry |

`operationMayHaveRun == false` permits a caller to correct the stated local
prerequisite and submit a fresh request. `operationMayHaveRun == true`
requires the caller to stop: it must not advise or perform an identical
destructive retry. It must surface `operation_completed_audit_failed`, name
the diagnostic run id when available, and require repository inspection plus
run-history reconciliation first. A timeout or lost child after the launch
boundary is conservative: absence of a reported outcome is not proof that no
repository mutation occurred, so terminal metadata retains
`repository_outcome_unknown` even when that terminal record and index append
both succeed.

Reconciliation runs on helper recovery and explicit history repair. It first
requires each decoded metadata `runId` to match the directory being scanned,
before constructing any write path, so misplaced evidence cannot overwrite a
different run's canonical record. It is
idempotent. It may append one missing index projection for terminal canonical
metadata and may convert a dead, still-running non-destructive record to the
existing `failed/interrupted` outcome. If a non-destructive run already has a
stale divergent projection, recovery appends one corrective canonical
projection; logical history takes that last projection without displaying a
duplicate. A dead destructive record carrying a
launch marker must instead retain
`auditFailureReason: launched_without_terminal_metadata`; reconciliation may
index that condition but must not invent a repository result or clear the
critical condition. Only an explicit repair after human inspection may clear
that uncertainty. Repeated reconciliation must neither append duplicates nor
alter an already terminal repository outcome.

Terminal publication is a durable two-phase transaction. Canonical metadata
first commits `indexPublicationPending: true`, the derived line is completely
written and synced under `index.jsonl.lock`, and canonical metadata is then
rewritten with the marker cleared. A crash or surfaced sync error at any point
therefore leaves either running launch evidence, a terminal record whose index
is absent, or a terminal pending marker. Verification treats the pending marker
as `terminal_metadata_missing_index` even when a full but not-yet-confirmed line
is visible. Recovery first commits the pending marker even for legacy terminal
records, repairs an incomplete physical tail before appending, and clears the
marker only after the canonical projection has been synced. Recovery also
fsyncs its existing index snapshot once before accepting matching legacy
projections whose metadata predates the pending marker. A legacy canonical
record without `publicationDurabilityContractVersion` is atomically
republished before a matching pair is accepted; destructive verification
fails closed on that missing marker until recovery completes the upgrade.
Destructive duplicates or divergence remain critical; non-destructive divergence receives
one idempotent corrective projection as described above.

Verification requires every run directory's canonical `metadata.json` to be
readable and decodable. It fails closed on missing or corrupt canonical
evidence instead of skipping the directory. A terminal destructive record is
complete only when the index contains exactly one projection equal to
`metadata.indexEntry`; an absent, duplicate, or divergent projection remains
critical until reconciliation repairs an absent projection. Conversely, a destructive
index projection whose entire canonical run directory is missing reports
`canonical_metadata_missing`; a directory-driven scan must never silently
authorize another destructive launch after that loss.

`status --json` exposes unresolved entries in `auditFailures`, each with
`code: "operation_completed_audit_failed"` and `retryable: false`, and reports
global `health: "critical"`. New destructive launches are refused while any
such entry remains unresolved; read-only inspection and non-destructive
backups remain available. The app re-runs this liveness-sensitive audit check
on its 30-second health cadence because process death releases a flock without
creating a filesystem event.

## state/schedule-state.json

```json
{
  "version": 1,
  "checksum": "<64 lowercase hex SHA-256>",
  "sets": {
    "6F9619FF-...": {
      "lastBackupStart": "2026-07-26T20:57:04Z",
      "lastCheckStart": "2026-07-20T03:00:00Z",
      "checkSliceCursor": 7,
      "appliedPurgeExcludes": {
        "0A1B2C3D-...": ["DerivedData"]
      }
    }
  }
}
```

The checksum covers the canonical sorted-key encoding of the logical
`{"sets": ...}` payload, not the envelope's textual field order. The UUIDs
and checksum above are abbreviated for readability. A successful mutation is
acknowledged only after the new file and its directory entry cross the crash-
durability boundary.

`state/schedule-state.version-1` is the owner-only monotonic migration marker.
It is durably published before the first version-1 envelope. While the
canonical file exists, the marker makes an unversioned document a detected
downgrade rather than legacy input; conversely, a versioned document without
the marker fails closed. Both marker and canonical temp inodes are descriptor-
`fchmod`ed and verified as owner-owned regular files with mode `0600` before
publication, independent of the invoking process's umask. The marker is
validated even when the canonical file is absent: a missing or valid marker
with no envelope is the recoverable pre-publication state, while an unsafe or
unreadable marker is corrupt state and fails health/mutations closed. A
lock-free reader that observes the marker/document mismatch possible during the first migration
reacquires `schedule-state.lock` and rereads both files as one stable
generation; it never quarantines that healthy publication window. A crash
between marker and envelope publication can require explicit recovery, but
cannot silently discard checksum protection.

`lastBackupStart` is the *start* time of the last **attempted** scheduled backup (success or failure) — due-computation keys off attempts, so a failing set retries at its next slot, not every tick. Manual runs also update it (a manual backup satisfies the schedule). `checkSliceCursor` is the `n` most recently used in `--read-data-subset=n/t`. `appliedPurgeExcludes` records, per destination UUID, only patterns whose `rewrite --forget` child succeeded — or, for a destination whose repository is observed empty during the all-destination planning pass, whose plan had nothing to rewrite. Removing a pattern never removes it from this historical watermark. It narrows **both** manual and scheduled apply: a scheduled backup purges only the patterns this destination's watermark does not already record, and skips the purge phase once every active pattern is recorded. That is sound because a purge pattern is also a forward backup exclude (`BackupSet.effectiveBackupExcludes`), so an applied rule cannot reappear in a snapshot this host writes later; see `docs/scheduling.md` §Purge-exclusion ordering for the multi-host case it deliberately does not chase. The watermark is never inferred from historical run records — a lost one is re-established by re-running the pending rewrite, which restic reports as a no-op. Reads and prospective writes share the same 64 MiB encoded-document limit. The complete v1 envelope is encoded and size-checked before either the monotonic migration marker or canonical document is published, so upgrading a near-limit legacy document cannot strand it behind a marker that makes the unchanged legacy bytes look downgraded.

An absent file is a new, empty schedule. Before the monotonic marker exists, a
legacy unversioned document remains readable and is upgraded to version 1 on
its next mutation. After migration, stripping `version` and `checksum` is a
recovery failure rather than a route back to unchecked legacy decoding. Everything else
fails closed: malformed JSON or UUID keys, a checksum mismatch, an unsupported
version, missing/unsafe migration evidence, an oversized document, an I/O
error, a symlink, FIFO, or another non-regular or
foreign-owned canonical file. Readable untrusted bytes are copied exactly to
`schedule-state.corrupt-<sha256>.json`; the canonical file remains untouched
as the sentinel that prevents an accidental empty-state rewrite. Repeated
reads reuse the same content-addressed recovery copy. If recovery-copy
publication fails, a long-lived watcher remembers the canonical byte
fingerprint and does not retry that write for events generated by its own temp
inode; changed canonical bytes receive a new fingerprint and a fresh attempt.
An explicit app reload clears only this event-feedback suppression and retries
the same content-addressed recovery copy, so repaired permissions, quota, or
free space take effect without an app restart.

Recovery is deliberately an operator action: stop Restic Station's scheduler
and any manual run, inspect the canonical and recovery-copy bytes, then replace
the canonical path with a valid document that preserves every trustworthy
timestamp, cursor, and purge watermark. Run `restic-station-helper status
--json` before restarting scheduling. Deleting the canonical file is accepted
only as an explicit decision to discard all of that bookkeeping; it is never
performed automatically. A missing or unsafe migration marker is a two-file
recovery: after verifying the v1 envelope and checksum, recreate the owner-only
marker with exact bytes `1\n` and mode `0600`, or restore both files from a
trusted copy. Replacing only the canonical JSON cannot repair marker damage.
Marker safety is classified before canonical version compatibility, so a
newer-version document cannot hide a missing or unsafe marker that also needs
operator repair.

A **permission** defect is classified separately. `state/`, the canonical
document, and the marker each fail closed when another uid could write them —
the marker also when another uid could merely read it — and the refusal names
the offending path and the shell-quoted `chmod` that repairs it (`700` for the
directory, `600` for either file).

Repairing the mode is not the same as trusting the bytes, and the guidance
splits on which path was exposed. The **marker** holds only `1\n`: it carries no
schedule or purge state and cannot alter any, so a widened marker — writable or
merely readable — is repaired on its own and never implicates the canonical
document. Sending an operator to replace that document for a two-byte file
would discard trustworthy bookkeeping. The **canonical document** and **`state/`**
are refused only for *write* exposure, so reaching that refusal means another
uid could have written the document, directly or by swapping it through the
directory. There `chmod` closes the exposure but proves nothing about what is
already on disk: the envelope checksum is unkeyed, so a forged
`appliedPurgeExcludes` verifies, and a fabricated watermark suppresses a
required rewrite. That case keeps the inspect-and-replace guidance.

That refusal is also reached before it can be erased. Setup runs before the
safety-authoritative read, so it refuses a group/world-writable `state/` rather
than repairing it, and it no longer auto-tightens a pre-existing mode at all —
a refusal cannot be atomic with a later `fchmodat`, so repairing would leave an
interval in which a widen lands after the check and is erased by the chmod. The
refusal is made **on the descriptor in hand**, inside
`FileLock.ensureDirectory`, not on a pathname check by the caller. Because a
scheduled tick exits at that call, the failure also carries the trusted-copy
guidance the reader below would have given.

A `state/` that others can write but this user cannot read (`0333`) fails the
`O_RDONLY` open before the mode check runs, so it is diagnosed by pathname and
still reported as the directory-mode refusal rather than a bare I/O error —
unless it is also foreign-owned, which outranks mode exactly as it does on the
descriptor path, since `chmod` is not advice that user can act on. A canonical
document that denies the owner read while granting another uid write (`0220`)
and a marker that denies the owner read while granting group/world access
(`0066`) are diagnosed the same way, but descriptor-relative (`fstatat` through the retained
`state/` descriptor), so it keeps the marker-only recovery instead of reaching
the two-file branch that would risk the canonical document. The
directory descriptor cannot instead be opened `O_PATH`/`O_SEARCH` as lock
parents are: it is also the fsync target for durable publication, and Linux
rejects `fsync(2)` on an `O_PATH` descriptor.

### State-path permission invariants

Four conditions, in the spirit of `docs/scheduling.md` §Purge safety
invariants. They exist because the permission handling above was derived one
review round at a time, each fix creating the next finding; a change that
cannot violate one of these is bookkeeping, not danger.

1. **Nothing another uid could write is trusted.** Any path under `state/`
   that is group- or world-writable is refused before its contents are read,
   at both the setup and read boundaries.
2. **The refusal binds to the inode consumed**, not to a pathname, wherever a
   descriptor can be obtained — and it must not be separated from its use by a
   repair. Nothing that could erase the evidence may run between the two,
   which is why an existing `state/` mode is never repaired automatically:
   narrowing that interval is not the same as removing it.
3. **Guidance names only the subject actually exposed.** A two-byte marker
   defect must never send an operator at the canonical document, and a
   foreign-owned path must never be reported as an owner-fixable mode.
4. **Repairing a mode is never evidence the bytes are trustworthy.** The
   envelope checksum is unkeyed, so a forged watermark verifies; wherever a
   write exposure is refused, the guidance says so — including at whichever
   boundary the caller actually exits from.

## state/repo-status-<destId>.json

```json
{
  "destId": "1B2C3D4E-...",
  "reachable": false,
  "probedAt": "2026-07-26T20:57:10Z",
  "lastSyncedAt": "2026-07-12T02:31:00Z",
  "missedCopyReason": null,
  "lastError": null,
  "attention": null,
  "attentionSince": null
}
```

`missedCopyReason` is a fixed message for a skipped mirror probe or null. Older records lack this field. Reachability changes only the probe result. A successful sync clears the missed copy reason.

`lastSyncedAt` for a secondary is the last confirmed sync, including a manual retry that proved the mirror already held every eligible snapshot. A copy limited to a purge's own snapshots does not count, nor does one that left some behind (`restic-cli.md` §Copying after a purge). For the primary = end of last successful `backup`. Staleness (UI + menubar warning): `now − lastSyncedAt > stalenessWarningDays`. These times are for display only. A clock change, a copied state directory or a change made outside the app can make them wrong, so they are never evidence that a mirror may be pruned (#111).

`attention` is the latest probe's typed reason a human must act (`RepoProbeResult.needsAttention`, the same values as §state/secret-attention's `attention`), or `null` when that probe answered anything else: reachable, offline, or a restic error. `attentionSince` is when it was first seen and is kept while it stays the same. Every probe writer goes through `RepoStatus.record(probe:at:)`: the engine's probes, the tick's 30-minute reprobe, `probe-repo`, and a successful `backup`, `copy` or `init`, which count as a reachable probe. The one other writer is the runner's own refusal of a repository with online-only files, which sets `cloud_repository_not_hydrated` with `RepoStatus.note(attention:at:)`, along with `reachable: false` and `lastError`, and leaves `probedAt` alone because it was not a probe. An unknown `attention` value, from a newer build, reads as `null` rather than failing the record. **Set health reads only `cloud_repository_not_hydrated` from this field (#180):** a local repository in iCloud Drive or a File Provider folder with online-only files. It shows as that destination's attention, worded "not downloaded", unless the destination also has a secret-attention record, which wins. Unlike a secret problem it has no pre-flight to clear it, so the next probe that finds every file local clears it, at the latest on the tick's 30-minute reprobe. The secret values the probe also reports are not projected: `state/secret-attention`, which the secret pre-flight keeps true, owns them.

## state/current-run-<setId>.json (live progress; deleted when the run group finishes)

```json
{
  "runId": "20260726T205704Z-backup-6f9619ff",
  "kind": "backup",
  "phase": "backing-up-primary",
  "percentDone": 0.42,
  "bytesDone": 1234567,
  "totalBytes": 987654321,
  "filesDone": 120,
  "totalFiles": 4000,
  "currentFiles": ["/Users/user/proj/big.dat"],
  "heartbeatAt": "2026-07-26T20:57:29Z",
  "heartbeatUptime": 84721.4,
  "updatedAt": "2026-07-26T20:57:30Z"
}
```

`phase`: `probing` | `backing-up-primary` | `purging-<destId>` | `copying-<destId>` | `retention` | `checking`.

**Presence does not mean "running".** The file is deleted by a `defer` at the
end of every run, so a `SIGKILL`, an OOM kill or a power cut leaves it behind
permanently. Because `AppHealth.running` outranks `.warning`, an
unconditionally-trusted leftover pins a machine green forever: menu bar blue,
`status` exit 0, no backups. Every reader therefore checks whether the run is
still alive before treating it as in flight —
`RunStore.liveness(ofCurrentRun:)`, which reads the run's own
`runs/<runId>/metadata.json`, verifies the pid with `kill(pid, 0)`, and checks
the independent heartbeat. A missing process is **abandoned**; a present
process whose heartbeat is more than five minutes old is **stalled**. Both
report `needsAttention` and `isRunning: false`. An abandoned file can be
cleared; a stalled run still owns the set lock, so status names its log for
diagnosis instead of suggesting deletion.

**The pid alone decides it — deliberately not the recorded `status` as well.**
A set run is several child runs under one `current-run` file: `performChild`
calls `RunStore.finish` (moving that child's metadata off `running`) while the
file is cleared only by the set-level `defer`, and the next child's phase
marker rewrites it moments later. Requiring `status == running` reported that
entirely normal interval as wreckage and exited 1 on a healthy host mid-backup.
A missing run directory is still abandonment: `begin(...)` writes
`metadata.json` before the first progress write, so a `current-run` pointing at
a run this data directory has no record of describes nothing.

Liveness is deliberately **not** a staleness rule on `updatedAt`. Progress is written only
when restic emits a `status` line (throttled), and some phases legitimately
emit nothing for hours — a `check --read-data` on a large repository writes
one phase marker and then goes quiet. The helper therefore writes
`heartbeatAt` and `heartbeatUptime` every 30 seconds independently of progress.
The uptime value ages only while the machine is awake, so normal sleep cannot
create a false stall; `updatedAt` remains the timestamp of visible progress.
Files written by older releases have no heartbeat and retain pid-only behavior.

The tick clears it: `recoverInterrupted()` returns the `setId` alongside the
`runId` precisely so step 3 can delete the matching progress file, guarded on
`runId` so a *newer* run for the same set is never touched.

## state/fda-check.json

```json
{ "checkedAt": "2026-07-26T20:57:00Z", "hasFullDiskAccess": true, "probedPath": "~/Library/Safari", "context": "launchd" }
```

**macOS only, and absence is meaningful.** The file is written only by the macOS `fda-check` probe; on other platforms the subcommand writes nothing at all. An absent file means "not applicable / not yet known", **never** "denied" — see `keychain-and-fda.md` §2 for the normative rule and `HealthDerivation.fullDiskAccessDenied(from:)` for its single implementation.

## state/secret-attention-<destId>.json

`{ destId, setId, attention, detail, detectedAt }` — the engine's secret pre-flight found a reason this destination's secrets cannot be produced that will not clear on its own (#95): `attention` is `secret_not_configured` (nothing stored; run `secret set`) or `secret_store_unusable` (the store, or the destination's secret-environment blob, refuses to be read; `detail` is the store's own refusal, naming the repair — never a secret). Written instead of a run record when a scheduled backup or check is refused, so the set needs attention immediately and says why, with no first-backup grace; `detectedAt` is when the condition was first seen and is kept across ticks. Removed by the next pre-flight for this destination that succeeds. Transient conditions (a locked keychain before login) never write it. Read by `HealthDerivation` for the destinations of the set it names; a record for a destination no longer in that set is ignored. A missing or undecodable file reads as no problem.

## state/config-migration.json

The last schema migration **this host** wrote to `config.json` (#161): `{ fromVersion, toVersion, migratedAt, process, machineId, acknowledgedAt }`. Written by `ConfigStore` right **before** it raises the file's version, by a migration or by a save, in whichever process does it (a scheduled tick, a CLI command, `config upgrade`, or the app after its confirmation). While `acknowledgedAt` is `null` it is a warning in `HealthDerivation` — app health, the menu bar, and `status` (exit 1, `configMigration`) — because the hosts left behind stop backing up and cannot report it themselves. `config acknowledge-migration`, or **They're Upgraded** in the app, sets `acknowledgedAt`, and sets `toVersion` to the version the file has then. It is a notice, not an input to any decision: a missing or undecodable file reads as no record.

- **How long it holds.** The hosts it is about read up to `fromVersion`, so it holds while the file is above that version. The warning, `status` and the app name the version the file has **now**, not the stored `toVersion`: a file raised from v4 to v6 and since written as v5 still stops hosts that read only v4, and they need a build that reads v5. An acknowledgement is of that version, so it is what is stored and reported from then on. Once the file is back at `fromVersion` or below, the record is neither a warning nor reported, and there is nothing to acknowledge.
- **A later raise replaces it.** While it is unacknowledged, the new record keeps the lower `fromVersion`, so the hosts it was about are not forgotten.
- **What an acknowledgement covers.** It is made under `locks/config.lock`, like every write of this record, so it cannot replace a warning that another process is just raising. It covers only the warning the app was showing, or the one there was when the command started: one that has been replaced since, or names a newer version, stays, and the app or the command says so (`operation_not_allowed`). While another process holds the lock nothing is acknowledged; the command waits up to 10 seconds first and then fails with `operation_timed_out`.
- **Why before.** A crash between the two writes then leaves a record that says nothing, because the file is still at `fromVersion`. The other order would leave a raised file that nothing warns about, and no later load would raise it again. It is written durably for the same reason (`DurableFile`). When the file is known not to have changed after all, the previous record is put back. A record that cannot be written is reported on stderr and does not stop the change.
- **Limit.** Builds up to v0.1.4, and builds from `main` that wrote v6, write it after the file and overwrite an unacknowledged one.

## Versioning & migration

**A config is written at the lowest schema version that covers what is in it.** Installing an update therefore never changes the shared file, and a host on an older release keeps working until someone uses a feature that release cannot read. `AppConfig.requiredVersion` is the one place that computes the version, and every save stamps it (`ConfigStore.asWritten`). The version a build reads and the version it writes are separate:

| | Now | Meaning |
|---|---|---|
| `AppConfig.baselineVersion` | **5** | What every config is written at unless its contents need a newer version. |
| `AppConfig.newestReadableVersion` | **6** | The newest version this build reads. |
| `AppConfig.retiredVersions` | **6** | Read, never written, never reused (§Version 6 is retired). |

Loader behavior:

- **Above the newest readable version:** refuse with a clear error ("config written by a newer Restic Station"). The file is not touched.
- **Below the baseline version:** run the in-code migration chain, then persist (a migrating load), or convert in memory without persisting (an inspecting load, #191; see §Who migrates).
- **In between:** use it as it is. Loading rewrites nothing, whether by a tick, a command or the app.

A **save** that changes the version of the file on disk first copies the replaced bytes to `config.v<N>.backup.json`, as a migration does, and is refused with the file untouched if it cannot. If that name already holds other bytes, including part of this file from a write a crash cut short, the copy goes to `config.v<N>.backup-2.json` and so on; nothing is overwritten. The copy matters because a save drops keys this build does not know (§Unknown keys). When the version goes **up**, the save also records the fleet warning (§state/config-migration.json). When it goes down, no other host needs anything: a build that reads a version reads the ones below it.

**Adding a version for a feature.** The next one is **7**. Raise `newestReadableVersion`, return 7 from `requiredVersion` only for a config that uses the feature, and make `validate()` refuse the feature's keys in a file below 7. Turning the feature on is then the moment older hosts stop, so its UI and CLI must say so before saving. `ConfigVersionTests` covers this path with a made-up feature.

### Unknown keys

Decoding ignores a key this build does not know, at any readable version, and the next save drops it. In a v5 file that is an ordinary edit with no backup, as in every release so far. Anything an older host must not drop therefore needs a newer version, which that host refuses to load. A v6 file from a `main` build can carry `syncFolders`: it is ignored, and the save that writes the file as v5 keeps the original in `config.v6.backup.json`.

### Other versioned files

Regenerable state/run caches carry no version field and tolerate decode failure. The exception is `state/schedule-state.json`, whose current envelope version is **1** and whose checksum protects destructive purge bookkeeping. Legacy unversioned schedule state is accepted only before `state/schedule-state.version-1` is durably published and is upgraded on mutation; malformed, downgraded, tampered, or newer-version state is preserved and makes schedule mutations, `status`, and the app fail unhealthy until explicit recovery. `machine.json` versions independently (`MachineConfig.currentVersion`, currently 1).

### v1 → v2

The schema change needs no data change: an absent `machines` key already means "runs everywhere", so a v1 config *is* a valid v2 config once the version number is bumped. Exactly one value moves.

### v2 → v3

`purgeExcludes` is a second exclusion list. An absent or explicit `null` key decodes as `[]`, preserving the pre-v3 behavior of not marking anything for purge. Every saved v3 config writes the key, including when empty.

### v3 → v4

`onlineOnlyFiles` says what `backup` does with online-only cloud files — iCloud Drive or File Provider placeholders whose contents are not on the Mac — under a source in `~/Library/Mobile Documents` or `~/Library/CloudStorage`: `"skip"` passes `--exclude-cloud-files` (restic 0.19 or newer) so they are left out of the snapshot, `"download"` lets restic read them, which makes the provider download each one. Only that set's `backup` is allowed to download, and only when its primary repository is not itself in cloud storage. Every other restic process is refused online-only files by the kernel (`docs/restic-cli.md` §Online-only files are refused at the kernel, #156). An absent or explicit `null` key decodes as `"skip"`.

This is the first step that does **not** preserve the older behavior: a v3 build let restic download them. That is deliberate — an unattended backup that silently pulls a cloud library down to a small disk is the failure this key exists to prevent — and a set that needs every file in its snapshots opts back in with `"download"`, or keeps the folder available offline in the provider. It changes nothing for a set with no cloud-synced source. As with v3, a v3 build refuses a v4 config (§Loader behavior), so hosts sharing a config upgrade together.

### v4 → v5

`usesGlobalExcludes` says whether a set applies this host's global exclusion list (§global-excludes.json). An absent or explicit `null` key decodes as `true`.

Like v3 → v4 and unlike the steps before it, that does **not** preserve the older behavior: a v4 build had no global exclusion list at all, so every set gains one at migration. It is deliberate — the list exists precisely so a cache directory does not have to be named in every set on every machine — and a set that must keep archiving build output sets `"usesGlobalExcludes": false`. What actually changes on a given host is visible before it runs: `excludes show` prints the resolved pattern list, and every backup log records how many patterns applied. As with v3 and v4, a v4 build refuses a v5 config (§Loader behavior), so hosts sharing a config upgrade together.

### Version 6 is retired

Version 6 existed only for folder sync, which was removed before any release.
It has exactly the v5 fields. Builds from `main` made in the meantime wrote it,
so it stays readable, but no build writes it again and the number is never
reused.

- Loading a v6 file rewrites nothing, and backups run as normal.
- The next save writes it as v5 and keeps the v6 bytes in
  `config.v6.backup.json`. `config upgrade` does the same without an edit, and
  `config export` and `config import` write v5.
- `config validate` and `status` carry a note that names `config upgrade`. It is
  not a warning and does not change health or the exit code.
- Until then hosts on v0.1.4 or older still refuse the file and do not back
  up. Run `config upgrade` once on any updated host to let them back in.
- A `main` build that still runs somewhere turns v5 back into v6 on its next
  tick. Update or stop those first.

### How `config.json` and `machine.json` are written

Every write is atomic for readers **and** crash-durable (#159, `DurableFile`): the bytes go to a temp file beside the target (`O_NOFOLLOW`, so a symlink planted there is refused rather than written through), the temp file is `fsync`ed, `rename(2)` installs it (on Darwin, the compare-and-swap save's `RENAME_SWAP`), and then the containing directory is `fsync`ed. A failure before the rename is an error and leaves the old file in place. **After the rename nothing throws**: the new file is live, so a directory sync that fails there is reported on stderr and the write counts as done — every caller's "the write failed" means "the old file is still there", and a third, possibly-committed outcome was a source of wrong rollbacks (#165 review). The migration backup is the exception, because it licenses overwriting the source: one whose directory cannot be synced is removed and counts as not written, and an existing backup's directory is synced before the backup is relied on.

### Who migrates, and who is told (#161)

A migration is a fleet event, so it is never silent, but who performs it differs by process:

- **The helper's writing commands** (scheduled ticks, `run-set`, `restore`, CLI edits, and every other command classed above `localStateWrite` in `capabilities`) keep migrating and persisting on load, as described below. Every persisted migration prints the fleet warning to stderr (the terminal for a CLI command, the log for a tick) and writes `state/config-migration.json`. "Older" here and below means below the baseline version; a retired v6 file is not migrated by any of them.
- **The helper's inspecting commands** (`readOnly` and `localStateWrite`: `status`, `config validate`/`show`/`export`, `sets list`, `secret list`, `timer status`, `probe-repo`, the previews and the repository views) never write the migration (#191). `ConfigStore.inspect()` validates the file at its own version, then converts it to the version a migration would write, in memory. Each step so far is a pure version bump, so the result is what a migrating load would return, except that a deprecated top-level `resticPath` stays where it is and is still read as the fallback. Nothing is written: no `config.json`, migration backup, `machine.json` or migration record. `config validate` adds a warning, and `status` reports `pendingConfigMigration`. `config export` refuses an older file and names `config upgrade`: a portable export needs the migration's `resticPath` move, which inspecting cannot make. Looking at a shared config is never the fleet event. Any command above `localStateWrite` is, `restore` and `unlock` included, and so is the next scheduled tick.
- **`config upgrade`** is the explicit form: migrate now, report `fromVersion`/`toVersion`/`backupFile`, print the warning. It also writes a retired v6 file as v5, with no warning because no other host has to change for that. A no-op on a file already at the version its contents require; a rewrite that could not be written is an error, not a success. Of several at once on one host, one writes the file and the others succeed as no-ops.
- **The app** never rewrites an older-schema file without asking. It reads it as it is (no lock, no migration), keeps settings read-only, and shows **Upgrade…**; only the confirmed upgrade runs the migrating load. Because the helper still migrates on its own, the app may find the file already upgraded — the migration record is what then tells the user.

### Persistence and backups

`ConfigStore` performs a **single jump** from the file's source version to the version its contents require; it does not write one intermediate config or backup per version crossed. A v1 file loaded by a v5 build therefore produces only `config.v1.backup.json`, because no v2 file ever existed on that host.

For a file below the baseline version, `ConfigStore.load()`:

1. Adds **no** `machines` keys.
2. If `config.json` has a `resticPath` and `machine.json` has none, moves it into `machine.json` and clears the deprecated field. If `machine.json` already has one, that one wins and the deprecated field is still cleared. If the write fails, `resticPath` is left in `config.json`, where it still works as the documented fallback.
3. Copies the untouched source bytes to **`config.v<source-version>.backup.json`**, beside `config.json`, with `O_EXCL` — **never** overwriting an existing backup, so a second migration cannot clobber the source's copy (or a copy the user put there by hand). An existing file counts as this backup only if it holds the same bytes; otherwise the copy goes to `config.v<source-version>.backup-2.json` and so on, and `config upgrade` reports the name used. The backup and its directory are `fsync`ed before step 4; a backup that cannot be synced counts as not written.
4. Only if that backup exists, writes the migrated config atomically and durably.
5. Sets `version: 5` and returns.

Migration is **idempotent**: the second load sees `version: 5` and does nothing. Every persistence step is best-effort — a data directory that cannot be written must not stop the helper from running backups, and the migration is a pure function of the file, so an unwritten migration simply reruns next load. What is *not* best-effort is the ordering: **the source file is never overwritten unless a backup of it exists.**

A v1 config that fails `validate()` at its own version is a hard error: it produces no backup file and no rewritten `config.json`.

The net effect on an existing single-machine install is that `"version": 1` becomes `"version": 5`, `"resticPath"` becomes `null`, `"purgeExcludes"` becomes `[]`, `"onlineOnlyFiles"` becomes `"skip"`, `"usesGlobalExcludes"` becomes `true`, and everything the engine acts on — sources, destinations, schedules, retention, the effective restic binary — is unchanged, with two exceptions stated in §v3 → v4 and §v4 → v5: online-only files under a cloud-synced source are skipped rather than downloaded, and the global exclusion list now applies.

## Headless CLI `--json` shapes (T27)

The `--json` commands are listed in `cli-json.md`'s command matrix; **`cli-json.md` holds the command matrix, the envelope, the error taxonomy and the versioning policy**, and is the normative document for all of it. This section documents the *payload shapes* those commands put in `data`, because they are made of the same types the state files are.

This is documented **as an interface**, not as debug output: a script that pipes one of these into `jq` today must keep working across releases the same way `runs/index.jsonl` does. The conventions from the preamble apply identically — `.sortedKeys` + `.prettyPrinted`, ISO 8601 dates with fractional seconds, every optional field encoded as explicit `null` rather than omitted (`ConfigStore.makeEncoder()`, reused verbatim by the CLI's `CLIJSON.print(_:)`).

**Every payload below is the `data` value, not the whole document.** `CLIJSON.print` wraps it:

```json
{ "schemaVersion": 1, "ok": true, "data": { … the shapes in this section … } }
```

So `status --json | jq '.data.health'`, not `.health`. See `cli-json.md` §Migrating from the unwrapped shape — this changed, and the old bare form is gone.

Every `--json` mode writes *only* JSON to stdout; diagnostics go to stderr. `runs list --json` and `runs show --json` reuse `RunIndexEntry` and `RunMetadata` verbatim (§runs/index.jsonl, §runs/\<runId\>/metadata.json above) — no separate shape to document.

### `config show --json` / the "effective plan" section of `config validate`

Both commands build the identical report (`EffectiveConfigReport`, `Helper/Sources/EffectiveConfigReport.swift`) from **both** resolution views: `.addressable` supplies every set and destination this machine can address (nothing dropped), `.scheduling` supplies `enabledHere` and the `excludedHere` list with reasons. Building the report from the addressable view is what guarantees a set excluded here is still *shown*, marked as excluded, rather than silently missing — reading only the scheduling view would defeat the entire anti-silent-failure point of `config validate`.

```json
{
  "machineId": "studio-mac",
  "version": 5,
  "resticPath": null,
  "sets": [
    {
      "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
      "name": "Projects",
      "enabledHere": true,
      "sources": ["/Users/user/proj"],
      "excludes": ["node_modules"],
      "purgeExcludes": [],
      "onlineOnlyFiles": "skip",
      "usesGlobalExcludes": true,
      "schedule": { "kind": "daily", "hour": 2, "minute": 30 },
      "retention": null,
      "checkPolicy": null,
      "stalenessWarningDays": 14,
      "destinations": [
        {
          "id": "0A1B2C3D-...-PRIMARY",
          "label": "iCloud",
          "repoURL": "/Users/user/.../proj.restic",
          "isPrimary": true,
          "nonSecretEnv": {},
          "enabledHere": true
        }
      ]
    }
  ],
  "excludedHere": [
    {
      "subject": "backupSet",
      "setId": "6F9619FF-...",
      "id": "6F9619FF-...",
      "name": "Photos",
      "reason": "disabledForMachine",
      "description": "backup set \"Photos\" is disabled on this machine"
    }
  ]
}
```

`excludedHere[].reason` is one of `ResolvedOmission.Reason`'s three raw cases (`disabledForMachine` | `noEnabledDestinations` | `noSources`); `description` is the same one-line prose `tick` prints for the same omission, included so a `--json` consumer never has to re-derive it from `reason` + `name`. `excludedHere[].subject` is `"backupSet"` or `"destination"`; for a destination, `setId` names the owning set and `id` the destination.

### `excludes show --json`

This host's global exclusion list (§global-excludes.json). Host-local — `--machine` is deliberately not accepted, because the file it reports lives on the machine running the command and describing another host's list would be a guess.

```json
{
  "path": "/Users/user/Library/Application Support/ResticStation/global-excludes.json",
  "exists": false,
  "enabled": true,
  "excludeCaches": true,
  "excludeLargerThan": null,
  "platform": "macOS",
  "catalogVersion": 13,
  "savedCatalogVersion": 13,
  "groups": [
    {
      "id": "browser-caches",
      "title": "Browser caches",
      "summary": "Cached pages, images, compiled scripts and GPU shaders that every browser refetches or rebuilds on demand. …",
      "enabled": true,
      "enabledByDefault": true,
      "patterns": ["Library/Caches/Google/Chrome", "…"],
      "otherPlatformPatternCount": 7
    }
  ],
  "extraPatterns": [],
  "patterns": ["Library/Caches/Google/Chrome", "…", "*.icloud"],
  "cloudPlaceholderPatterns": ["*.icloud"],
  "hostPatterns": []
}
```

`platform` names the scope this report resolved (`"macOS"` or `"linux"`), and `groups[].otherPlatformPatternCount` says how many of a group's patterns this host will never apply — see §Platform scoping. `exists: false` means there is no `global-excludes.json` and every value above is the built-in default. `groups[]` is the whole catalogue this build carries, in catalogue order, each with the decision that applies here (`enabled`) beside the built-in one (`enabledByDefault`). `patterns` at the top level is the resolved catalogue — what every applying backup set receives as case-insensitive `--iexclude`, in argv order — so a script never has to re-derive it from the groups. `cloudPlaceholderPatterns` is the subset of `patterns` a set with `onlineOnlyFiles: "download"` does **not** receive — see §Cloud placeholders. `hostPatterns` is `extraPatterns` as it actually reaches restic: case-sensitive `--exclude`, kept separate precisely so the matching rule is visible (see §How it reaches restic). `savedCatalogVersion` is what the file was last written against, and is `0` for a file written before the key existed; when it is below `catalogVersion`, groups added since then are applying by their own default.

Never a secret: `nonSecretEnv` is exactly `Destination.nonSecretEnv` (never the keychain/secrets.json value), and no field here can hold a repository password.

### `status --json`

Reads recorded state (`state/schedule-state.json`, `state/current-run-*.json`, `state/repo-status-*.json`, `runs/index.jsonl`) and performs the same live locking probe as the app — no restic invocation. A corrupt or unreadable existing schedule-state file is not treated as an empty schedule: `status` returns a structured state-unreadable failure, identifies any exact-byte recovery copy, and leaves the canonical file in place. The lock probe may create dedicated owner-only `health.lock` inodes in `locks/`, `state/`, and `runs/` so it exercises `flock(2)` on each possibly distinct filesystem, and creates then removes a uniquely named scratch inode inside health-only `.health/` directories on all three filesystems to catch quota or full-filesystem failures; it never creates operation locks. Normal operation setup does not create or depend on any health scratch directory. It inspects set locks only for sets in this machine's resolved configuration, so persistent orphaned names do not create false outages. When readable state is available, `health` reuses `HealthDerivation.appHealth` verbatim (`Core/Sources/ResticStationCore/Support/HealthDerivation.swift`), so the CLI and the app's menu bar use the same warning derivation.

It also inspects the platform scheduler: the same `SystemdTimerManager` used by `timer status` on Linux, and `launchctl print gui/$UID/net.herila.ResticStation.helper` on macOS. See `scheduling.md` §`status` and the scheduler. Only a definite `false` contributes a warning; a failed probe reports `healthy: null`.

Five things `status` will **not** do quietly, all of which would make it report healthy for the wrong reason:

- An **unreadable `runs/index.jsonl`** (wrong owner, wrong mode, I/O error) exits non-zero naming the file, instead of reading as "no runs recorded" — which derives to idle, which exits 0. A corrupt or truncated *line* stays survivable: `RunStore.recentRuns` skips it with a warning, as documented above.
- An **unresolved destructive audit failure** reports `critical`, populates `auditFailures`, exits non-zero, and prevents any later destructive launch. It is never flattened into an ordinary failed run whose retry policy is ambiguous.
- An **abandoned `current-run-*.json`** (see §state/current-run) reports `warning` with `abandonedRun` populated and `isRunning: false`, instead of `running`.
- A **stalled run** whose process still exists but has stopped heartbeating reports `warning` with `stalledRun` and `stalledRunLog` populated. It is never offered as safe-to-delete wreckage.
- **Locking that does not work** — `locks/` uncreatable, uninspectable, or unsafe; unsupported `flock(2)`; inability to allocate a fresh lock inode; a production lock file owned by another user; a symlink where one should be — reports `locking.usable: false` and exits non-zero. `locking.scope` is `"set"` with the first detected affected `setId` for damaged set locks, `"administrative"` when only a mutation-only `config.lock` or `secrets.lock` is damaged, and otherwise `"machine"` for a shared operation lock, directory, or filesystem-capability failure. Intrinsic damage confined to a dedicated `health.lock` or `.health/` scratch artifact instead reports `locking.usable: null`, `locking.scope: "diagnostic"`, and exits non-zero: monitoring is inconclusive, but production locks were not proven unusable. A failed `flock(2)` check or fresh-inode allocation remains machine-scoped even when its path is health-only, because production acquisition relies on the same capability. Human output preserves those distinctions and says either configuration changes or one or more sets may be affected rather than understating a simultaneous broader outage. This is probed *live* rather than read from recorded state: the fault it describes is usually the reason nothing could be recorded. Machine-wide faults outrank `running`, because a stale `current-run-*.json` is exactly what such a machine tends to be left holding. See `scheduling.md` §Locking.
- A set whose **first backup was never attempted** reports `firstBackupOverdue: true` after the larger of one schedule period and 24 hours from the later `config.json`/`machine.json` mtime. Missing mtimes disable this condition; a live run, any run history, or `lastBackupStart` proves setup progressed and disables it.

```json
{
  "machineId": "studio-mac",
  "generatedAt": "2026-07-26T20:57:30.000Z",
  "health": "warning",
  "fullDiskAccessDenied": false,
  "locking": {"usable": true, "dataDirectory": "/Users/me/Library/Application Support/ResticStation", "problem": null, "scope": null, "setId": null},
  "scheduler": {"kind": "launchd-agent", "healthy": true, "problems": [], "summaries": []},
  "sets": [
    {
      "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
      "name": "Projects",
      "needsAttention": true,
      "isRunning": false,
      "firstBackupOverdue": false,
      "abandonedRun": null,
      "abandonedRunFile": null,
      "stalledRun": null,
      "stalledRunLog": null,
      "lastBackup": {
        "runId": "20260726T205704Z-backup-6f9619ff",
        "status": "failed",
        "start": "2026-07-26T20:57:04.000Z",
        "end": "2026-07-26T20:58:11.000Z",
        "ageSeconds": 19
      },
      "lastCheck": null,
      "lastPrune": null,
      "currentRun": null,
      "nextDue": "2026-07-27T02:30:00.000Z",
      "destinations": [
        {
          "id": "0A1B2C3D-...-PRIMARY",
          "label": "iCloud",
          "isPrimary": true,
          "reachable": true,
          "stale": false,
          "lastSyncedAt": "2026-07-25T02:31:00.000Z",
          "missedCopyReason": null,
          "lastError": null,
          "secretProblem": null
        }
      ]
    }
  ],
  "auditFailures": [],
  "configMigration": null,
  "pendingConfigMigration": null,
  "notes": [],
  "unattributedRuns": [],
  "excludedHere": []
}
```

`health`: `"idle"` | `"running"` | `"warning"` | `"critical"` (`AppHealth.rawValue`). Exit code: **0** for `idle`/`running`, **1** for `warning`/`critical` — usable directly as a Nagios/Icinga-style check. `critical` is reserved for unresolved destructive audit failures and outranks a concurrently running backup. `auditFailures` is always present; each entry carries `code: "operation_completed_audit_failed"`, the run/set/destination identifiers, the bounded reason enum, and `retryable: false`. `lastBackup`/`lastCheck`/`lastPrune` are `null` before any attempt of that kind; `reachable` is `null` — never `false` — for a destination that has not been probed yet (`state/repo-status-<destId>.json` absent), the same "absent means not yet known, never a definite negative" rule `fda-check.json` uses. `firstBackupOverdue` explains the otherwise-empty warning for a never-attempted set. Each destination's `secretProblem` is `null`, or `{ code, detail, detectedAt }` from `state/secret-attention-<destId>.json` (#95) — `code` is `secret_not_configured` or `secret_store_unusable` — or, failing that, `cloud_repository_not_hydrated` projected from the destination's repo status (§state/repo-status, #180), whose `detail` ends with the download it needs. The text output labels that one `NOT DOWNLOADED` rather than `SECRETS`, and says a primary's backups fail rather than skip. Any of them makes its set `needsAttention` and `health` at least `warning`. `configMigration` is always present: `null` when this host never migrated the shared config or the file is back at `fromVersion` or below (§state/config-migration.json), otherwise `{ fromVersion, toVersion, migratedAt, process, machineId, acknowledged, acknowledgedAt, message }` from `state/config-migration.json`; while `acknowledged` is `false` it makes `health` at least `warning` and the exit code 1. `pendingConfigMigration` is always present: `null` when `config.json` is current or absent, otherwise `{ fromVersion, toVersion, message }` for an older-schema file that `status` read without rewriting (#191). It does not change `health` or the exit code: nothing is wrong yet, but any command above `localStateWrite` (`restore` and `unlock` included) or the next scheduled tick upgrades the file, which is the fleet event. `excludedHere` has the same shape as `config show`'s. `notes` is always present: remarks that change neither `health` nor the exit code, so far only that `config.json` is at a newer schema than its contents need (§Version 6 is retired).

`unattributedRuns` contains any `current-run-<setId>.json` whose set is no longer in this machine's resolved configuration. Each entry carries the missing `setId`, `liveness` (`"live"`, `"stalled"`, or `"abandoned"`), the usual `currentRun` summary, and the exact `currentRunFile`. These runs still determine top-level health and the exit code, so an empty `sets` array never leaves their effect unexplained. Human output names the same run; abandoned entries print a shell-quoted cleanup command, while stalled entries direct the operator to the run log.

### `sets list --json`

One entry per backup set, from the `.addressable` view (an inventory command must list every set this machine knows about, marking each `enabledHere` — never silently omitting an excluded one).

```json
[
  {
    "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
    "name": "Projects",
    "enabledHere": true,
    "sources": ["/Users/user/proj"],
    "destinationCount": 2,
    "schedule": { "kind": "daily", "hour": 2, "minute": 30 }
  }
]
```
