import Foundation
import Testing
@testable import ResticStationCore

/// Fetching, doing, refusing and answering, against a console that behaves
/// and one that doesn't. The threat list is in `docs/web-console.md`.
@Suite final class RemoteChangesTests {
    typealias Settings = RemoteSettingsTests
    let world: ConsoleServiceTests
    var paths: AppPaths { world.paths }
    var console: FakeConsole { world.console }
    var store: ConfigStore { ConfigStore(paths: paths) }

    init() throws {
        world = try ConsoleServiceTests()
        try store.save(Settings.config())
    }

    private var machine: String { get throws { let id = try RemoteSettings.machineId(paths: paths); return try #require(id) } }

    private func allowed() async throws -> ConsoleService {
        let service = world.service()
        let made = try await world.connect(service)
        let connection = try #require(made)
        try service.allowChanges(true, over: connection.secretId)
        console.changes = []
        return service
    }

    private func ask(_ fields: String, id: Int = 1, basedOn: String? = nil) throws {
        console.changes = [Settings.json(fields, in: try store.snapshot().config, id: id, basedOn: basedOn, machine: try machine)]
    }

    private func checkIn(_ service: ConsoleService, ifDue: Bool = false) async throws -> ConsoleService.CheckIn {
        let paths = paths
        return try await service.checkIn(ifDue: ifDue) {
            let settings = (try? RemoteSettings.current(paths: paths)) ?? [:]
            return ConsoleStatus(needsAttention: false, sets: settings.map { id, settings in
                .init(
                    id: id, name: settings.name, schedule: settings.schedule, needsAttention: false, running: false,
                    nextDue: nil, destinations: [], settings: settings
                )
            })
        }
    }

    private func set() throws -> BackupSet { let config = try store.snapshot().config; return try #require(config.sets.first) }
    private func log() throws -> [RemoteChangeLog.Entry] { try RemoteChangeLog.load(paths).entries }
    private func reported() throws -> [String: Any] {
        let sets = console.checkIns.last?.body["sets"] as? [[String: Any]]
        return try #require(sets?.first)
    }

    // MARK: - Off until someone allows it

    @Test func nothingIsFetchedOrToldUntilSomeoneAllowsIt() async throws {
        let service = world.service()
        try await world.connect(service)
        try ask(#""name":"Papers""#)
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(!console.requests.contains { $0.what.contains("settings-changes") })
        #expect(console.checkIns.last?.body["remoteChanges"] as? Bool == false)
        #expect(try reported()["settings"] == nil)
        #expect(!console.requests.contains { $0.input.contains("/home/sam") })
        await #expect(throws: ConsoleError.changesOff) { try await service.waitingChanges() }
        #expect(try set().name == "Documents")
    }

    @Test func aConnectionFromBeforeThisAllowsNothing() throws {
        try Data(#"{"version":1,"address":"https://console.example.com","owner":{"name":"Alex","email":"alex@example.com"},"secretId":"6F9619FF-8B86-D011-B42D-00C04FC964AA","connectedAt":"2026-01-01T00:00:00.000Z","confirmed":true,"ended":false,"sentRuns":0}"#.utf8)
            .write(to: paths.consoleFile)
        #expect(try world.connection().allowsChanges == false)
    }

    /// The yes was for that person on that console.
    @Test func anotherConnectionNeedsItsOwnYes() async throws {
        let service = try await allowed()
        let first = try world.connection().secretId
        _ = try await service.disconnect()
        #expect(throws: ConsoleError.notConnectedHere) { try service.allowChanges(true, over: first) }
        try await world.connect(service)
        #expect(try world.connection().allowsChanges == false)
        #expect(throws: ConsoleError.notConnectedHere) { try service.allowChanges(true, over: first) }
        #expect(try world.connection().allowsChanges == false)
    }

    @Test func turningItOffEndsIt() async throws {
        let service = try await allowed()
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(try reported()["settings"] != nil)
        try service.allowChanges(false, over: try world.connection().secretId)
        try ask(#""name":"Papers""#)
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(console.checkIns.last?.body["remoteChanges"] as? Bool == false)
        #expect(try reported()["settings"] == nil)
        #expect(try set().name == "Documents")
    }

    // MARK: - Doing it

    @Test func aChangeIsMadeAndTheReportHasIt() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(try set().name == "Papers")
        #expect(console.answers == ["1 applied"])
        #expect(try reported()["name"] as? String == "Papers")
        let sent = try reported()["settings"] as? [String: Any]
        let settings = try #require(sent)
        #expect(settings["version"] as? String == RemoteSettings.all(in: try store.snapshot().config, for: try machine)[Settings.setId]?.version)
        #expect(settings["folders"] as? [String] == ["/home/sam/Documents", "/home/sam/Letters"])
        #expect((settings["keep"] as? [String: Any])?.count == 6)
        #expect(settings["changeable"] as? [String] == ["name", "folders", "schedule", "keep"])

        let entries = try log()
        let entry = try #require(entries.first)
        #expect(entry.outcome == .applied)
        #expect(entry.askedBy == "Alex Rivera")
        #expect(entry.approved == false)
        #expect(entry.before == .init(name: "Documents"))
        #expect(entry.after == .init(name: "Papers"))
    }

    @Test(arguments: [
        (#""folders":["/etc"]"#, nil, "1 waiting"), (#""name":"Papers""#, "a", "1 refused changed_there"),
        (#""name":"""#, nil, "1 refused not_valid"), (#""excludes":["*"]"#, nil, "1 refused not_changeable"),
    ] as [(String, String?, String)])
    func otherwiseNothingChanges(_ fields: String, _ basedOn: String?, _ answer: String) async throws {
        let service = try await allowed()
        let before = try Data(contentsOf: paths.configFile)
        try ask(fields, basedOn: basedOn)
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(console.answers == [answer])
        #expect(try Data(contentsOf: paths.configFile) == before)
        #expect(try log().map(\.outcome) == (answer == "1 waiting" ? [] : [.refused]))
    }

    /// The next backup is due at `schedule`, counted from the last one.
    @Test func aSoonerBackupWaitsAndALaterOneDoesNot() async throws {
        let service = try await allowed()
        var config = try store.snapshot().config
        config.sets[0].schedule = .everyMinutes(1440)
        try store.save(config)
        let started = world.clock.now - 3600
        _ = try StateStore(paths: paths).updateScheduleState(setId: Settings.setId) { $0.lastBackupStart = started }
        try ask(#""schedule":{"kind":"everyMinutes","minutes":10080}"#)
        _ = try await checkIn(service)
        #expect(try set().schedule == .everyMinutes(10_080))
        try ask(#""schedule":{"kind":"weekly","weekday":3,"hour":1,"minute":0}"#, id: 2)
        let waiting = try await service.waitingChanges()
        #expect(waiting.map(\.reasons) == [[.sooner]])
        #expect(try set().schedule == .everyMinutes(10_080))
        try Data("{".utf8).write(to: paths.stateDir.appendingPathComponent("schedule-state.json"))
        #expect(try await service.waitingChanges().map(\.reasons) == [[.sooner]])
        #expect(console.answers == ["1 applied", "2 waiting", "2 waiting"])
    }

    /// One that is done by itself must not spoil the yes for another one.
    @Test func severalAtOnceCanAllBeDecided() async throws {
        let service = try await allowed()
        var config = try store.snapshot().config
        let ids = [UUID(), UUID()]
        config.sets += ids.map { id in
            BackupSet(
                id: id, name: "More", sources: ["/more"], schedule: .daily(hour: 1, minute: 0),
                destinations: [Destination(id: UUID(), label: "Office", repoURL: "/srv/\(id)", isPrimary: true)]
            )
        }
        try store.save(config)
        let settings = RemoteSettings.all(in: config, for: try machine)
        func change(_ id: Int, _ set: UUID, _ fields: String) -> String {
            #"{"id":\#(id),"setId":"\#(set.uuidString)","basedOn":"\#(settings[set]!.version)","askedBy":"Alex",\#(fields)}"#
        }
        console.changes = [
            change(1, Settings.setId, #""folders":["/etc"]"#), change(2, ids[0], #""folders":["/srv"]"#), change(3, ids[1], #""name":"Papers""#),
            // A second one for the same set waits for the next time.
            change(4, ids[1], #""name":"Letters""#),
        ]
        let first = try await service.waitingChanges()
        #expect(first.map(\.change.id) == [1, 2])
        #expect(console.answers == ["3 applied", "1 waiting", "2 waiting"])
        #expect(try await service.decide(first[0], yes: true) == .applied)
        #expect(try await service.decide(first[1], yes: true) == .changedMeanwhile)
        console.changes = [change(2, ids[0], #""folders":["/srv"]"#)]
        let second = try await service.waitingChanges()
        #expect(try await service.decide(try #require(second.first), yes: true) == .applied)
        #expect(try store.snapshot().config.sets.map(\.sources) == [["/etc"], ["/srv"], ["/more"]])
    }

    /// Someone else is writing `config.json` right then.
    @Test func aLockedConfigurationIsTriedAgain() async throws {
        _ = try await allowed()
        try ask(#""name":"Papers""#)
        let lock = FileLock(path: paths.configLockFile, trustedRoot: paths.root), clock = world.clock, asked = console, count = RemoteCount()
        let service = world.service(now: {
            // The third time is after it was read, for the line in the log.
            if asked.requests.last?.what == "GET /settings-changes" {
                count.times += 1
                if count.times == 3 { _ = lock.acquire() }
            }
            return clock.now
        })
        await #expect(throws: ConfigStoreError.writeLockBusy(path: paths.configLockFile.path)) { try await service.waitingChanges() }
        lock.release()
        #expect(count.times >= 3)
        #expect(try set().name == "Documents")
        #expect(try log() == [])
        #expect(console.answers == [])
        #expect(try await checkIn(world.service()) == .done(runs: 0))
        #expect(try set().name == "Papers")
    }

    // MARK: - A console that is away, old or broken

    @Test(arguments: [
        .http(404, "{}"), .http(500, ""), .http(200, "<html>"), .http(200, #"{"data":7}"#), .http(401, "{}"), .curl(28), .http(429, "{}"),
    ] as [FakeConsole.Reply])
    func theReportGoesOutAnyway(_ reply: FakeConsole.Reply) async throws {
        let service = try await allowed()
        console.replace = { $0.what == "GET /settings-changes" ? reply : nil }
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(console.checkIns.count == 1)
        #expect(try set().name == "Documents")
    }

    @Test func anEndedConnectionEndsHereToo() async throws {
        let service = try await allowed()
        console.replace = { $0.what == "GET /settings-changes" ? FakeConsole.notConnected : nil }
        #expect(try await checkIn(service) == .ended)
        #expect(console.checkIns.isEmpty)
    }

    /// What was done stays done, and isn't done again.
    @Test func aLostAnswerIsSaidAgain() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        console.replace = { $0.what.hasSuffix("/answer") ? .curl(28) : nil }
        #expect(try await checkIn(service) == .done(runs: 0))
        // Someone here changes it back before the console heard of it.
        var config = try store.snapshot().config
        config.sets[0].name = "Documents"
        try store.save(config)
        console.replace = nil
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(console.answers == ["1 applied", "1 applied"])
        #expect(try set().name == "Documents")
        #expect(try log().count == 1)
    }

    /// Stopped between saving the settings and writing down that it did.
    @Test func anInterruptedChangeIsRecognised() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        console.replace = { $0.what.hasSuffix("/answer") ? .curl(28) : nil }
        _ = try await checkIn(service)
        var file = try RemoteChangeLog.load(paths)
        file.entries[0].outcome = .started
        try file.save(paths)
        console.replace = nil
        _ = try await checkIn(service)
        #expect(console.answers.last == "1 applied")
        #expect(try log().map(\.outcome) == [.applied])
        #expect(try log().first?.before == .init(name: "Documents"))
    }

    /// It may have been saved, and then undone by someone here.
    @Test func anInterruptedChangeIsNotDoneAgain() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        console.replace = { $0.what.hasSuffix("/answer") ? .curl(28) : nil }
        _ = try await checkIn(service)
        var file = try RemoteChangeLog.load(paths)
        file.entries[0].outcome = .started
        try file.save(paths)
        var config = try store.snapshot().config
        config.sets[0].name = "Documents"
        try store.save(config)
        console.replace = nil
        _ = try await checkIn(service)
        #expect(console.answers.last == "1 refused other")
        #expect(try set().name == "Documents")
        #expect(try log().map(\.outcome) == [.started])
    }

    @Test func aLogThatCannotBeReadStopsChangesAndNotReports() async throws {
        let service = try await allowed()
        try Data("{".utf8).write(to: paths.remoteChangesFile)
        try ask(#""name":"Papers""#)
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(try set().name == "Documents")
        #expect(console.answers.isEmpty)
        await #expect(throws: ConsoleError.damagedLog(paths.remoteChangesFile.path)) { try await service.waitingChanges() }
        #expect(try Data(contentsOf: paths.remoteChangesFile) == Data("{".utf8))
    }

    @Test func aBusyConfigurationIsTriedAgain() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.configFile.path)
        let paths = paths
        // Someone here saves at the worst moment: after it was read.
        let first = RemoteOnce()
        console.replace = { request in
            if request.what == "GET /settings-changes", await first.go() {
                var config = try! ConfigStore(paths: paths).snapshot().config
                config.sets[0].excludes = ["*.tmp"]
                try! ConfigStore(paths: paths).save(config)
            }
            return nil
        }
        _ = try await checkIn(service)
        #expect(try set().name == "Papers")
        #expect(try set().excludes == ["*.tmp"])
    }

    /// Someone here saves between the check and the save.
    @Test func whatSomeoneSavesHereMeanwhileIsKept() async throws {
        _ = try await allowed()
        try ask(#""name":"Papers""#)
        let store = store, clock = world.clock
        let service = world.service(now: {
            if var config = try? store.snapshot().config {
                config.sets[0].stalenessWarningDays += 1
                try? store.save(config)
            }
            return clock.now
        })
        let before = try set().stalenessWarningDays
        #expect(try await checkIn(service) == .done(runs: 0))
        #expect(try set().name == "Documents")
        #expect(try set().stalenessWarningDays > before)
        #expect(console.answers == [])
        #expect(try log() == [])
        #expect(try await checkIn(world.service()) == .done(runs: 0))
        #expect(try set().name == "Papers")
        #expect(console.answers == ["1 applied"])
    }

    // MARK: - A yes here

    /// The app shows a banner for it, without asking the console.
    @Test func aCheckInRecordsWhetherAYesIsNeeded() async throws {
        let service = try await allowed()
        #expect(try world.connection().asksForYes == false)
        try ask(#""folders":["/home/sam"]"#)
        _ = try await checkIn(service)
        #expect(try world.connection().waitingChanges == 1)
        #expect(try world.connection().asksForYes)
        // The console can't be asked, so it is still the last thing known.
        console.replace = { $0.what == "GET /settings-changes" ? .http(500, "") : nil }
        console.changes = []
        _ = try await checkIn(service)
        #expect(try world.connection().asksForYes)
        console.replace = nil
        _ = try await checkIn(service)
        #expect(try world.connection().asksForYes == false)
        try ask(#""folders":["/home/sam"]"#)
        _ = try await checkIn(service)
        var ended = try world.connection()
        #expect(ended.asksForYes)
        ended.ended = true
        #expect(!ended.asksForYes)
        // Allowed again, nobody knows yet whether something still waits.
        for allowed in [false, true] {
            try service.allowChanges(allowed, over: try world.connection().secretId)
            #expect(try world.connection().asksForYes == false)
        }
    }

    private func waiting(_ service: ConsoleService, _ fields: String = #""folders":["/home/sam"]"#) async throws -> ConsoleService.WaitingChange {
        try ask(fields)
        let waiting = try await service.waitingChanges()
        return try #require(waiting.first)
    }

    @Test func aYesDoesWhatWasShown() async throws {
        let service = try await allowed()
        let waiting = try await waiting(service, #""folders":["/home/sam"],"# + Settings.keep("7", "6"))
        #expect(waiting.reasons == [.folders, .fewerBackups])
        #expect(waiting.set.retention == RetentionPolicy(keepDaily: 7, keepMonthly: 6)) // what the preview is made with
        #expect(try set().sources.count == 2)
        #expect(try await service.decide(waiting, yes: true) == .applied)
        #expect(try set().sources == ["/home/sam"])
        #expect(try set().retention == RetentionPolicy(keepDaily: 7, keepMonthly: 6))
        #expect(console.answers == ["1 waiting", "1 applied"])
        #expect(try log().map(\.approved) == [true])
    }

    /// The check-in after the last review may still be running.
    @Test func aReviewWaitsForACheckInToEnd() async throws {
        let service = try await allowed()
        try ask(#""folders":["/home/sam"]"#)
        let lock = ConsoleStore(paths: paths).lock, waits = Waits()
        let patient = ConsoleService(
            paths: paths, client: service.client, secrets: service.secrets, computer: service.computer,
            identity: service.identity, now: service.now, pause: { if waits.next($0) == 3 { lock.release() } }
        )
        guard case .acquired = lock.acquire() else { Issue.record("no lock"); return }
        let waiting = try #require(try await patient.waitingChanges().first)
        #expect(waits.count == 3)
        guard case .acquired = lock.acquire() else { Issue.record("no lock"); return }
        await #expect(throws: ConsoleError.busy) { try await patient.decide(waiting, yes: true) }
        #expect(waits.count == 23 && waits.seconds == 11.5) // ten more
        lock.release()
        #expect(try await patient.decide(waiting, yes: true) == .applied)
    }

    @Test func aNoIsKeptEvenWhenTheConsoleIsAway() async throws {
        let service = try await allowed()
        let waiting = try await waiting(service)
        console.replace = { _ in .curl(7) }
        #expect(try await service.decide(waiting, yes: false) == .refused(.saidNo))
        console.replace = nil
        #expect(try await service.waitingChanges().isEmpty)
        #expect(console.answers.last == "1 refused said_no")
        #expect(try set().sources.count == 2)
        #expect(try log().map(\.refusal) == [.saidNo])
    }

    @Test func aYesDoesNotCountForSomethingElse() async throws {
        let service = try await allowed()
        let shown = try await waiting(service)

        // Taken back, or replaced under the same number.
        console.changes = []
        #expect(try await service.decide(shown, yes: true) == .gone)
        try ask(#""folders":["/etc"]"#)
        #expect(try await service.decide(shown, yes: true) == .gone)
        // The console can't be asked.
        console.replace = { $0.what == "GET /settings-changes" ? .curl(7) : nil }
        await #expect(throws: ConsoleError.self) { try await service.decide(shown, yes: true) }
        console.replace = nil
        #expect(try set().sources.count == 2)

        // Anything at all changed here meanwhile.
        try ask(#""folders":["/home/sam"]"#)
        var config = try store.snapshot().config
        config.sets[0].excludes = ["*.tmp"]
        try store.save(config)
        #expect(try await service.decide(shown, yes: true) == .changedMeanwhile)
        #expect(try set().sources.count == 2)
        #expect(try log().isEmpty)

        // What this computer is, too.
        let again = try await waiting(service)
        var machineFile = try Data(contentsOf: paths.machineFile)
        machineFile.append(Data("\n".utf8))
        try machineFile.write(to: paths.machineFile)
        #expect(try await service.decide(again, yes: true) == .changedMeanwhile)
    }

    @Test func aYesDoesNotCountAfterItWasTurnedOffOrConnectedAnew() async throws {
        let service = try await allowed()
        let shown = try await waiting(service)
        try service.allowChanges(false, over: try world.connection().secretId)
        await #expect(throws: ConsoleError.changesOff) { try await service.decide(shown, yes: true) }
        // Allowed again, over the same connection.
        try service.allowChanges(true, over: try world.connection().secretId)
        #expect(try await service.decide(shown, yes: true) == .gone)
        _ = try await service.disconnect()
        try await world.connect(service)
        try service.allowChanges(true, over: try world.connection().secretId)
        #expect(try await service.decide(shown, yes: true) == .gone)
        #expect(try set().sources.count == 2)
    }

    /// Allowing it when it is allowed already takes nothing away.
    @Test func allowingTwiceKeepsAnOpenQuestion() async throws {
        let service = try await allowed()
        let shown = try await waiting(service)
        try service.allowChanges(true, over: try world.connection().secretId)
        #expect(try await service.decide(shown, yes: true) == .applied)
    }

    /// Two people, or two windows, look at the same question.
    @Test(arguments: [true, false])
    func theFirstDecisionStays(_ first: Bool) async throws {
        let service = try await allowed()
        let shown = try await waiting(service), alsoShown = try await waiting(service)
        console.replace = { $0.what.hasSuffix("/answer") ? .curl(28) : nil } // so the console still offers it
        _ = try await service.decide(shown, yes: first)
        let before = try log()
        #expect(try await service.decide(alsoShown, yes: !first) == .decidedAlready)
        #expect(try log() == before)
        #expect(try set().sources == (first ? ["/home/sam"] : ["/home/sam/Documents", "/home/sam/Letters"]))
    }

    @Test func aCopyOfTheDataFolderChangesNothing() async throws {
        _ = try await allowed()
        try ask(#""name":"Papers""#)
        let copy = world.service(identity: "another one")
        await #expect(throws: ConsoleError.copied) { try await copy.waitingChanges() }
        #expect(try await checkIn(copy) == .failed(.copied))
        #expect(try set().name == "Documents")
    }

    // MARK: - The log

    @Test func nonsenseDoesNotPushOutWhatWasChanged() throws {
        var log = RemoteChangeLog()
        let connection = UUID()
        for id in 0..<(RemoteChangeLog.most + 20) {
            let body = Settings.json(#""name":"Papers""#, id: id)
            let change = try Settings.single(body)
            log[change, over: connection] = .init(
                at: Date(), connection: connection, changeId: id, setId: change.setId, setName: nil, askedBy: "x",
                outcome: id < 10 ? .applied : .refused, approved: false
            )
        }
        #expect(log.entries.count == RemoteChangeLog.most)
        #expect(log.entries.filter { $0.outcome == .applied }.count == 10)
    }

    /// Otherwise a yes in another window would still count after it.
    @Test func aNoStaysInAFullLog() throws {
        var log = RemoteChangeLog()
        let connection = UUID()
        // Made, then a no, then nonsense, and one more no.
        let most = RemoteChangeLog.most
        for id in 0...most + 1 {
            let change = try Settings.single(Settings.json(#""name":"Papers""#, id: id))
            log[change, over: connection] = .init(
                at: Date(), connection: connection, changeId: id, setId: change.setId, setName: nil, askedBy: "x",
                outcome: id < most - 1 ? .applied : .refused, refusal: id < most - 1 ? nil : id == most ? .notValid : .saidNo,
                approved: false
            )
            #expect(log.entries.last?.changeId == id)
        }
        #expect(log.entries.count == most)
        #expect(log.entries.suffix(2).map(\.changeId) == [most - 1, most + 1])
        #expect(log.entries.first?.changeId == 1)
    }

    @Test func theLogIsPrivate() async throws {
        let service = try await allowed()
        try ask(#""name":"Papers""#)
        _ = try await checkIn(service)
        #expect(try FileManager.default.attributesOfItem(atPath: paths.remoteChangesFile.path)[.posixPermissions] as? Int == 0o600)
    }

    // MARK: - The report

    @Test func settingsThatTheConsoleWouldRefuseAreLeftOut() {
        func report(_ settings: RemoteSettings, sets: Int = 1) -> ConsoleReport {
            ConsoleReport(
                status: ConsoleStatus(needsAttention: false, sets: (0..<sets).map { _ in
                    .init(id: UUID(), name: "x", schedule: .hourly(minute: 1), needsAttention: false, running: false, nextDue: nil, destinations: [], settings: settings)
                }),
                runs: [], moreRuns: false, computer: ConsoleComputer(name: "nas", version: "1"), now: Date(), allowsChanges: true
            )
        }
        var settings = RemoteSettings(name: "x", folders: ["/a"], schedule: .hourly(minute: 1), keep: nil, changeable: [])
        #expect(report(settings).sets?.first?.settings != nil)
        settings.keep = RetentionPolicy(keepLast: -1)
        #expect(report(settings).sets?.first?.settings == nil)
        settings.keep = nil
        settings.folders = (0..<101).map { "/\($0)" }
        #expect(report(settings).sets?.first?.settings == nil)
        settings.folders = ["/" + String(repeating: "a", count: 1000)]
        #expect(report(settings).sets?.first?.settings == nil)
        // Too much altogether: the sets matter more.
        settings.folders = (0..<100).map { _ in "/" + String(repeating: "a", count: 990) }
        #expect(report(settings, sets: 7).sets?.first?.settings != nil)
        let large = report(settings, sets: 9)
        #expect(large.sets?.count == 9)
        #expect(large.sets?.first?.settings == nil)
        #expect(large.partialConfiguration == false)
    }
}

private actor RemoteOnce {
    private var done = false
    func go() -> Bool { defer { done = true }; return !done }
}

private final class RemoteCount: @unchecked Sendable {
    var times = 0
}

private final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    private var waited: TimeInterval = 0
    var count: Int { lock.withLock { made } }
    var seconds: TimeInterval { lock.withLock { waited } }
    func next(_ seconds: TimeInterval) -> Int { lock.withLock { made += 1; waited += seconds; return made } }
}
