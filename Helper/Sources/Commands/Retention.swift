import ArgumentParser
import Foundation
import ResticStationCore

/// `retention …` — what a set's retention policy would keep and remove, and
/// the reviewed way to remove it (#82).
///
/// `apply` is contained (``ManualRetentionApplyAvailability``). Scheduled
/// retention runs through `run-set --kind backup` and `tick`.
struct Retention: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retention",
        abstract: "Inspect what a backup set's retention policy would keep and remove.",
        subcommands: [
            RetentionPreviewCommand.self, RetentionPlanCommand.self, RetentionApplyCommand.self,
        ]
    )
}

/// `retention preview --set <uuid> [--dest <uuid>] [--include-paths] [--json]`
/// (#80): `restic forget --json --dry-run` with the set's configured policy,
/// never `--prune`, under the set lock. Nothing is removed and nothing is
/// recorded.
struct RetentionPreviewCommand: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "preview",
        abstract: "Show what the set's retention policy would keep and remove on one destination, "
            + "without removing anything. --json for scripting. Exit 0 ok, 1 error, 2 busy, 3 destination offline."
    )

    @Option(name: .long, help: "The backup set's UUID.")
    var set: UUID

    @Option(name: .long, help: "Destination UUID. Defaults to the set's primary.")
    var dest: UUID?

    @Flag(name: .long, help: "Include source paths. Left out by default: they can reveal private structure.")
    var includePaths = false

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// The note every mirror's preview carries, in both output modes.
    static let mirrorNote = "a preview of a mirror is not evidence that it is safe to prune: "
        + "scheduled retention prunes a mirror only after that run's copy to it succeeds"
    static let behindNote = "this mirror's recorded last sync is older than the primary's, or was never recorded"

    static func warnings(_ preview: RetentionPreview) -> [String] {
        guard let mirror = preview.mirrorSync else { return [] }
        return mirror.behindPrimary ? [mirrorNote, behindNote] : [mirrorNote]
    }

    /// `retention preview --json`'s `data` — see `docs/cli-json.md`.
    struct Report: Encodable {
        struct Policy: Encodable {
            let keepLast: Int?
            let keepHourly: Int?
            let keepDaily: Int?
            let keepWeekly: Int?
            let keepMonthly: Int?
            let keepYearly: Int?

            init(_ policy: RetentionPolicy) {
                keepLast = policy.keepLast
                keepHourly = policy.keepHourly
                keepDaily = policy.keepDaily
                keepWeekly = policy.keepWeekly
                keepMonthly = policy.keepMonthly
                keepYearly = policy.keepYearly
            }

            private enum CodingKeys: String, CodingKey {
                case keepLast, keepHourly, keepDaily, keepWeekly, keepMonthly, keepYearly
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(keepLast, forKey: .keepLast)
                try container.encode(keepHourly, forKey: .keepHourly)
                try container.encode(keepDaily, forKey: .keepDaily)
                try container.encode(keepWeekly, forKey: .keepWeekly)
                try container.encode(keepMonthly, forKey: .keepMonthly)
                try container.encode(keepYearly, forKey: .keepYearly)
            }
        }

        struct Group: Encodable {
            let host: String?
            let tags: [String]
            let pathCount: Int
            let paths: [String]?
            let keep: [SnapshotJSON]
            let remove: [SnapshotJSON]

            init(_ group: RetentionPreview.Group, includePaths: Bool) {
                host = group.host
                tags = group.tags
                pathCount = group.paths.count
                paths = includePaths ? group.paths : nil
                keep = group.keep.map { SnapshotJSON($0.snapshot, includePaths: includePaths, reasons: $0.reasons) }
                remove = group.remove.map { SnapshotJSON($0, includePaths: includePaths, reasons: []) }
            }

            private enum CodingKeys: String, CodingKey {
                case host, tags, pathCount, paths, keep, remove
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(host, forKey: .host)
                try container.encode(tags, forKey: .tags)
                try container.encode(pathCount, forKey: .pathCount)
                try container.encode(paths, forKey: .paths)
                try container.encode(keep, forKey: .keep)
                try container.encode(remove, forKey: .remove)
            }
        }

        struct Mirror: Encodable {
            let lastSyncedAt: Date?
            let primaryLastSyncedAt: Date?
            let behindPrimary: Bool

            private enum CodingKeys: String, CodingKey {
                case lastSyncedAt, primaryLastSyncedAt, behindPrimary
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(lastSyncedAt, forKey: .lastSyncedAt)
                try container.encode(primaryLastSyncedAt, forKey: .primaryLastSyncedAt)
                try container.encode(behindPrimary, forKey: .behindPrimary)
            }
        }

        let setId: UUID
        let destination: DestinationJSON
        let previewedAt: Date
        let policy: Policy
        let keepCount: Int
        let removeCount: Int
        let pathsIncluded: Bool
        let groups: [Group]
        let mirror: Mirror?
        let fingerprint: String
        let warnings: [String]

        init(_ preview: RetentionPreview, includePaths: Bool) {
            setId = preview.setId
            destination = DestinationJSON(preview.destination)
            previewedAt = preview.previewedAt
            policy = Policy(preview.policy)
            keepCount = preview.keepCount
            removeCount = preview.removeCount
            pathsIncluded = includePaths
            groups = preview.groups.map { Group($0, includePaths: includePaths) }
            mirror = preview.mirrorSync.map {
                Mirror(
                    lastSyncedAt: $0.lastSyncedAt,
                    primaryLastSyncedAt: $0.primaryLastSyncedAt,
                    behindPrimary: $0.behindPrimary
                )
            }
            fingerprint = preview.fingerprint
            warnings = RetentionPreviewCommand.warnings(preview)
        }

        private enum CodingKeys: String, CodingKey {
            case setId, destination, previewedAt, policy, keepCount, removeCount
            case pathsIncluded, groups, mirror, fingerprint, warnings
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(setId, forKey: .setId)
            try container.encode(destination, forKey: .destination)
            try container.encode(previewedAt, forKey: .previewedAt)
            try container.encode(policy, forKey: .policy)
            try container.encode(keepCount, forKey: .keepCount)
            try container.encode(removeCount, forKey: .removeCount)
            try container.encode(pathsIncluded, forKey: .pathsIncluded)
            try container.encode(groups, forKey: .groups)
            try container.encode(mirror, forKey: .mirror)
            try container.encode(fingerprint, forKey: .fingerprint)
            try container.encode(warnings, forKey: .warnings)
        }
    }

    func run() async throws {
        let context = try await HelperContext.make(.inspecting)
        let backupSet = try RepositorySelection.set(set, addressable: context.addressable)
        let destination = try RepositorySelection.destination(dest, of: backupSet)

        let preview: RetentionPreview
        do {
            preview = try await context.engine.previewRetention(backupSet, destination: destination)
        } catch {
            throw CLIFailure.classifyRepositoryQuery(error, setId: set)
        }

        if json {
            CLIJSON.print(Report(preview, includePaths: includePaths))
        } else {
            for line in Self.humanLines(preview, setName: backupSet.name, includePaths: includePaths) {
                print(line)
            }
        }
        HelperExit.code(HelperExitCode.ok.rawValue)
    }

    static func describe(_ policy: RetentionPolicy) -> String {
        let rules: [(String, Int?)] = [
            ("keep-last", policy.keepLast),
            ("keep-hourly", policy.keepHourly),
            ("keep-daily", policy.keepDaily),
            ("keep-weekly", policy.keepWeekly),
            ("keep-monthly", policy.keepMonthly),
            ("keep-yearly", policy.keepYearly),
        ]
        return rules.compactMap { name, value in value.map { "\(name) \($0)" } }.joined(separator: ", ")
    }

    static func humanLines(_ preview: RetentionPreview, setName: String, includePaths: Bool) -> [String] {
        let role = preview.destination.isPrimary ? "primary" : "secondary"
        var lines = [
            "retention preview of \"\(setName)\" on \"\(preview.destination.label)\" (\(role)) — nothing was removed",
            "  policy: \(describe(preview.policy))",
            "  would keep \(preview.keepCount), remove \(preview.removeCount)",
        ]
        lines += groupLines(preview.groups, includePaths: includePaths)
        if let mirror = preview.mirrorSync {
            let synced = mirror.lastSyncedAt.map(humanTime) ?? "never recorded"
            let primary = mirror.primaryLastSyncedAt.map(humanTime) ?? "never recorded"
            lines.append("  mirror last synced: \(synced); primary: \(primary)")
        }
        lines.append("  fingerprint: \(preview.fingerprint)")
        lines += warnings(preview).map { "  warning: \($0)" }
        return lines
    }

    static func groupLines(_ groups: [RetentionPreview.Group], includePaths: Bool) -> [String] {
        var lines: [String] = []
        for group in groups {
            var header = "  group: host \(group.host ?? "(any)"), \(group.paths.count) path(s)"
            if !group.tags.isEmpty {
                header += ", tags \(group.tags.joined(separator: ","))"
            }
            lines.append(header)
            if includePaths {
                lines += group.paths.map { "      \($0)" }
            }
            for kept in group.keep {
                let why = kept.reasons.isEmpty ? "" : "  \(kept.reasons.joined(separator: ", "))"
                lines.append("    keep    \(kept.snapshot.shortId)  \(humanTime(kept.snapshot.time))\(why)")
            }
            for removed in group.remove {
                lines.append("    remove  \(removed.shortId)  \(humanTime(removed.time))")
            }
        }
        return lines
    }
}

// MARK: - retention plan

/// `retention plan --set <uuid> [--include-paths] [--json]` (#82): what
/// manual retention would remove from every repository of the set, checked
/// for completeness, with the token that authorizes exactly that. Changes
/// no repository and records no run.
///
/// Uses the scheduling view, as `run-set` does and unlike `retention
/// preview`: this is about what this machine does to a set, so a set or
/// destination switched off here is not planned.
///
/// Returns no token while ``ManualRetentionApplyAvailability`` is closed.
struct RetentionPlanCommand: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Plan retention on every destination of a set, without removing anything. "
            + "Mirrors that are offline or behind are left out, with the reason. "
            + "Exit 0 ok, 1 error, 2 busy, 3 primary offline."
    )

    @Option(name: .long, help: "The backup set's UUID.")
    var set: UUID

    @Flag(name: .long, help: "Include source paths. Left out by default: they can reveal private structure.")
    var includePaths = false

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// `retention plan --json`'s `data` — see `docs/cli-json.md`
    /// §Manual retention.
    struct Report: Encodable {
        struct Entry: Encodable {
            let destination: DestinationJSON
            let keepCount: Int
            let removeCount: Int
            let groups: [RetentionPreviewCommand.Report.Group]
        }

        struct Exclusion: Encodable {
            let destination: DestinationJSON
            let reason: String
            let message: String
        }

        let setId: UUID
        let policy: RetentionPreviewCommand.Report.Policy
        let previewToken: String?
        let expiresAt: Date?
        let removeCount: Int
        let pathsIncluded: Bool
        let destinations: [Entry]
        let excluded: [Exclusion]

        init(_ plan: RetentionPlan, includePaths: Bool) {
            setId = plan.setId
            policy = RetentionPreviewCommand.Report.Policy(plan.policy)
            previewToken = plan.token?.value
            expiresAt = plan.token?.expiresAt
            removeCount = plan.removeCount
            pathsIncluded = includePaths
            destinations = plan.destinations.map { entry in
                Entry(
                    destination: DestinationJSON(entry.destination),
                    keepCount: entry.keepCount,
                    removeCount: entry.removeCount,
                    groups: entry.groups.map {
                        RetentionPreviewCommand.Report.Group($0, includePaths: includePaths)
                    }
                )
            }
            excluded = plan.excluded.map {
                Exclusion(
                    destination: DestinationJSON($0.destination), reason: $0.reason.rawValue,
                    message: CLIFailure.bounded($0.message)
                )
            }
        }

        private enum CodingKeys: String, CodingKey {
            case setId, policy, previewToken, expiresAt, removeCount, pathsIncluded, destinations, excluded
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(setId, forKey: .setId)
            try container.encode(policy, forKey: .policy)
            try container.encode(previewToken, forKey: .previewToken)
            try container.encode(expiresAt, forKey: .expiresAt)
            try container.encode(removeCount, forKey: .removeCount)
            try container.encode(pathsIncluded, forKey: .pathsIncluded)
            try container.encode(destinations, forKey: .destinations)
            try container.encode(excluded, forKey: .excluded)
        }
    }

    func run() async throws {
        let context = try await HelperContext.make(.inspecting)
        let backupSet = try RepositorySelection.set(set, scheduled: context.scheduled)
        let plan: RetentionPlan
        do {
            plan = try await context.engine.planRetention(backupSet)
        } catch {
            throw CLIFailure.classifyRetention(error, set: backupSet)
        }
        if json {
            CLIJSON.print(Report(plan, includePaths: includePaths))
        } else {
            for line in Self.humanLines(plan, setName: backupSet.name, includePaths: includePaths) {
                print(line)
            }
        }
        HelperExit.code(HelperExitCode.ok.rawValue)
    }

    static func humanLines(_ plan: RetentionPlan, setName: String, includePaths: Bool) -> [String] {
        var lines = [
            "retention plan for \"\(setName)\" — nothing was removed",
            "  policy: \(RetentionPreviewCommand.describe(plan.policy)), applied to every machine's snapshots",
        ]
        for entry in plan.destinations {
            let role = entry.destination.isPrimary ? "primary" : "secondary"
            lines.append(
                "  \"\(entry.destination.label)\" (\(role)): would keep \(entry.keepCount), remove \(entry.removeCount)"
            )
            lines += RetentionPreviewCommand.groupLines(entry.groups, includePaths: includePaths).map { "  " + $0 }
        }
        for exclusion in plan.excluded {
            lines.append(
                "  \"\(exclusion.destination.label)\" (secondary): left out, \(exclusion.reason.rawValue): "
                    + exclusion.message
            )
        }
        if let token = plan.token {
            lines += [
                "  preview token: \(token.value)",
                "  valid until \(humanTime(token.expiresAt)), for one attempt",
                "  apply with: retention apply --set \(plan.setId.uuidString) --preview-token-stdin",
            ]
        } else if plan.removeCount == 0 {
            lines.append("  nothing to remove")
        } else {
            lines.append("  no preview token: \(ManualRetentionApplyAvailability.reason)")
        }
        return lines
    }
}

// MARK: - retention apply

/// `retention apply --set <uuid> --preview-token-stdin [--json]` (#82):
/// removes exactly the snapshots of one reviewed `retention plan`. There is
/// no force, yes or environment bypass.
///
/// **Contained**: refuses as its first statement.
struct RetentionApplyCommand: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "apply",
        abstract: "Remove exactly the snapshots of a reviewed retention plan. Not available in this build."
    )

    @Option(name: .long, help: "The backup set's UUID.")
    var set: UUID

    @Flag(name: .long, help: "Read the short-lived token from retention plan from standard input.")
    var previewTokenStdin = false

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// `retention apply --json`'s `data` — see `docs/cli-json.md`
    /// §Manual retention.
    struct Report: Encodable {
        struct Entry: Encodable {
            let destinationId: UUID
            let role: String
            let outcome: RetentionOutcome
            let plannedRemoveCount: Int
            let removedCount: Int?
            let runId: String?

            init(_ entry: RetentionApplyReport.Entry) {
                destinationId = entry.destinationId
                role = entry.isPrimary ? "primary" : "secondary"
                outcome = entry.outcome
                plannedRemoveCount = entry.plannedRemoveCount
                removedCount = entry.removedCount
                runId = entry.runId
            }

            private enum CodingKeys: String, CodingKey {
                case destinationId, role, outcome, plannedRemoveCount, removedCount, runId
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(destinationId, forKey: .destinationId)
                try container.encode(role, forKey: .role)
                try container.encode(outcome, forKey: .outcome)
                try container.encode(plannedRemoveCount, forKey: .plannedRemoveCount)
                try container.encode(removedCount, forKey: .removedCount)
                try container.encode(runId, forKey: .runId)
            }
        }

        let setId: UUID
        let groupId: String?
        let destinations: [Entry]

        init(_ report: RetentionApplyReport, setId: UUID) {
            self.setId = setId
            groupId = report.groupId
            destinations = report.destinations.map(Entry.init)
        }

        private enum CodingKeys: String, CodingKey { case setId, groupId, destinations }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(setId, forKey: .setId)
            try container.encode(groupId, forKey: .groupId)
            try container.encode(destinations, forKey: .destinations)
        }
    }

    func run() async throws {
        // First, before stdin: the refusal costs no token read, no config
        // load, no lock, no secret, no run record and no subprocess.
        // `BackupEngine.applyRetention` refuses again.
        guard ManualRetentionApplyAvailability.isEnabled else {
            throw CLIFailure(
                code: .operationNotAllowed,
                message: ManualRetentionApplyAvailability.reason,
                details: CLIErrorDetails(setId: set)
            )
        }
        guard previewTokenStdin else {
            throw CLIFailure.invalidArguments("--preview-token-stdin is required")
        }
        let token = try CapabilityInput.read(prompt: "Preview token: ")

        // `.inspecting`, as the plan: both must read the configuration the
        // same way, and removing snapshots is no reason to rewrite a config
        // that other machines share.
        let context = try await HelperContext.make(.inspecting)
        let backupSet = try RepositorySelection.set(set, scheduled: context.scheduled)
        let report: RetentionApplyReport
        do {
            report = try await context.engine.applyRetention(backupSet, token: token)
        } catch {
            throw CLIFailure.classifyRetention(error, set: backupSet)
        }
        if let failure = CLIFailure.classifyRetention(report, set: backupSet) { throw failure }
        if json {
            CLIJSON.print(Report(report, setId: set))
        } else {
            for entry in report.destinations {
                let label = backupSet.destinations.first { $0.id == entry.destinationId }?.label ?? "a destination"
                print("\"\(label)\": removed \(entry.removedCount ?? 0) snapshot(s)")
            }
        }
        HelperExit.code(HelperExitCode.ok.rawValue)
    }
}
