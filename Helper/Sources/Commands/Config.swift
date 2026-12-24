import ArgumentParser
import Foundation
import ResticStationCore

// MARK: - config

/// `config …` — move `config.json` between machines, and inspect what it
/// resolves to for one. The Linux half of "author on the Mac, move the
/// config, verify it, run it" (`docs/tasks/T27` / issue #29).
///
/// **Never touches `machine.json` or a secret.** `config.json` is the file a
/// user syncs or checks into a private repo; `machine.json` is host-local by
/// design (`docs/data-model.md` §machine.json) and no subcommand here reads
/// or writes it except to *display* the current host's identity string.
struct Config: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Move the shared config.json between machines, and inspect what it resolves to "
            + "for one. Never reads or writes machine.json or any secret. Exit 0 ok, 1 error.",
        subcommands: [
            ConfigExport.self, ConfigImport.self, ConfigValidate.self, ConfigShow.self,
            ConfigUpgrade.self, ConfigAcknowledgeMigration.self,
        ]
    )
}

// MARK: - Shared, lightweight loading

/// The minimal context every `config` subcommand needs: `AppPaths`, a
/// `ConfigStore`, and a `StateStore` (for `validate`'s cached-reachability
/// warnings). Deliberately **not** `HelperContext`: entering a config must
/// work before a restic binary has ever been configured, the same reasoning
/// `SecretContext` already applies to the `secret` subcommands.
struct ConfigCLIContext {
    let paths: AppPaths
    let configStore: ConfigStore
    let stateStore: StateStore

    static func make() -> ConfigCLIContext {
        let paths = AppPaths.default()
        return ConfigCLIContext(paths: paths, configStore: ConfigStore(paths: paths), stateStore: StateStore(paths: paths))
    }

    /// Loads `config.json`, or throws a classified failure (per the
    /// T10/T27 exit-code contract: a config that will not load is a hard
    /// error). Still exit 1; `docs/cli-json.md` covers the envelope a
    /// `--json` caller sees instead of the bare sentence.
    ///
    /// Inspecting (#191): its caller, `config show`, is `readOnly`, so an
    /// older schema is converted in memory and the file is left as it is.
    func loadConfig() throws -> AppConfig {
        do {
            return try configStore.load(.inspecting)
        } catch {
            throw CLIFailure.configInvalid(underlying: error)
        }
    }

    /// Resolves the machine id to report/resolve for: `--machine` if given,
    /// else this host's own `machine.json` identity.
    func targetMachineId(machineFlag: String?) throws -> String {
        if let machineFlag {
            try Self.requireValidMachineId(machineFlag)
            return machineFlag
        }
        do {
            return try MachineStore(paths: paths).load().machineId
        } catch {
            throw CLIFailure.machineIdentityUnreadable(
                path: paths.machineFile.path,
                underlying: error
            )
        }
    }

    /// `--machine` accepts any string from ArgumentParser, but a machine id
    /// is a lowercase `[a-z0-9-]` slug (`docs/data-model.md` §machine.json,
    /// pinned by `MachineIdentity.isValid`). An id that is not a well-formed
    /// slug can never equal a `machines` override key, so resolving against
    /// one would silently behave exactly like "no override applies here" —
    /// which for `config validate`/`config show` means a set that is
    /// actually *disabled* on the machine the user meant could be reported
    /// as running, and vice versa. A typo must be a hard error, not a quiet
    /// no-op that happens to fall back to "everywhere" semantics. Every
    /// subcommand accepting `--machine` must call this before resolving.
    static func requireValidMachineId(_ machineId: String) throws {
        guard MachineIdentity.isValid(machineId) else {
            throw CLIFailure.invalidArguments(
                "\"\(machineId)\" is not a valid machine id — machine ids are lowercase [a-z0-9-] slugs "
                    + "(docs/data-model.md §machine.json); check --machine for a typo"
            )
        }
    }
}

// MARK: - config export

struct ConfigExport: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Print config.json to stdout, or write it to --out. Exports the SHARED config "
            + "only — never machine.json, never a secret. \"export my config\" does not mean "
            + "\"export my password\": destination repo URLs and non-secret env travel; repository "
            + "passwords and secret env vars never do (they live in the keychain / secrets.json, "
            + "keyed by destination id, and stay on the machine that has them — use `secret set` "
            + "on the new machine instead). Exit 0 ok, 1 error."
    )

    @Option(name: .long, help: "Write to this path instead of stdout.")
    var out: String?

    /// Why an export of `inspection` is refused, or `nil` to export it.
    ///
    /// An older file is refused (#191). Exporting it portably needs the
    /// migration's one side effect, moving a deprecated top-level
    /// `resticPath` into this host's `machine.json`, and an inspecting
    /// command writes nothing. Without that move, either answer is wrong:
    /// keeping the path makes it a shared fallback on every importer, and
    /// dropping it loses the only path on a host that re-imports its own
    /// export (Codex on #193, both passes). `config upgrade` does the move,
    /// and the export after it is portable.
    static func refusal(for inspection: ConfigInspection) -> String? {
        guard inspection.migrationPending, let from = inspection.onDiskVersion else { return nil }
        let to = inspection.config.version
        return "config.json is schema v\(from), older than this helper's v\(to), and `config export` "
            + "does not upgrade it. Run `restic-station-helper config upgrade` first, then export again. "
            + "The upgrade rewrites the shared config.json, so every machine that shares it must then "
            + "run a Restic Station that reads v\(to), or backups stop there."
    }

    func run() async throws {
        let context = ConfigCLIContext.make()
        let inspection: ConfigInspection
        do {
            inspection = try context.configStore.inspect()
        } catch {
            throw CLIFailure.configInvalid(underlying: error)
        }
        if let refusal = Self.refusal(for: inspection) {
            HelperExit.fail(refusal)
        }
        // At the version a save would write, so an older host can import what
        // it can read: a retired v6 file is exported as v5.
        let config = context.configStore.asWritten(inspection.config)

        let data: Data
        do {
            data = try ConfigStore.makeEncoder().encode(config)
        } catch {
            HelperExit.fail("could not encode configuration: \(error)")
        }

        if let out {
            do {
                try data.write(to: URL(fileURLWithPath: out))
            } catch {
                HelperExit.fail("could not write \(out): \(error)")
            }
            // Human confirmation on stdout, same as `config import`'s
            // "installed"/"backed up" lines — there is no `--json` mode to
            // keep stdout clean for here, since `--out` already redirected
            // the actual export payload to a file.
            print("wrote \(out) — schema v\(config.version), \(config.sets.count) set(s), no secrets included")
        } else {
            // No `--out`: stdout IS the export, so nothing else may share
            // it — matches the `--json` convention even though this isn't
            // spelled `--json` (the output *is* config.json's own bytes).
            StandardStream.write(data, to: .standardOutput)
            StandardStream.write(Data("\n".utf8), to: .standardOutput)
        }
        HelperExit.code(0)
    }
}

// MARK: - config import

struct ConfigImport: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Install a config.json exported from another machine (or re-import this "
            + "machine's own). Validates, migrates an older-schema config if needed (reusing the same "
            + "migration config.json's own loader uses), backs up any config.json already installed "
            + "before overwriting it, and prints a summary of what changed. --dry-run prints the "
            + "summary and installs nothing. Never touches machine.json or a secret. "
            + "Exit 0 ok, 1 error."
    )

    @Argument(help: "Path to the config.json to import.")
    var path: String

    @Flag(name: .long, help: "Print the change summary and exit without writing anything.")
    var dryRun = false

    func run() async throws {
        let context = ConfigCLIContext.make()
        let importURL = URL(fileURLWithPath: path)

        let data: Data
        do {
            data = try Data(contentsOf: importURL)
        } catch {
            HelperExit.fail("could not read \(path): \(error)")
        }

        let decoded: AppConfig
        do {
            decoded = try ConfigStore.makeDecoder().decode(AppConfig.self, from: data)
        } catch {
            HelperExit.fail("\(path) is not a valid config.json: \(error)")
        }

        if decoded.version > AppConfig.newestReadableVersion {
            HelperExit.fail(
                "\(path) was written by a newer Restic Station (version \(decoded.version), "
                    + "this build supports up to \(AppConfig.newestReadableVersion))"
            )
        }

        // A config invalid at its own version is a hard error — matching
        // `ConfigStore.load()`'s rule, it produces no backup and no
        // rewritten config.json (docs/data-model.md §Versioning).
        do {
            try decoded.validate()
        } catch {
            HelperExit.fail("\(path) failed validation: \(error)")
        }

        let needsMigration = decoded.version < AppConfig.baselineVersion
        let existing = Self.loadExistingForDiff(paths: context.paths)
        let newer = Self.newerInstalledVersion(paths: context.paths)
        if let newer {
            print(Self.replacesNewerNote(newer))
        } else if existing == nil {
            print("note: the existing config.json could not be read for a diff; it will still be backed up "
                + "before import.")
        }

        if dryRun {
            // Pure preview: no machine.json touch, no migration-backup
            // write, no config.json backup or install — --dry-run must not
            // write anything at all.
            let migrated = needsMigration ? ConfigStore.previewMigration(decoded) : decoded
            Self.printSummary(
                ConfigDiff.summarize(from: existing ?? AppConfig(), to: migrated), replacesNewer: newer != nil
            )
            print("dry run — nothing written (a migration preview does not simulate moving resticPath into "
                + "machine.json; only a real import does that)")
            HelperExit.code(0)
        }

        let result = Self.performImport(
            decoded: decoded, originalBytes: data, needsMigration: needsMigration, existing: existing, context: context
        )
        Self.printSummary(result.summary, replacesNewer: newer != nil)
        switch result.outcome {
        case .failed(let message):
            HelperExit.fail(message)
        case .installed(let backupPath):
            if let backupPath {
                print("backed up the existing config\(newer.map { " (schema v\($0))" } ?? "") to \(backupPath)")
            }
            print("installed \(context.paths.configFile.path)")
            HelperExit.code(0)
        }
    }

    private static func printSummary(_ summary: ConfigDiff.Summary, replacesNewer: Bool) {
        if summary.isEmpty {
            print(replacesNewer ? "no other changes that this helper can see" : "no changes")
        } else {
            for line in summary.lines {
                print(line)
            }
        }
    }

    // MARK: - The real (non-dry-run) commit, extracted for testability

    struct ImportResult {
        let summary: ConfigDiff.Summary
        let outcome: Outcome

        enum Outcome {
            /// `nil` when there was no pre-existing `config.json` to back up.
            case installed(backupPath: String?)
            case failed(String)
        }
    }

    /// Performs the actual install: backs up any existing `config.json`,
    /// migrates if needed, and saves the result — in that order, so that a
    /// failure at any step leaves **no host-local state changed**, matching
    /// the message the caller reports ("Nothing was installed" must be
    /// true).
    ///
    /// The ordering matters. `migrateToCurrentVersion` can adopt a
    /// deprecated `resticPath` into `machine.json` — a host-local mutation
    /// with a real effect on subsequent helper invocations, entirely
    /// separate from whether `config.json` itself ends up installed. Doing
    /// that migration *before* backing up the existing config, or before
    /// confirming the final `save` succeeds, was the bug this function
    /// exists to fix: a later step could fail, the command would print
    /// "Nothing was installed", and `machine.json` would already disagree
    /// with that claim.
    ///
    /// Two defenses, not one:
    /// 1. The existing `config.json` is backed up **first** — a step that
    ///    touches only the config directory, never `machine.json` — so a
    ///    failure there truly precedes any host-local mutation.
    /// 2. `machine.json`'s state is snapshotted before migration runs, and
    ///    restored (via `savePreservingIdentity`, never `save`) if either
    ///    the migration's own backup-write fails or the final `save` does —
    ///    belt and braces for the one mutation (`resticPath` adoption) that
    ///    can happen before `config.json` is confirmed installed.
    static func performImport(
        decoded: AppConfig,
        originalBytes: Data,
        needsMigration: Bool,
        existing: AppConfig?,
        context: ConfigCLIContext
    ) -> ImportResult {
        func summary(to config: AppConfig) -> ConfigDiff.Summary {
            ConfigDiff.summarize(from: existing ?? AppConfig(), to: config)
        }

        var backupPath: String?
        if FileManager.default.fileExists(atPath: context.paths.configFile.path) {
            let candidate = Self.allocateImportBackupURL(paths: context.paths)
            do {
                try FileManager.default.copyItem(at: context.paths.configFile, to: candidate)
            } catch {
                return ImportResult(
                    summary: summary(to: decoded),
                    outcome: .failed(
                        "could not back up the existing config.json before importing: \(error). "
                            + "Nothing was installed."
                    )
                )
            }
            backupPath = candidate.path
        }

        // Snapshotted *before* migration might mutate machine.json, so any
        // failure from here on can restore exactly what was there.
        let identityStore = MachineStore.persistentIdentity(paths: context.paths)
        let priorMachine = try? identityStore.load()
        func restoreMachineIdentity() {
            guard let priorMachine else { return }
            _ = try? identityStore.savePreservingIdentity(priorMachine)
        }

        let migrated: AppConfig
        if needsMigration {
            let migration = context.configStore.migrateToCurrentVersion(decoded, originalBytes: originalBytes)
            guard migration.backup != nil else {
                restoreMachineIdentity()
                return ImportResult(
                    summary: summary(to: decoded),
                    outcome: .failed(
                        "could not write \(context.paths.configBackupFile(fromVersion: decoded.version).path) — refusing to import without a "
                            + "backup of the version \(decoded.version) file being migrated. Nothing was installed."
                    )
                )
            }
            migrated = migration.config
        } else {
            migrated = decoded
        }

        do {
            try context.configStore.save(migrated)
        } catch {
            restoreMachineIdentity()
            return ImportResult(
                summary: summary(to: migrated),
                outcome: .failed("could not install the imported config: \(error). Nothing was installed.")
            )
        }

        return ImportResult(summary: summary(to: migrated), outcome: .installed(backupPath: backupPath))
    }

    /// The config currently installed, read **without** going through
    /// `ConfigStore.load()` — that method migrates and re-persists a v1
    /// file as a side effect, which a read-only diff must not trigger.
    /// `nil` file → a fresh default config (a legitimate "before" state,
    /// not a failure); an unreadable/corrupt file → `nil`, so the caller
    /// can say so rather than silently diffing against nothing.
    static func loadExistingForDiff(paths: AppPaths) -> AppConfig? {
        guard FileManager.default.fileExists(atPath: paths.configFile.path) else {
            return AppConfig()
        }
        guard let data = try? Data(contentsOf: paths.configFile) else { return nil }
        return try? ConfigStore.makeDecoder().decode(AppConfig.self, from: data)
    }

    /// The version of the installed `config.json` when this build does not
    /// read it. Decoded on its own, because a newer file need not have a
    /// shape ``loadExistingForDiff(paths:)`` can decode, and one it can may
    /// hold keys the diff does not see.
    static func newerInstalledVersion(paths: AppPaths) -> Int? {
        struct Versioned: Decodable { let version: Int }
        guard let data = try? Data(contentsOf: paths.configFile),
              let version = try? ConfigStore.makeDecoder().decode(Versioned.self, from: data).version,
              version > AppConfig.newestReadableVersion
        else { return nil }
        return version
    }

    static func replacesNewerNote(_ version: Int) -> String {
        "note: the installed config.json is at schema v\(version), newer than this helper reads "
            + "(up to v\(AppConfig.newestReadableVersion)). An import replaces it with an older one and drops any "
            + "setting that only the newer schema has. The installed file is backed up first."
    }

    /// `config.import-backup-<UTC timestamp>.json`, colliding candidates
    /// (two imports within the same wall-clock second) disambiguated with a
    /// `-2`, `-3`, ... suffix — the same collision convention
    /// `RunStore.allocateRunId` uses for `runId`.
    static func allocateImportBackupURL(paths: AppPaths, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let base = formatter.string(from: now)

        var candidate = paths.configImportBackupFile(suffix: base)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = paths.configImportBackupFile(suffix: "\(base)-\(suffix)")
            suffix += 1
        }
        return candidate
    }
}

// MARK: - config validate

struct ConfigValidate: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "validate",
        abstract: "Check config.json and report, for one machine: hard errors (exit 1); warnings "
            + "— machines overrides naming a machine this host cannot confirm exists, and "
            + "destinations enabled here that were last probed unreachable; and the effective "
            + "plan — which sets run, with which sources and destinations, on what schedule, and "
            + "which sets/destinations are excluded here and why. Exit 0 ok (even with warnings), "
            + "1 on a hard error."
    )

    @Option(name: .long, help: "Validate as resolved for this machine id, instead of this host's own.")
    var machine: String?

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// `config validate --json`'s shape — see `docs/cli-json.md`.
    ///
    /// `errors` is always empty here: a config that will not load is
    /// reported as a `config_invalid` **error envelope**, not as a success
    /// document with an error list, because that is the same condition every
    /// other `--json` command reports that way. The field exists so the
    /// shape does not change when a future check can find a hard error in a
    /// config that *does* load.
    struct Report: Encodable {
        let machineId: String
        let errors: [String]
        let warnings: [String]
        /// Worth knowing, with nothing wrong on this machine.
        let notes: [String]
        let effective: EffectiveConfigReport
        /// The machine-readable form of the human "nothing will run on this
        /// machine." line — the anti-silent-failure guarantee (T27), which a
        /// caller would otherwise have to notice by counting enabled sets.
        let nothingRunsHere: Bool
    }

    func run() async throws {
        let context = ConfigCLIContext.make()

        // Hard errors first, per the report order above: an unloadable
        // config has no resolvable plan, so there is nothing else to say.
        // Inspecting (#191): validating a config must not be what upgrades
        // it. An older schema is reported as a warning below instead.
        let inspection: ConfigInspection
        do {
            inspection = try context.configStore.inspect()
        } catch {
            // Human mode keeps printing its own `Errors:` block and exiting
            // 1; JSON mode reports the same condition as the shared
            // `config_invalid` envelope so a caller does not need a
            // per-command exception.
            guard !json else { throw CLIFailure.configInvalid(underlying: error) }
            print("Errors:")
            print("  - \(error)")
            HelperExit.code(1)
        }
        if !json {
            print("Errors:")
            print("  (none)")
            print("")
        }
        let config = inspection.config

        // The error is kept, not discarded: `localMachineId` is optional on
        // purpose — with `--machine` given, this host's own identity is only
        // used to widen the `confirmable` set below, and an unreadable one
        // is not fatal there. But when it *is* the answer, the reason it
        // could not be read is the whole failure, and `try?` threw it away.
        var localMachineId: String?
        var localMachineIdError: (any Error)?
        do {
            localMachineId = try MachineStore(paths: context.paths).load().machineId
        } catch {
            localMachineIdError = error
        }
        let targetMachineId: String
        if let machine {
            try ConfigCLIContext.requireValidMachineId(machine)
            targetMachineId = machine
        } else if let localMachineId {
            targetMachineId = localMachineId
        } else {
            // Thrown, not exited: this command promises an envelope in
            // `--json` mode, and exiting here answered a corrupt
            // `machine.json` with an empty stdout and prose on stderr —
            // the one shape the contract exists to remove.
            throw CLIFailure.machineIdentityUnreadable(
                path: context.paths.machineFile.path,
                underlying: localMachineIdError
            )
        }

        let scheduled = config.resolved(for: targetMachineId)
        let addressable = config.addressable(for: targetMachineId)
        let report = EffectiveConfigReport.build(addressable: addressable, scheduled: scheduled)

        var warnings: [String] = []

        if let pending = inspection.pendingMigrationWarning {
            warnings.append(pending)
        }

        // Every `machines` key this config mentions that neither this
        // invocation's target nor this host's own identity can vouch for.
        // Not a fleet-wide check (no such registry exists to query) — see
        // `AppConfig.referencedMachineIds`'s doc comment.
        let confirmable: Set<String> = Set([targetMachineId, localMachineId].compactMap { $0 })
        for referenced in config.referencedMachineIds where !confirmable.contains(referenced) {
            warnings.append(
                "a machines override references \"\(referenced)\", which this host cannot confirm exists — "
                    + "normal in a multi-machine fleet, but if it is a typo, those overrides silently never apply"
            )
        }

        // Destinations enabled here whose last cached probe (state/repo-
        // status-<destId>.json, written by `tick`/`probe-repo`) came back
        // unreachable. Deliberately cached, not a live network probe:
        // `validate` is a fast, offline-safe check.
        for set in report.sets {
            for destination in set.destinations where destination.enabledHere {
                guard let status = context.stateStore.readRepoStatus(destId: destination.id), !status.reachable
                else { continue }
                let detail = status.lastError.map { " (\($0))" } ?? ""
                warnings.append(
                    "destination \"\(destination.label)\" (set \"\(set.name)\") is enabled here but was last "
                        + "probed unreachable\(detail)"
                )
            }
        }

        // This host's global exclusion list. A warning rather than a hard
        // error because `validate` is about `config.json` and may be run
        // with `--machine <other>`, where the file belongs to *this* host
        // and not to the machine being described — but it is worded as the
        // blocker it is, rather than falling back to defaults that may skip
        // more than this host had configured (`docs/data-model.md`
        // §global-excludes.json).
        //
        // Scoped to the sets it actually blocks. `BackupEngine` refuses only
        // a set that uses the list, so a host whose sets all carry
        // `usesGlobalExcludes: false` keeps backing up normally — and
        // telling that operator "every backup refuses" would send them
        // hunting a fleet-wide outage that is not happening. The count is
        // over the sets that run *here*: a set this machine does not back up
        // is not blocked by anything.
        do {
            _ = try GlobalExcludeStore(paths: context.paths).load()
        } catch {
            // Only when `report` describes **this** machine. It was resolved
            // for `targetMachineId`, and `--machine other-host` makes
            // `enabledHere` mean "enabled on that host" — naming its sets,
            // or announcing that nothing here is blocked, would describe a
            // machine whose `global-excludes.json` this is not. The file is
            // always the local one, so when the two identities differ (or
            // the local one could not be read at all) the warning stays
            // deliberately unscoped.
            let describesThisMachine = localMachineId != nil && targetMachineId == localMachineId
            let affected = describesThisMachine
                ? report.sets.filter { $0.enabledHere && $0.usesGlobalExcludes }
                : []
            let scope: String
            if !describesThisMachine {
                scope = "Every backup on the host running this command refuses until it is fixed, "
                    + "except any set with usesGlobalExcludes: false — this plan describes "
                    + "\"\(targetMachineId)\", so it cannot say which of that host's sets those are"
            } else {
                switch affected.count {
                case 0:
                    scope = "No backup here is blocked by it: every set that runs on this machine "
                        + "has usesGlobalExcludes: false"
                case report.sets.filter(\.enabledHere).count:
                    scope = "Every backup on this host refuses to run until it is fixed"
                default:
                    let names = affected.map { "\"\($0.name)\"" }.joined(separator: ", ")
                    scope = "\(affected.count) of the sets that run here refuse to back up until it "
                        + "is fixed (\(names)); the rest have usesGlobalExcludes: false and are "
                        + "unaffected"
                }
            }
            warnings.append(
                "this machine's global exclusion list cannot be read: \(error). \(scope) — "
                    + "see `excludes show`"
            )
        }

        let nothingRunsHere = report.sets.allSatisfy { !$0.enabledHere }
        let notes = [inspection.loweringNote].compactMap { $0 }

        if json {
            CLIJSON.print(
                Report(
                    machineId: targetMachineId,
                    errors: [],
                    warnings: warnings,
                    notes: notes,
                    effective: report,
                    nothingRunsHere: nothingRunsHere
                )
            )
            HelperExit.code(0)
        }

        print("Warnings:")
        if warnings.isEmpty {
            print("  (none)")
        } else {
            for warning in warnings {
                print("  - \(warning)")
            }
        }
        if !notes.isEmpty {
            print("")
            print("Notes:")
            for note in notes {
                print("  - \(note)")
            }
        }
        print("")

        print("Effective plan for machine \"\(targetMachineId)\":")
        for line in report.humanLines() {
            print(line.isEmpty ? "" : "  \(line)")
        }
        if nothingRunsHere {
            print("")
            print("  nothing will run on this machine.")
        }

        HelperExit.code(0)
    }
}

// MARK: - config show

struct ConfigShow: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Print the resolved configuration for one machine — every set and destination "
            + "this machine can address, each marked whether it actually runs/is used here — plus "
            + "what is excluded here and why. --json for scripting; human-readable by default. "
            + "Exit 0 ok, 1 error."
    )

    @Option(name: .long, help: "Show as resolved for this machine id, instead of this host's own.")
    var machine: String?

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    func run() async throws {
        let context = ConfigCLIContext.make()
        let config = try context.loadConfig()
        let targetMachineId = try context.targetMachineId(machineFlag: machine)

        let scheduled = config.resolved(for: targetMachineId)
        let addressable = config.addressable(for: targetMachineId)
        let report = EffectiveConfigReport.build(addressable: addressable, scheduled: scheduled)

        if json {
            CLIJSON.print(report)
        } else {
            print("machine: \(targetMachineId)")
            print("")
            for line in report.humanLines() {
                print(line)
            }
        }
        HelperExit.code(0)
    }
}

// MARK: - config upgrade

/// `config upgrade [--json]` — write `config.json` at the schema this build
/// writes, on purpose, rather than as a side effect of the next load or save
/// (#161). That is usually a migration of an older file. A file at a retired
/// version (v6) is written back at v5, which no load does.
///
/// Every loader still migrates an older file (`docs/data-model.md`
/// §Versioning & migration); this is the explicit form, for a Linux host or
/// an agent that wants to do it at a moment of its choosing and see the
/// fleet consequence. Like every migration it records
/// `state/config-migration.json`, which keeps `status` at warning until
/// `config acknowledge-migration`.
struct ConfigUpgrade: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "upgrade",
        abstract: "Write config.json at this build's schema now (keeping config.v<N>.backup.json), "
            + "and say what every other machine sharing it must do. A no-op when it is already current."
    )

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// `config upgrade --json`'s shape — see `docs/cli-json.md`.
    struct Report: Encodable {
        let fromVersion: Int
        let toVersion: Int
        let migrated: Bool
        /// The copy kept of the file this command replaced, else `null`.
        let backupFile: String?
        /// The fleet warning when the version went up, else `null`: a file
        /// written at a lower version needs nothing of the other machines.
        let message: String?

        private enum CodingKeys: String, CodingKey {
            case fromVersion, toVersion, migrated, backupFile, message
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(fromVersion, forKey: .fromVersion)
            try container.encode(toVersion, forKey: .toVersion)
            try container.encode(migrated, forKey: .migrated)
            try container.encode(backupFile, forKey: .backupFile)
            try container.encode(message, forKey: .message)
        }
    }

    func run() async throws {
        let context = ConfigCLIContext.make()
        let before: Int
        do {
            // Unlocked, non-migrating read of the version as written.
            before = try context.configStore.reconciliationSnapshot().config.version
        } catch {
            throw CLIFailure.configInvalid(underlying: error)
        }

        var replaced: (fromVersion: Int, backup: URL)?
        var lostToAnotherProcess = false
        do {
            replaced = try context.configStore.rewriteAtRequiredVersion()
        } catch ConfigStoreError.writeLockBusy, ConfigStoreError.changedOnDisk {
            // Not a failure when what the other process wrote needs no
            // upgrade, so the file decides below.
            lostToAnotherProcess = true
        } catch {
            throw CLIFailure(
                code: .internalError,
                message: "config.json could not be rewritten from schema v\(before): \(error)"
            )
        }
        let onDisk: AppConfig
        do {
            onDisk = try context.configStore.reconciliationSnapshot().config
        } catch {
            throw CLIFailure.configInvalid(underlying: error)
        }
        let after = onDisk.version
        // `load()` migrates in memory even when it cannot write; an upgrade
        // that did not reach the file is a failure, not a success.
        guard after == context.configStore.asWritten(onDisk).version else {
            throw Self.notUpgraded(version: after, lostToAnotherProcess: lostToAnotherProcess)
        }

        // Not `before`: another process can have migrated the file since, and
        // then this command replaced nothing and has no backup to name.
        let from = replaced?.fromVersion ?? after
        let report = Report(
            fromVersion: from,
            toVersion: after,
            migrated: replaced != nil,
            backupFile: replaced?.backup.path,
            message: from < after ? ConfigMigrationRecord.fleetWarning(from: from, to: after) : nil
        )
        if json {
            CLIJSON.print(report)
        } else if replaced != nil {
            print("\(from < after ? "Upgraded" : "Rewrote") config.json from schema v\(from) to v\(after).")
            print("The previous file is kept at \(report.backupFile ?? "")")
            if let message = report.message {
                print(message)
                print("Once they are, run: restic-station-helper config acknowledge-migration")
            }
        } else {
            print("config.json is already at schema v\(after); nothing to do.")
        }
    }

    /// The file still needs the upgrade. Only when another process was in the
    /// way can the same command succeed later with nobody changing anything.
    static func notUpgraded(version: Int, lostToAnotherProcess: Bool) -> CLIFailure {
        guard lostToAnotherProcess else {
            return CLIFailure(
                code: .internalError,
                message: "config.json is still at schema v\(version): the migrated file could not be written "
                    + "(see the warnings above). Nothing else was changed."
            )
        }
        return CLIFailure(
            code: .operationTimedOut,
            message: "config.json is still at schema v\(version): another process was changing it. Try again."
        )
    }
}

// MARK: - config acknowledge-migration

/// `config acknowledge-migration [--json]` — the operator confirms every
/// machine sharing the config was upgraded, which clears the warning that
/// `state/config-migration.json` raises in `status` and the app.
struct ConfigAcknowledgeMigration: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "acknowledge-migration",
        abstract: "Clear the warning left by the last config.json schema migration on this machine, "
            + "once every machine sharing the config has been upgraded."
    )

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// `config acknowledge-migration --json`'s shape — see `docs/cli-json.md`.
    struct Report: Encodable {
        /// `false` when there was no migration record, or none that still
        /// holds for the version the file has now.
        let hadMigration: Bool
        let fromVersion: Int?
        let toVersion: Int?
        let acknowledgedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case hadMigration, fromVersion, toVersion, acknowledgedAt
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(hadMigration, forKey: .hadMigration)
            try container.encode(fromVersion, forKey: .fromVersion)
            try container.encode(toVersion, forKey: .toVersion)
            try container.encode(acknowledgedAt, forKey: .acknowledgedAt)
        }
    }

    func run() async throws {
        let context = ConfigCLIContext.make()
        let record: ConfigMigrationRecord?
        do {
            record = try context.configStore.acknowledgeMigration(waitingUpTo: .seconds(10))
        } catch ConfigStoreError.writeLockBusy {
            throw CLIFailure(
                code: .operationTimedOut,
                message: "Another process is changing config.json, so nothing was acknowledged. Try again."
            )
        } catch ConfigStoreError.migrationWarningChanged {
            // Not retryable: a person has to read the new warning first.
            throw CLIFailure(
                code: .operationNotAllowed,
                message: "Another process changed the version of config.json while this command waited, so nothing "
                    + "was acknowledged. Read the new warning in `status` first."
            )
        } catch let error as ConfigStoreError {
            throw CLIFailure.stateUnreadable("Nothing was acknowledged: \(error)")
        } catch {
            throw CLIFailure.stateUnreadable(
                "could not write \(context.paths.configMigrationFile.path): \(error)"
            )
        }
        let report = Report(
            hadMigration: record != nil,
            fromVersion: record?.fromVersion,
            toVersion: record?.toVersion,
            acknowledgedAt: record?.acknowledgedAt
        )
        if json {
            CLIJSON.print(report)
        } else if let record {
            print("Acknowledged the v\(record.fromVersion) → v\(record.toVersion) config migration.")
        } else {
            print("There is no config migration to acknowledge on this machine.")
        }
    }
}
