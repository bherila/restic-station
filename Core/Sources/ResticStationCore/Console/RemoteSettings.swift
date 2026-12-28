import Foundation

/// The settings of one backup set that a console may ask to change
/// (`docs/web-console.md` §Changes from the console), as they are on this
/// computer. A change of anything else is refused, whatever a console sends.
public struct RemoteSettings: Equatable, Sendable {
    public enum Field: String, CaseIterable, Sendable {
        case name, folders, schedule, keep
    }

    public internal(set) var name: String
    public internal(set) var folders: [String]
    public internal(set) var schedule: Schedule
    /// nil: every backup is kept.
    public internal(set) var keep: RetentionPolicy?
    /// What can be changed without changing other computers too.
    public internal(set) var changeable: [Field]

    init(name: String, folders: [String], schedule: Schedule, keep: RetentionPolicy?, changeable: [Field]) {
        self.name = name
        self.folders = folders
        self.schedule = schedule
        self.keep = keep?.isEmpty == true ? nil : keep
        self.changeable = changeable
    }

    /// Tells these settings from any others. A change names the version it was
    /// made from, so one that someone here has overtaken is noticed.
    var version: String {
        struct Editable: Encodable { let name: String, folders: [String], schedule: Schedule, keep: RetentionPolicy? }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try? encoder.encode(Editable(name: name, folders: folders, schedule: schedule, keep: keep))
        return SHA256Digest.hex(data ?? Data())
    }

    /// The settings of each set that this computer backs up, by set id.
    ///
    /// `config.json` can be shared by several computers. While it mentions
    /// another one, only what has an override for one computer can be changed
    /// from afar: folders and schedule. An older schema can't be changed,
    /// because saving it would upgrade the file for all of them.
    static func all(in config: AppConfig, for machineId: String) -> [UUID: RemoteSettings] {
        let changeable: [Field]
        if config.version < AppConfig.baselineVersion {
            changeable = []
        } else if config.referencedMachineIds.contains(where: { $0 != machineId }) {
            changeable = [.folders, .schedule]
        } else {
            changeable = Field.allCases
        }
        return Dictionary(config.resolved(for: machineId).config.sets.map {
            ($0.id, RemoteSettings(name: $0.name, folders: $0.sources, schedule: $0.schedule, keep: $0.retention, changeable: changeable))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The same for the configuration in use.
    public static func current(paths: AppPaths) throws -> [UUID: RemoteSettings] {
        let config = try ConfigStore(paths: paths).snapshotWithoutMigrating().config
        guard let machine = try machineId(paths: paths) else {
            return all(in: config, for: try MachineStore(paths: paths).load().machineId).mapValues {
                var fixed = $0
                fixed.changeable = []
                return fixed
            }
        }
        return all(in: config, for: machine)
    }

    /// nil while `RESTIC_STATION_MACHINE_ID` stands in for this computer's own
    /// id. Overrides belong to the own one, so nothing can be changed then.
    static func machineId(paths: AppPaths) throws -> String? {
        let own = try MachineStore.persistentIdentity(paths: paths).load().machineId
        return try MachineStore(paths: paths).load().machineId == own ? own : nil
    }

    /// Whether old backups would be deleted that are kept now.
    static func keepsFewer(_ wanted: RetentionPolicy?, than now: RetentionPolicy?) -> Bool {
        guard let wanted, !wanted.isEmpty, wanted != now else { return false }
        // restic keeps every backup when no rule keeps any, or one is negative.
        let rules = RetentionPolicy.kinds.compactMap { now?[keyPath: $0] }
        guard rules.contains(where: { $0 > 0 }), !rules.contains(where: { $0 < 0 }) else { return true }
        // A backup stays when any of the rules keeps it.
        return RetentionPolicy.kinds.contains { (now?[keyPath: $0] ?? 0) > (wanted[keyPath: $0] ?? 0) }
    }
}

extension RetentionPolicy {
    static var kinds: [WritableKeyPath<RetentionPolicy, Int?>] {
        [\.keepLast, \.keepHourly, \.keepDaily, \.keepWeekly, \.keepMonthly, \.keepYearly]
    }
}

/// Byte for byte. To Swift, an "é" written in two ways is the same text. To a
/// Linux file system those are two folders.
extension String {
    func isExactly(_ other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}

extension [String] {
    func isExactly(_ other: [String]) -> Bool { elementsEqual(other) { $0.isExactly($1) } }
}

/// What someone on the console wants changed about one set. Text in it isn't
/// trusted: it is checked before it is used, and cleaned before it is shown.
public struct RemoteChange: Equatable, Sendable {
    /// Why this computer said no. The console knows these words.
    public enum Refusal: String, Codable, Sendable {
        case changedThere = "changed_there"
        case saidNo = "said_no"
        case notChangeable = "not_changeable"
        case notValid = "not_valid"
        case noSuchSet = "no_such_set"
        /// This computer stopped while it changed them.
        case interrupted = "other"

        public var explanation: String {
            switch self {
            case .changedThere: return "the settings here were changed after it was asked for"
            case .saidNo: return "someone here said no"
            case .notChangeable: return "this can only be changed on this computer"
            case .notValid: return "these settings can't be used here"
            case .noSuchSet: return "this computer has no such backup set"
            case .interrupted: return "this computer was interrupted while it changed them"
            }
        }
    }

    /// Why someone here has to say yes.
    public enum Reason: Equatable, Sendable {
        case folders
        case fewerBackups
        /// More backups in the same time push older ones out sooner.
        case moreOften
        /// So does moving the next one forward, again and again.
        case sooner
    }

    public let id: Int
    public let setId: UUID
    let basedOn: String
    public let askedAt: Date?
    public let askedBy: String
    var name: String?
    var folders: [String]?
    var schedule: Schedule?
    var keep: RetentionPolicy?
    /// Set when it asks for something that isn't understood or never allowed.
    var refusal: Refusal?

    enum Plan: Equatable {
        /// The settings are already what is wanted.
        case nothingToDo
        case refused(Refusal)
        case byItself(AppConfig)
        case needsYes(AppConfig, [Reason])
    }

    /// What to do about it here.
    /// - Parameters:
    ///   - machineId: this computer's own id, or nil when it isn't in use.
    ///   - state: when the backups last started.
    func plan(in config: AppConfig, for machineId: String?, state: ScheduleStateReadResult, now: Date, calendar: Calendar = .current) -> Plan {
        if let refusal { return .refused(refusal) }
        guard let machineId else { return .refused(.notChangeable) }
        guard let current = RemoteSettings.all(in: config, for: machineId)[setId],
              let index = config.sets.firstIndex(where: { $0.id == setId }) else { return .refused(.noSuchSet) }

        let wanted = applied(to: current)
        // First, because its own version is new once it was applied.
        if wanted.version == current.version { return .nothingToDo }
        guard basedOn == current.version else { return .refused(.changedThere) }

        var fields: [RemoteSettings.Field] = []
        if !wanted.name.isExactly(current.name) { fields.append(.name) }
        if !wanted.folders.isExactly(current.folders) { fields.append(.folders) }
        if wanted.schedule != current.schedule { fields.append(.schedule) }
        if wanted.keep != current.keep { fields.append(.keep) }
        guard fields.allSatisfy(current.changeable.contains) else { return .refused(.notChangeable) }
        guard Self.isValid(wanted, from: current) else { return .refused(.notValid) }

        var changed = config
        let shared = config.referencedMachineIds.contains { $0 != machineId }
        for field in fields {
            switch field {
            case .name: changed.sets[index].name = wanted.name
            case .keep: changed.sets[index].retention = wanted.keep
            case .folders where shared || config.sets[index].machines?[machineId]?.sources != nil:
                changed.sets[index].machines = changed.sets[index].overriding(machineId) { $0.sources = wanted.folders }
            case .folders: changed.sets[index].sources = wanted.folders
            case .schedule where shared || config.sets[index].machines?[machineId]?.schedule != nil:
                changed.sets[index].machines = changed.sets[index].overriding(machineId) { $0.schedule = wanted.schedule }
            case .schedule: changed.sets[index].schedule = wanted.schedule
            }
        }
        // The rules of a change made here. The last one can't happen today,
        // and must not once a setting needs a newer file.
        guard (try? changed.validate()) != nil else { return .refused(.notValid) }
        guard changed.requiredVersion <= max(config.version, AppConfig.baselineVersion),
              RemoteSettings.all(in: changed, for: machineId)[setId].map({ $0.version == wanted.version }) == true
        else { return .refused(.notChangeable) }

        var reasons: [Reason] = []
        if fields.contains(.folders) { reasons.append(.folders) }
        if RemoteSettings.keepsFewer(wanted.keep, than: current.keep) { reasons.append(.fewerBackups) }
        // Whatever this set keeps: the policy of any set, on any computer,
        // covers all backups in a repository that they share.
        if fields.contains(.schedule) {
            if ScheduleMath.approximatePeriod(of: wanted.schedule) < ScheduleMath.approximatePeriod(of: current.schedule) {
                reasons.append(.moreOften)
            } else if Self.isSooner(wanted.schedule, than: current.schedule, state: state, setId: setId, now: now, calendar: calendar) {
                reasons.append(.sooner)
            }
        }
        return reasons.isEmpty ? .byItself(changed) : .needsYes(changed, reasons)
    }

    /// Whether the next backup would come before the one that is planned now.
    /// A change that can only put it off never adds a backup, however often
    /// the console asks for one.
    private static func isSooner(
        _ wanted: Schedule, than current: Schedule, state: ScheduleStateReadResult, setId: UUID, now: Date, calendar: Calendar
    ) -> Bool {
        let last: Date?
        switch state {
        case .missing: last = nil
        case .valid(let state): last = state.sets[setId]?.lastBackupStart
        case .corrupt: return true // not known
        }
        func next(_ schedule: Schedule, after start: Date?) -> Date {
            ScheduleMath.nextDue(after: start.map { min($0, now) }, schedule: schedule, calendar: calendar)
        }
        let planned = next(current, after: last)
        if next(wanted, after: last) < planned { return true }
        // One that is due may be starting right now, still by the old
        // schedule. Then it is the one after it that counts.
        guard planned <= now + 300 else { return false }
        let start = max(planned, now)
        return ScheduleMath.nextDue(after: start, schedule: wanted, calendar: calendar)
            < ScheduleMath.nextDue(after: start, schedule: current, calendar: calendar)
    }

    func applied(to current: RemoteSettings) -> RemoteSettings {
        RemoteSettings(
            name: name ?? current.name, folders: folders ?? current.folders, schedule: schedule ?? current.schedule,
            keep: keep ?? current.keep, changeable: current.changeable
        )
    }

    /// What `AppConfig.validate()` leaves to the app's own forms, and what
    /// would be shown as something else than it is.
    private static func isValid(_ wanted: RemoteSettings, from current: RemoteSettings) -> Bool {
        func plain(_ text: String, most: Int) -> Bool {
            (1...most).contains(text.unicodeScalars.count) && ConsoleText.printable(text, most: most) == text
        }
        func rare(_ schedule: Schedule) -> Bool {
            if case .everyMinutes(let minutes) = schedule { return minutes > 7 * 24 * 60 }
            return false
        }
        let known = Set(current.folders.map { Data($0.utf8) })
        return (wanted.name.isExactly(current.name)
                || plain(wanted.name, most: 200) && wanted.name == wanted.name.trimmingCharacters(in: .whitespacesAndNewlines))
            && (wanted.folders.isExactly(current.folders) || (1...100).contains(wanted.folders.count)
                && Set(wanted.folders.map { Data($0.utf8) }).count == wanted.folders.count
                && wanted.folders.allSatisfy { known.contains(Data($0.utf8)) || plain($0, most: 1000) })
            // Backups that never come would look like a schedule.
            && (wanted.schedule == current.schedule || !rare(wanted.schedule))
            && (wanted.keep == current.keep || wanted.keep.map { policy in
                RetentionPolicy.kinds.compactMap { policy[keyPath: $0] }.allSatisfy((1...10_000).contains)
            } != false)
    }
}

private extension BackupSet {
    func overriding(_ machineId: String, _ change: (inout BackupSetMachineOverride) -> Void) -> [String: BackupSetMachineOverride] {
        var machines = machines ?? [:]
        change(&machines[machineId, default: BackupSetMachineOverride()])
        return machines
    }
}

// MARK: - From the console

extension RemoteChange {
    /// More than one for each set that a report can have is nonsense.
    static let most = ConsoleReport.mostSets

    /// Reads an answer to `GET /settings-changes`. One that isn't understood
    /// is refused as a whole, and the others still count.
    static func read(_ body: Data) throws -> [RemoteChange] {
        guard let list = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["data"] as? [[String: Any]] else {
            throw ConsoleError.unexpectedAnswer
        }
        return list.prefix(most).compactMap(RemoteChange.init)
    }

    /// nil when it can't even be answered.
    private init?(_ json: [String: Any]) {
        struct Envelope: Decodable { let id: Int, setId: UUID, basedOn: String, askedAt: String?, askedBy: String }
        struct Keep: Decodable { let last: Int?, hourly: Int?, daily: Int?, weekly: Int?, monthly: Int?, yearly: Int? }
        struct Wanted: Decodable { let name: String?, folders: [String]?, schedule: Schedule?, keep: Keep? }

        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        id = envelope.id
        setId = envelope.setId
        basedOn = envelope.basedOn
        askedAt = envelope.askedAt.flatMap { try? Date($0, strategy: .iso8601) }
        askedBy = ConsoleText.name(ConsoleText.printable(envelope.askedBy))

        // Doing one half of what a newer console asks for would be wrong.
        let fields = RemoteSettings.Field.allCases.map(\.rawValue)
        guard Set(json.keys).isSubset(of: ["id", "setId", "basedOn", "askedAt", "askedBy"] + fields) else {
            refusal = .notChangeable
            return
        }
        let kinds = ["last", "hourly", "daily", "weekly", "monthly", "yearly"]
        let keepKeys = (json["keep"] as? [String: Any]).map { Set($0.keys) }
        // `Schedule` ignores what it doesn't know, so what is left is compared.
        let schedule = json["schedule"] as? [String: Any]
        let parts = ["everyMinutes": ["minutes"], "hourly": ["minute"], "daily": ["hour", "minute"], "weekly": ["weekday", "hour", "minute"]]
        guard schedule == nil || Set(schedule!.keys) == Set(["kind"] + (parts[schedule!["kind"] as? String ?? ""] ?? [])),
              fields.contains(where: { json[$0] != nil }), !fields.contains(where: { json[$0] is NSNull }),
              keepKeys == nil || keepKeys == Set(kinds), let wanted = try? JSONDecoder().decode(Wanted.self, from: data) else {
            refusal = .notValid
            return
        }
        name = wanted.name
        folders = wanted.folders
        self.schedule = wanted.schedule
        keep = wanted.keep.map {
            RetentionPolicy(
                keepLast: $0.last, keepHourly: $0.hourly, keepDaily: $0.daily,
                keepWeekly: $0.weekly, keepMonthly: $0.monthly, keepYearly: $0.yearly
            )
        }
    }
}
