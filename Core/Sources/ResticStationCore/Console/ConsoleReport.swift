import Foundation

/// One check-in, as `docs/computer-api.yaml` in bherila/restic-station-web
/// describes it. This type is the whole list of what leaves the computer:
/// no file name, repository address, password, or log or error text has a
/// place in it. The folders that are backed up are only in ``Settings``, and
/// that only goes along while the console may ask for changes here.
struct ConsoleReport: Encodable, Equatable {
    struct Set: Encodable, Equatable {
        let id: UUID
        let name: String
        let schedule: Schedule
        let needsAttention: Bool
        let running: Bool
        let firstBackupOverdue: Bool
        let nextDue: String?
        let destinations: [Destination]
        var settings: Settings?
    }

    struct Settings: Encodable, Equatable {
        struct Keep: Encodable, Equatable {
            let last: Int?, hourly: Int?, daily: Int?, weekly: Int?, monthly: Int?, yearly: Int?

            private enum CodingKeys: String, CodingKey { case last, hourly, daily, weekly, monthly, yearly }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self) // null, not left out
                try container.encode(last, forKey: .last)
                try container.encode(hourly, forKey: .hourly)
                try container.encode(daily, forKey: .daily)
                try container.encode(weekly, forKey: .weekly)
                try container.encode(monthly, forKey: .monthly)
                try container.encode(yearly, forKey: .yearly)
            }
        }

        let version: String
        let folders: [String]
        let keep: Keep
        let changeable: [String]
    }

    struct Destination: Encodable, Equatable {
        let id: UUID
        let label: String
        let primary: Bool
        let reachable: Bool?
    }

    struct Run: Encodable, Equatable {
        let id: String
        let groupId: String
        let kind: String
        let setId: UUID
        let destinationId: UUID
        let status: String
        let trigger: String
        let startedAt: String
        let endedAt: String?
        let filesNew: Int?
        let filesChanged: Int?
        let bytesAdded: Int?
        let problem: String?
    }

    /// What the console refuses more of.
    static let mostSets = 200, mostDestinations = 50
    static let runsPerReport = 100
    /// Of the 1,000,000 bytes it takes. The runs need at most 100,000.
    static let mostBytesOfSets = 800_000
    /// Twice the hourly check-in, so one that is a little late isn't missed.
    static let nextContactInSeconds = 7200

    let sentAt: String
    let nextContactInSeconds = ConsoleReport.nextContactInSeconds
    let name: String
    let platform: String
    let version: String
    let needsAttention: Bool
    /// null when the configuration or the state can't be read. The console
    /// then keeps what it had, and shows that the computer needs attention.
    let sets: [Set]?
    let runs: [Run]
    /// There are newer runs than these, which come next. Until then the last
    /// ones here say nothing about now.
    let moreRuns: Bool
    let partialConfiguration: Bool?
    let remoteChanges: Bool

    private enum CodingKeys: String, CodingKey {
        case remoteChanges, sentAt, nextContactInSeconds, name, platform, version, needsAttention, sets, runs, moreRuns, partialConfiguration
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sentAt, forKey: .sentAt)
        try container.encode(nextContactInSeconds, forKey: .nextContactInSeconds)
        try container.encode(name, forKey: .name)
        try container.encode(platform, forKey: .platform)
        try container.encode(version, forKey: .version)
        try container.encode(needsAttention, forKey: .needsAttention)
        try container.encode(sets, forKey: .sets) // null, not left out
        try container.encode(runs, forKey: .runs)
        try container.encode(moreRuns, forKey: .moreRuns)
        try container.encodeIfPresent(partialConfiguration, forKey: .partialConfiguration)
        try container.encode(remoteChanges, forKey: .remoteChanges)
    }
}

/// How this computer is doing, for a check-in. The helper fills it from the
/// same report as `status`, so the two can't disagree.
public struct ConsoleStatus: Sendable {
    public struct Set: Sendable {
        let id: UUID, name: String, schedule: Schedule, needsAttention: Bool, running: Bool, nextDue: Date?
        let destinations: [Destination]
        let firstBackupOverdue: Bool
        /// Only sent while the console may ask for changes.
        let settings: RemoteSettings?

        public init(
            id: UUID, name: String, schedule: Schedule, needsAttention: Bool, running: Bool, nextDue: Date?,
            destinations: [Destination], firstBackupOverdue: Bool = false, settings: RemoteSettings? = nil
        ) {
            self.id = id
            self.name = name
            self.schedule = schedule
            self.needsAttention = needsAttention
            self.running = running
            self.nextDue = nextDue
            self.destinations = destinations
            self.firstBackupOverdue = firstBackupOverdue
            self.settings = settings
        }
    }

    public struct Destination: Sendable {
        let id: UUID, label: String, primary: Bool, reachable: Bool?

        public init(id: UUID, label: String, primary: Bool, reachable: Bool?) {
            self.id = id
            self.label = label
            self.primary = primary
            self.reachable = reachable
        }
    }

    let needsAttention: Bool
    let sets: [Set]?

    public init(needsAttention: Bool, sets: [Set]) {
        self.needsAttention = needsAttention
        self.sets = sets
    }

    private init() {
        needsAttention = true
        sets = nil
    }

    /// The status itself can't be read, which needs attention too.
    public static let unreadable = ConsoleStatus()
}

/// This computer, as the console shows it.
public struct ConsoleComputer: Sendable {
    let name: String, platform: String, version: String

    public init(name: String, version: String) {
        self.name = ConsoleText.name(name)
        self.version = String(version.prefix(50))
        #if os(macOS)
        platform = "macos"
        #else
        platform = "linux"
        #endif
    }
}

extension ConsoleReport {
    init(
        status: ConsoleStatus, runs: [RunIndexEntry], moreRuns: Bool, computer: ConsoleComputer, now: Date,
        allowsChanges: Bool = false
    ) {
        sentAt = ConsoleText.time(now)
        name = computer.name
        platform = computer.platform
        version = computer.version
        needsAttention = status.needsAttention
        remoteChanges = allowsChanges
        // Only a very large configuration is too much. Then the settings are
        // left out, names are cut shorter, and at last some destinations are
        // left out.
        let sizes = [
            (200, Self.mostDestinations, allowsChanges), (200, Self.mostDestinations, false),
            (40, Self.mostDestinations, false), (40, 10, false),
        ]
        let candidates = sizes.lazy.map { Self.sets(status.sets, nameLength: $0, destinations: $1, settings: $2) }
        sets = candidates.first { ((try? JSONEncoder().encode($0))?.count ?? 0) <= Self.mostBytesOfSets } ?? candidates.last ?? nil
        // Shortening a name never drops a destination. Compare the final
        // selection, which also accounts for the byte limit on a report.
        if let all = status.sets, let kept = sets {
            partialConfiguration = all.count != kept.count || zip(all, kept).contains {
                $0.destinations.count != $1.destinations.count
            }
        } else {
            partialConfiguration = nil
        }
        // A corrected run is there twice. The later one counts.
        let last = Dictionary(runs.enumerated().map { ($1.runId, $0) }, uniquingKeysWith: max)
        self.moreRuns = moreRuns
        self.runs = runs.enumerated().filter { last[$1.runId] == $0 }.compactMap { Run($1) }
    }

    private static func sets(_ sets: [ConsoleStatus.Set]?, nameLength: Int, destinations: Int, settings: Bool) -> [Set]? {
        sets?.prefix(mostSets).map { set in
            Set(
                id: set.id, name: ConsoleText.name(set.name, most: nameLength), schedule: set.schedule,
                needsAttention: set.needsAttention, running: set.running,
                firstBackupOverdue: set.firstBackupOverdue,
                // A set that never ran is due "in the distant past".
                nextDue: set.nextDue.flatMap { ConsoleText.sendable($0) ? ConsoleText.time($0) : nil },
                destinations: set.destinations.prefix(destinations).map {
                    Destination(id: $0.id, label: ConsoleText.name($0.label, most: nameLength), primary: $0.primary, reachable: $0.reachable)
                },
                settings: settings ? set.settings.flatMap(Settings.init) : nil
            )
        }
    }
}

extension ConsoleReport.Settings {
    /// nil when the console would refuse it, and the whole report with it.
    init?(_ settings: RemoteSettings) {
        guard (1...100).contains(settings.folders.count),
              settings.folders.allSatisfy({ (1...1000).contains($0.unicodeScalars.count) }) else { return nil }
        version = settings.version
        folders = settings.folders
        let keep = settings.keep
        self.keep = Keep(
            last: keep?.keepLast, hourly: keep?.keepHourly, daily: keep?.keepDaily,
            weekly: keep?.keepWeekly, monthly: keep?.keepMonthly, yearly: keep?.keepYearly
        )
        guard keep.map({ policy in RetentionPolicy.kinds.allSatisfy { policy[keyPath: $0] ?? 0 >= 0 } }) != false else { return nil }
        changeable = settings.changeable.map(\.rawValue)
    }
}

extension ConsoleReport.Run {
    /// nil for an entry the console would refuse: one bad line in the index
    /// must not hold back every run after it.
    init?(_ entry: RunIndexEntry) {
        guard entry.status != .running, ConsoleText.isRunId(entry.runId), ConsoleText.isRunId(entry.groupId),
              ConsoleText.sendable(entry.start) else { return nil }
        id = entry.runId
        groupId = entry.groupId
        kind = entry.kind.rawValue
        setId = entry.setId
        destinationId = entry.destId
        status = entry.status.rawValue
        trigger = entry.trigger.rawValue
        startedAt = ConsoleText.time(entry.start)
        endedAt = entry.end.flatMap { ConsoleText.sendable($0) ? ConsoleText.time($0) : nil }
        filesNew = entry.filesNew.map { max($0, 0) }
        filesChanged = entry.filesChanged.map { max($0, 0) }
        bytesAdded = entry.dataAdded.map { max($0, 0) }
        problem = ConsoleProblem.category(status: entry.status, summary: entry.errorSummary)?.rawValue
    }
}

/// Why a run didn't go well, in one word. `errorSummary` can hold file names
/// and addresses, so it is only ever compared, never sent.
enum ConsoleProblem: String, CaseIterable {
    case storageFull = "storage_full"
    case destinationOffline = "destination_offline"
    case passwordMissing = "password_missing"
    case passwordUnreadable = "password_unreadable"
    case passwordWrong = "password_wrong"
    case repositoryLocked = "repository_locked"
    case repositoryMissing = "repository_missing"
    case filesUnreadable = "files_unreadable"
    case repositoryErrors = "repository_errors"
    case interrupted
    case other

    static func category(status: RunStatus, summary: String?) -> ConsoleProblem? {
        guard status != .success else { return nil }
        guard let summary = summary?.lowercased() else { return .other }
        return patterns.first { $0.texts.contains(where: summary.contains) }?.problem ?? .other
    }

    /// Our own messages come from the types that write them, so a change of
    /// wording there can't break this.
    private static let patterns: [(problem: ConsoleProblem, texts: [String])] = {
        let id = UUID()
        func exit(_ error: ResticExitClass) -> String { error.userFacingMessage.lowercased() }
        func start(_ error: ResticRunnerError) -> String { error.userFacingMessage.lowercased() }
        return [
            // How `restic check` ends when it found damage, or could not read
            // something in the repository. It doesn't say which. First,
            // because the details before it can hold any of the words below.
            // The other two are about files that restic reads before that.
            (.repositoryErrors, ["repository contains errors", "ciphertext verification failed", "invalid data returned"]),
            (.interrupted, ["interrupted"]),
            (.storageFull, ["no space left", "not enough space", "disk full", "quota exceeded", "insufficient storage", "quotaexceeded"]),
            (.passwordWrong, [exit(.wrongPassword), "wrong password or no key found"]),
            (.passwordMissing, [start(.secretsNotConfigured(destinationId: id))]),
            (.passwordUnreadable, [start(.secretsStoreUnusable(destinationId: id))]
                + [SecretBackend.keychain, .file].map { $0.unavailableSummary.lowercased() }),
            (.repositoryLocked, [exit(.repoLocked)]),
            (.repositoryMissing, [exit(.repoDoesNotExist)]),
            (.filesUnreadable, [exit(.warningIncompleteRead)]),
            (.destinationOffline, [
                "connection refused", "connection reset", "connection timed out", "no such host", "no route to host",
                "network is unreachable", "network is down", "host is down", "i/o timeout", "could not resolve hostname",
                "volume not mounted", "stale nfs", "device not configured",
            ]),
        ]
    }()
}

public enum ConsoleText {
    /// The console refuses blank and very long names. Counted in Unicode
    /// scalars, as it does.
    static func name(_ text: String, most: Int = 200) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(most))
        let name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Unnamed" : name
    }

    /// Whole seconds in UTC.
    static func time(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    static func sendable(_ date: Date) -> Bool {
        (0...250_000_000_000).contains(date.timeIntervalSince1970)
    }

    static func isRunId(_ text: String) -> Bool {
        (1...100).contains(text.utf8.count) && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// Text from a console, before it reaches a terminal.
    public static func printable(_ text: String, most: Int = 100) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(most))
        return String(scalars)
    }
}
