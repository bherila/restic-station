import Foundation

/// `remote-changes.json`: every change from a console that this computer
/// made or refused. It answers "who did that?" here, where the console can't
/// alter it, and it keeps a change from being done twice.
public struct RemoteChangeLog: Codable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable {
            /// Written before the settings are saved. It stays when that was
            /// interrupted, and then says that it isn't known.
            case started
            case applied, refused
        }

        /// Only what the change was about.
        public struct Values: Codable, Equatable, Sendable {
            public var name: String?
            public var folders: [String]?
            public var schedule: Schedule?
            /// With nothing in it: every backup is kept.
            public var keep: RetentionPolicy?
        }

        public let at: Date
        /// The connection it came through, and its id there.
        let connection: UUID
        let changeId: Int
        public let setId: UUID
        public let setName: String?
        public let askedBy: String
        public var outcome: Outcome
        public var refusal: RemoteChange.Refusal?
        /// Someone here said yes.
        public var approved: Bool
        public var before: Values?
        public var after: Values?
    }

    static let currentVersion = 1
    static let most = 500

    var version = RemoteChangeLog.currentVersion
    /// Oldest first.
    public internal(set) var entries: [Entry] = []

    /// When the console last changed each set's schedule, by the set's id.
    /// Apart from the entries, because those can be pushed out.
    private var schedules: [String: Date] = [:]
    /// The Mac's wake-up times may have to follow.
    public var hasSchedules: Bool { !schedules.isEmpty }

    subscript(change: RemoteChange, over connection: UUID) -> Entry? {
        get { entries.last { $0.connection == connection && $0.changeId == change.id } }
        set {
            entries.removeAll { $0.connection == connection && $0.changeId == change.id }
            if let newValue {
                entries.append(newValue)
                if newValue.outcome != .refused, newValue.after?.schedule != nil {
                    schedules[newValue.setId.uuidString] = newValue.at
                }
            }
            // A console can ask for nonsense as often as it likes. That must
            // not push out what was really changed.
            while entries.count > Self.most {
                entries.remove(at: entries.firstIndex { $0.outcome == .refused } ?? 0)
            }
        }
    }

    func lastSchedule(of set: UUID) -> Date? { schedules[set.uuidString] }

    /// One that can't be read is an error, never an empty one: it holds what
    /// someone here said no to.
    public static func load(_ paths: AppPaths) throws -> RemoteChangeLog {
        let data: Data
        do {
            data = try Data(contentsOf: paths.remoteChangesFile)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return RemoteChangeLog()
        } catch {
            throw ConsoleError.damagedLog(paths.remoteChangesFile.path)
        }
        guard let log = try? ConfigStore.makeDecoder().decode(RemoteChangeLog.self, from: data), log.version == currentVersion else {
            throw ConsoleError.damagedLog(paths.remoteChangesFile.path)
        }
        return log
    }

    /// The caller holds `locks/console.lock`.
    func save(_ paths: AppPaths) throws {
        let temp = paths.root.appendingPathComponent("remote-changes.json.tmp", isDirectory: false)
        try DurableFile.write(ConfigStore.makeEncoder().encode(self), to: paths.remoteChangesFile, via: temp, mode: 0o600)
    }
}
