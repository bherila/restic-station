import Foundation
import Testing
@testable import ResticStationCore

/// What this computer does with a change that a console hands it: by itself,
/// after a yes, or not at all.
@Suite struct RemoteSettingsTests {
    static let setId = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    static let now = Date(timeIntervalSince1970: 1_772_359_200)

    static func config(
        retention: RetentionPolicy? = RetentionPolicy(keepDaily: 7, keepMonthly: 12), machines: [String: BackupSetMachineOverride]? = nil
    ) -> AppConfig {
        AppConfig(sets: [BackupSet(
            id: setId, name: "Documents", sources: ["/home/sam/Documents", "/home/sam/Letters"], schedule: .daily(hour: 21, minute: 0),
            retention: retention,
            destinations: [Destination(id: UUID(), label: "Office", repoURL: "/srv/backup", isPrimary: true)],
            machines: machines
        )])
    }

    /// One change as the console sends it. `fields` is JSON.
    static func json(_ fields: String, in config: AppConfig = config(), id: Int = 1, basedOn: String? = nil, machine: String = "laptop") -> String {
        let version = basedOn ?? RemoteSettings.all(in: config, for: machine)[setId]?.version ?? ""
        return #"{"id":\#(id),"setId":"\#(setId.uuidString.lowercased())","basedOn":"\#(version)","askedAt":"2026-03-01T09:00:00Z","askedBy":"Alex Rivera"\#(fields.isEmpty ? "" : ",")\#(fields)}"#
    }

    static func change(_ fields: String, in config: AppConfig = config(), basedOn: String? = nil) throws -> RemoteChange {
        try single(json(fields, in: config, basedOn: basedOn))
    }

    static func single(_ json: String) throws -> RemoteChange {
        let changes = try RemoteChange.read(Data(#"{"data":[\#(json)]}"#.utf8))
        return try #require(changes.first)
    }

    static func plan(
        _ fields: String, in config: AppConfig = config(), machine: String? = "laptop", lastSchedule: Date? = nil, basedOn: String? = nil
    ) throws -> RemoteChange.Plan {
        try change(fields, in: config, basedOn: basedOn).plan(in: config, for: machine, lastSchedule: lastSchedule, now: now)
    }

    /// The set after the change, as this computer backs it up.
    static func result(_ plan: RemoteChange.Plan, machine: String = "laptop") throws -> (set: BackupSet, reasons: [RemoteChange.Reason]) {
        switch plan {
        case .byItself(let config): return (try #require(config.resolved(for: machine).config.sets.first), [])
        case .needsYes(let config, let reasons): return (try #require(config.resolved(for: machine).config.sets.first), reasons)
        default: Issue.record("\(plan)"); throw CancellationError()
        }
    }

    static func keep(_ daily: String, _ monthly: String) -> String {
        #""keep":{"last":null,"hourly":null,"daily":\#(daily),"weekly":null,"monthly":\#(monthly),"yearly":null}"#
    }

    // MARK: - By itself, or after a yes

    @Test func aNameAScheduleAndMoreBackupsNeedNoYes() throws {
        let (set, reasons) = try Self.result(Self.plan(#""name":"Papers","schedule":{"kind":"weekly","weekday":2,"hour":20,"minute":30},"# + Self.keep("14", "12")))
        #expect(reasons.isEmpty)
        #expect(set.name == "Papers")
        #expect(set.schedule == .weekly(weekday: 2, hour: 20, minute: 30))
        #expect(set.retention == RetentionPolicy(keepDaily: 14, keepMonthly: 12))
        #expect(set.sources == ["/home/sam/Documents", "/home/sam/Letters"])
    }

    @Test func onlyWhatWasAskedForChanges() throws {
        let config = Self.config()
        guard case .byItself(var changed) = try Self.plan(#""name":"Papers""#, in: config) else { Issue.record("not by itself"); return }
        changed.sets[0].name = "Documents"
        #expect(changed == config)
    }

    @Test(arguments: [
        #"["/home/sam/Documents"]"#, #"["/home/sam/Documents","/home/sam/Letters","/home/sam/Photos"]"#, #"["/home/sam/Letters","/home/sam/Documents"]"#, #"["/"]"#,
    ])
    func otherFoldersNeedAYes(_ folders: String) throws {
        #expect(try Self.result(Self.plan(#""folders":\#(folders)"#)).reasons == [.folders])
    }

    @Test(arguments: [("7", "11"), ("6", "12"), ("null", "12"), ("100", "null"), ("6", "100")])
    func fewerBackupsNeedAYes(_ daily: String, _ monthly: String) throws {
        #expect(try Self.result(Self.plan(Self.keep(daily, monthly))).reasons == [.fewerBackups])
    }

    @Test func theFirstPolicyNeedsAYesAndNoneAtAllDoesNot() throws {
        #expect(try Self.result(Self.plan(Self.keep("1000", "null"), in: Self.config(retention: nil))).reasons == [.fewerBackups])
        // One that is empty keeps every backup too.
        #expect(try Self.result(Self.plan(Self.keep("1000", "null"), in: Self.config(retention: RetentionPolicy()))).reasons == [.fewerBackups])
        let (set, reasons) = try Self.result(Self.plan(Self.keep("null", "null")))
        #expect(reasons.isEmpty)
        #expect(set.retention == nil)
    }

    /// Ten kept daily backups are ten days. Every five minutes they are not
    /// even an hour.
    @Test func moreBackupsInTheSameTimeNeedAYesWhenOldOnesAreDeleted() throws {
        let oftener = #""schedule":{"kind":"everyMinutes","minutes":5}"#
        #expect(try Self.result(Self.plan(oftener)).reasons == [.moreOften])
        #expect(try Self.result(Self.plan(oftener, in: Self.config(retention: nil))).reasons.isEmpty)
        #expect(try Self.result(Self.plan(oftener + "," + Self.keep("null", "null"))).reasons.isEmpty)
        #expect(try Self.result(Self.plan(oftener + "," + Self.keep("1", "null"))).reasons == [.fewerBackups, .moreOften])
    }

    /// "In two minutes", again and again, would be the same.
    @Test func anotherScheduleSoonAfterNeedsAYes() throws {
        let later = #""schedule":{"kind":"daily","hour":22,"minute":0}"#
        func reasons(_ ago: TimeInterval, _ config: AppConfig = Self.config()) throws -> [RemoteChange.Reason] {
            try Self.result(Self.plan(later, in: config, lastSchedule: Self.now - ago)).reasons
        }
        #expect(try reasons(3600) == [.scheduleAgain])
        #expect(try reasons(86_401).isEmpty)
        #expect(try reasons(-3600) == [.scheduleAgain]) // the clock was changed
        #expect(try reasons(3600, Self.config(retention: nil)).isEmpty)
        var weekly = Self.config()
        weekly.sets[0].schedule = .weekly(weekday: 1, hour: 1, minute: 0)
        #expect(try Self.result(Self.plan(#""schedule":{"kind":"weekly","weekday":3,"hour":1,"minute":0}"#, in: weekly, lastSchedule: Self.now - 3 * 86_400)).reasons == [.scheduleAgain])
    }

    // MARK: - Refused

    @Test func aChangeOfOlderSettingsIsRefused() throws {
        #expect(try Self.plan(#""name":"Papers""#, basedOn: String(repeating: "a", count: 64)) == .refused(.changedThere))
        for edit: (inout BackupSet) -> Void in [
            { $0.name = "Other" }, { $0.sources.append("/new") }, { $0.schedule = .hourly(minute: 1) }, { $0.retention = nil },
        ] {
            var config = Self.config()
            let change = try Self.change(#""name":"Papers""#, in: config)
            edit(&config.sets[0])
            #expect(change.plan(in: config, for: "laptop", lastSchedule: nil, now: Self.now) == .refused(.changedThere))
        }
        // What the console can't change is none of its business.
        var config = Self.config()
        let change = try Self.change(#""name":"Papers""#, in: config)
        config.sets[0].excludes = ["*.tmp"]
        #expect(try Self.result(change.plan(in: config, for: "laptop", lastSchedule: nil, now: Self.now)).set.excludes == ["*.tmp"])
    }

    @Test func whatIsAlreadySoIsDone() throws {
        #expect(try Self.plan(#""name":"Documents""#, basedOn: "old") == .nothingToDo)
        #expect(try Self.plan(#""name":"Documents","# + Self.keep("7", "12"), basedOn: "old") == .nothingToDo)
    }

    @Test(arguments: [
        #""name":"""#, #""name":" Papers""#, #""name":"Pa\u001b[2Jpers""#, #""name":"Pa\u202epers""#, #""name":null"#, #""name":7"#,
        #""name":"\#(String(repeating: "a", count: 201))""#,
        #""folders":[]"#, #""folders":["Documents"]"#, #""folders":["/a/../b"]"#, #""folders":["/a","/a"]"#, #""folders":["/a\nb"]"#, #""folders":[""]"#,
        #""folders":["/a\u200bb"]"#, #""folders":"/a""#, #""folders":["/\#(String(repeating: "a", count: 1000))"]"#,
        #""schedule":{"kind":"everyMinutes","minutes":1}"#, #""schedule":{"kind":"daily","hour":24,"minute":0}"#, #""schedule":{"kind":"daily","hour":1}"#,
        #""schedule":{"kind":"weekly","weekday":0,"hour":1,"minute":0}"#, #""schedule":{"kind":"yearly"}"#, #""schedule":{"kind":"everyMinutes","minutes":1e30}"#,
        #""keep":{"last":0,"hourly":null,"daily":null,"weekly":null,"monthly":null,"yearly":null}"#,
        #""keep":{"last":-1,"hourly":null,"daily":7,"weekly":null,"monthly":12,"yearly":null}"#,
        #""keep":{"daily":7}"#, #""keep":{"last":null,"hourly":null,"daily":7,"weekly":null,"monthly":12,"yearly":null,"within":"1d"}"#, #""keep":[]"#, "",
    ])
    func nonsenseIsRefused(_ fields: String) throws {
        #expect(try Self.plan(fields) == .refused(.notValid))
    }

    /// Doing the half that is known would not be what someone asked for.
    @Test(arguments: [#""name":"Papers","excludes":[]"#, #""destinations":[]"#, #""purgeExcludes":["*"],"name":"Papers""#, #""enabled":false"#, #""postBackup":"rm -rf /""#])
    func anythingElseIsRefused(_ fields: String) throws {
        #expect(try Self.plan(fields) == .refused(.notChangeable))
    }

    @Test func aSetThatIsNotBackedUpHereIsRefused() throws {
        #expect(try Self.plan(#""name":"Papers""#, in: Self.config(machines: ["laptop": .init(enabled: false)])) == .refused(.noSuchSet))
        #expect(try Self.change(#""name":"Papers""#).plan(in: AppConfig(), for: "laptop", lastSchedule: nil, now: Self.now) == .refused(.noSuchSet))
    }

    // MARK: - A configuration that several computers share

    @Test func otherComputersKeepTheirSettings() throws {
        let config = Self.config(machines: ["nas": .init(sources: ["/volume1"])])
        #expect(RemoteSettings.all(in: config, for: "laptop")[Self.setId]?.changeable == [.folders, .schedule])
        #expect(try Self.plan(#""name":"Papers""#, in: config) == .refused(.notChangeable))
        #expect(try Self.plan(Self.keep("14", "12"), in: config) == .refused(.notChangeable))
        #expect(try Self.plan(#""name":"Papers","schedule":{"kind":"hourly","minute":1}"#, in: config) == .refused(.notChangeable))

        let plan = try Self.plan(#""folders":["/home/sam"],"schedule":{"kind":"daily","hour":3,"minute":0}"#, in: config)
        guard case .needsYes(let changed, [.folders]) = plan else { Issue.record("\(plan)"); return }
        #expect(changed.resolved(for: "nas") == config.resolved(for: "nas"))
        #expect(changed.resolved(for: "other") == config.resolved(for: "other"))
        let set = try #require(changed.resolved(for: "laptop").config.sets.first)
        #expect(set.sources == ["/home/sam"])
        #expect(set.schedule == .daily(hour: 3, minute: 0))
    }

    /// Otherwise the change would be saved and have no effect.
    @Test func anOverrideForThisComputerIsWhatChanges() throws {
        let config = Self.config(machines: ["laptop": .init(sources: ["/srv"], schedule: .hourly(minute: 5))])
        #expect(RemoteSettings.all(in: config, for: "laptop")[Self.setId]?.folders == ["/srv"])
        let (set, _) = try Self.result(Self.plan(#""folders":["/srv","/etc"],"schedule":{"kind":"hourly","minute":9},"name":"Papers""#, in: config))
        #expect(set.sources == ["/srv", "/etc"])
        #expect(set.schedule == .hourly(minute: 9))
        #expect(set.name == "Papers")
    }

    @Test func anOlderFileOrABorrowedIdIsLeftAlone() throws {
        var config = Self.config()
        #expect(try Self.plan(#""name":"Papers""#, in: config, machine: nil) == .refused(.notChangeable))
        config.version = AppConfig.baselineVersion - 1
        #expect(RemoteSettings.all(in: config, for: "laptop")[Self.setId]?.changeable == [])
        #expect(try Self.plan(#""name":"Papers""#, in: config) == .refused(.notChangeable))
    }

    // MARK: - Reading

    @Test func oneThatCannotBeReadDoesNotHideTheOthers() throws {
        let body = #"{"data":[{"id":"x"},\#(Self.json(#""schedule":{"kind":"lunar"}"#, id: 4)),\#(Self.json(#""name":"Papers""#, id: 5))],"later":1}"#
        let changes = try RemoteChange.read(Data(body.utf8))
        #expect(changes.map(\.id) == [4, 5])
        #expect(changes.map(\.refusal) == [.notValid, nil])
        #expect(changes[1].askedAt == Date(timeIntervalSince1970: 1_772_355_600))
        for body in ["", "[]", "<html>", #"{"data":{}}"#, #"{"data":null}"#] {
            #expect(throws: ConsoleError.unexpectedAnswer) { try RemoteChange.read(Data(body.utf8)) }
        }
    }

    @Test func aNameCannotMoveTheCursor() throws {
        let body = Self.json("").replacingOccurrences(of: "Alex Rivera", with: #"A\u001b[2Jlex\u202e"#)
        #expect(try RemoteChange.read(Data(#"{"data":[\#(body)]}"#.utf8)).first?.askedBy == "A[2Jlex")
    }

    // MARK: - The version

    @Test func theVersionChangesWithEachSetting() {
        let base = RemoteSettings(name: "a", folders: ["/a", "/b"], schedule: .hourly(minute: 1), keep: nil, changeable: [])
        var others = [base, base, base, base]
        others[0].name = "b"
        others[1].folders = ["/a/b"]
        others[2].schedule = .everyMinutes(60)
        others[3].keep = RetentionPolicy(keepLast: 1)
        #expect(Set(([base] + others).map(\.version)).count == 5)
        #expect(base.version.wholeMatch(of: /[a-f0-9]{64}/) != nil)
        var free = base
        free.changeable = [.name]
        #expect(free.version == base.version)
    }
}
