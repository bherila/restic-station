import Foundation
import Testing
@testable import ResticStationCore

/// Connecting and checking in, against a console that behaves as described
/// and one that doesn't. The threat list is in `docs/web-console.md`.
@Suite final class ConsoleServiceTests {
    static let setId = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    static let destId = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964F0")!
    static let address = "https://console.example.com"

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = Date(timeIntervalSince1970: 1_772_359_200)
        var now: Date { lock.lock(); defer { lock.unlock() }; return time }
        func advance(_ seconds: TimeInterval) { lock.lock(); time += seconds; lock.unlock() }
    }

    final class Heard: @unchecked Sendable {
        var codes: [ConsoleService.Code] = []
        var owners: [ConsoleConnection.Owner] = []
        var statusAsked = 0
        var hourly: [Bool] = []
        var hourlyWithoutLock = 0
    }

    let paths: AppPaths
    let console = FakeConsole()
    let secrets = FakeSecretStore(defaultPassword: nil)
    let clock = Clock()
    let heard = Heard()

    init() throws {
        paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("console-\(UUID().uuidString)"))
        try paths.ensureDirectories()
    }

    deinit { try? FileManager.default.removeItem(at: paths.root) }

    func service(
        identity: String? = "this one", curl: String? = "/usr/bin/curl", now: (@Sendable () -> Date)? = nil
    ) -> ConsoleService {
        let clock = clock, heard = heard, paths = paths
        return ConsoleService(
            paths: paths, client: ConsoleClient(runner: console, curl: curl), secrets: secrets,
            computer: ConsoleComputer(name: "nas", version: "1.2.3"), identity: identity,
            now: now ?? { clock.now }, pause: { clock.advance($0) },
            hourly: {
                heard.hourly.append($0)
                if ConsoleStore(paths: paths).lock.acquire() != .busy { heard.hourlyWithoutLock += 1 }
            }
        )
    }

    @discardableResult
    func connect(_ service: ConsoleService? = nil, agree: Bool = true) async throws -> ConsoleConnection? {
        let heard = heard
        return try await (service ?? self.service()).connect(to: Self.address) { heard.codes.append($0) } agree: {
            heard.owners.append($0)
            return agree
        }
    }

    static let status = ConsoleStatus(needsAttention: false, sets: [.init(
        id: setId, name: "Documents", schedule: .daily(hour: 2, minute: 30), needsAttention: false, running: false,
        nextDue: .distantPast, destinations: [.init(id: destId, label: "Office", primary: true, reachable: nil)],
        firstBackupOverdue: true
    )])

    func checkIn(ifDue: Bool = false, _ service: ConsoleService? = nil) async throws -> ConsoleService.CheckIn {
        let heard = heard
        return try await (service ?? self.service()).checkIn(ifDue: ifDue) { heard.statusAsked += 1; return Self.status }
    }

    func connection() throws -> ConsoleConnection { try #require(try ConsoleStore(paths: paths).load()) }

    static func run(_ id: String, start: TimeInterval = 0, status: RunStatus = .success, error: String? = nil) -> RunIndexEntry {
        RunIndexEntry(
            runId: id, kind: .backup, setId: setId, destId: destId, groupId: id, status: status,
            start: Date(timeIntervalSince1970: 1_772_300_000 + start), end: Date(timeIntervalSince1970: 1_772_350_000),
            trigger: .scheduled, snapshotId: "abcdef12", filesNew: 1, filesChanged: 2, dataAdded: 3, errorSummary: error
        )
    }

    func record(_ runs: RunIndexEntry...) throws { try append(runs.map { try Self.line($0) }) }

    static func line(_ run: RunIndexEntry) throws -> Data {
        let encoder = JSONEncoder() // as RunStore writes them
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(ConfigStore.makeISO8601Formatter().string(from: date))
        }
        return try encoder.encode(run)
    }

    func append(_ lines: [Data]) throws {
        var data = (try? Data(contentsOf: paths.runsIndexFile)) ?? Data()
        for line in lines { data += line + Data("\n".utf8) }
        try data.write(to: paths.runsIndexFile)
    }

    func sentIds() -> [[String]] {
        console.checkIns.map { ($0.body["runs"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
    }

    // MARK: - Connecting

    @Test func connectsAfterAYesFromBothSides() async throws {
        let result = try #require(try await connect())

        #expect(heard.codes.map(\.code) == ["ABCD-EFGH"])
        // Built here: a console can't send the person somewhere else.
        #expect(heard.codes.map(\.enterAt) == ["https://console.example.com/computers/add"])
        #expect(heard.owners == [.init(name: "Alex Rivera", email: "alex@example.com")])
        #expect(result.confirmed)
        #expect(try connection() == result)
        #expect(console.requests.map(\.what) == [
            "POST /connection", "GET /connection", "GET /connection", "POST /connection/confirm",
        ])
        let key = try await secrets.password(destId: result.secretId)
        #expect(key.wholeMatch(of: /rsc_[A-Za-z0-9_-]{43}/) != nil)
        #expect(Set(console.requests.map(\.key)) == [key])
        let first = try #require(console.requests.first)
        #expect(first.body as? [String: String] == ["name": "nas", "platform": ConsoleComputer(name: "", version: "").platform, "version": "1.2.3"])

        let file = try String(contentsOf: paths.consoleFile, encoding: .utf8)
        #expect(!file.contains(key))
        let mode = try FileManager.default.attributesOfItem(atPath: paths.consoleFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aNoLeavesNothingBehind() async throws {
        #expect(try await connect(agree: false) == nil)
        #expect(console.requests.last?.what == "DELETE /connection")
        #expect(!console.requests.contains { $0.what == "POST /connection/confirm" })
        #expect(try ConsoleStore(paths: paths).load() == nil)
        #expect(console.keys.isEmpty)
    }

    @Test func aCodeThatNobodyUsesExpires() async throws {
        console.replace = { $0.what == "GET /connection" ? .http(200, #"{"data":{"status":"waiting","owner":null}}"#) : nil }
        await #expect(throws: ConsoleError.codeExpired) { try await connect() }
        #expect(heard.owners.isEmpty)
        #expect(try ConsoleStore(paths: paths).load() == nil)
    }

    /// Cancel in the app. The code must stop working at once.
    @Test func cancellingTakesTheCodeBack() async throws {
        let service = ConsoleService(
            paths: paths, client: ConsoleClient(runner: console, curl: "/usr/bin/curl"), secrets: secrets,
            computer: ConsoleComputer(name: "nas", version: "1"), identity: "this one", now: { Date() },
            pause: { _ in throw CancellationError() }
        )
        await #expect(throws: CancellationError.self) { try await connect(service) }
        #expect(console.requests.map(\.what) == ["POST /connection", "DELETE /connection"])
        #expect(try ConsoleStore(paths: paths).load() == nil)
    }

    /// The same when Cancel comes just as someone has typed it in.
    @Test func cancellingAtTheQuestionTakesTheCodeBack() async throws {
        let service = service(), address = Self.address
        let work = Task { @Sendable in
            try await service.connect(to: address) { _ in } agree: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        #expect(try await work.value == nil)
        #expect(console.requests.last?.what == "DELETE /connection")
        #expect(try ConsoleStore(paths: paths).load() == nil)
    }

    /// The console, or the network, drops out while a person types the code.
    @Test func waitingSurvivesAShortFailure() async throws {
        let console = console
        console.replace = { request in
            let polls = console.requests.filter { $0.what == "GET /connection" }.count
            return request.what != "GET /connection" ? nil : polls == 1 ? .curl(7) : polls == 2 ? .http(503, "") : nil
        }
        #expect(try await connect()?.confirmed == true)
    }

    /// Agreed here, but the console's answer never arrives. The person's yes
    /// is kept, and the next check-in finishes it.
    @Test func aLostConfirmationIsFinishedByTheNextCheckIn() async throws {
        console.replace = { $0.what == "POST /connection/confirm" ? .curl(28) : nil }
        #expect(try await connect()?.confirmed == false)
        #expect(console.requests.filter { $0.what == "POST /connection/confirm" }.count == 4)

        console.replace = nil
        #expect(try await checkIn() == .done(runs: 0))
        #expect(try connection().confirmed)
    }

    @Test func aSecondConnectionIsRefusedUntilTheFirstEnds() async throws {
        let first = try #require(try await connect())
        await #expect(throws: ConsoleError.alreadyConnected(Self.address)) { try await connect() }

        console.keys = [] // ended on the console
        #expect(try await checkIn() == .ended)
        let second = try #require(try await connect())
        #expect(second.secretId != first.secretId)
        await #expect(throws: SecretStoreError.self) { try await secrets.password(destId: first.secretId) }
    }

    @Test(arguments: [
        FakeConsole.Reply.http(200, "<html>hello</html>"), .http(201, #"{"data":{"code":"\u001b[31mhi"}}"#),
        .http(302, ""), .http(404, "{}"), .raw("no status"), .raw(""),
    ])
    func somethingElseThanAConsole(_ reply: FakeConsole.Reply) async throws {
        console.replace = { _ in reply }
        await #expect(throws: ConsoleError.unexpectedAnswer) { try await connect() }
        #expect(heard.codes.isEmpty)
    }

    /// Text from a console ends up in a terminal.
    @Test func theOwnersNameCannotControlTheTerminal() async throws {
        console.replace = {
            $0.what == "GET /connection"
                ? .http(200, #"{"data":{"status":"claimed","owner":{"name":"A\u001b[2Jlex\nx","email":"\#(String(repeating: "a", count: 5000))"}}}"#) : nil
        }
        try await connect()
        #expect(heard.owners.map(\.name) == ["A[2Jlexx"])
        #expect(heard.owners.map(\.email.count) == [100])
    }

    // MARK: - Disconnecting

    @Test func disconnectingRemovesTheKeyOnBothSides() async throws {
        let connection = try #require(try await connect())
        let ended = try #require(try await service().disconnect())
        #expect(ended.told == .yes)
        #expect(console.keys.isEmpty)
        #expect(try ConsoleStore(paths: paths).load() == nil)
        await #expect(throws: SecretStoreError.self) { try await secrets.password(destId: connection.secretId) }
        #expect(try await service().disconnect() == nil)
    }

    @Test func disconnectingWorksWithoutTheConsoleAndSaysSo() async throws {
        try await connect()
        console.replace = { _ in .curl(7) }
        #expect(try await service().disconnect()?.told == .couldNot)
        #expect(try ConsoleStore(paths: paths).load() == nil)
    }

    // MARK: - Checking in

    @Test func sendsOnlyWhatIsDescribed() async throws {
        try await connect()
        try record(Self.run("r1", status: .failed, error: "Fatal: /Users/alex/Taxes/secret.pdf: no space left on device"))
        #expect(try await checkIn() == .done(runs: 1))

        let request = try #require(console.checkIns.first)
        #expect(Set(request.body.keys) == [
            "sentAt", "nextContactInSeconds", "name", "platform", "version", "needsAttention", "sets", "runs", "moreRuns", "partialConfiguration", "remoteChanges",
        ])
        #expect(request.body["remoteChanges"] as? Bool == false)
        #expect(request.body["partialConfiguration"] as? Bool == false)
        let run = try #require((request.body["runs"] as? [[String: Any]])?.first)
        #expect(Set(run.keys) == [
            "id", "groupId", "kind", "setId", "destinationId", "status", "trigger", "startedAt", "endedAt",
            "filesNew", "filesChanged", "bytesAdded", "problem",
        ])
        #expect(run["problem"] as? String == "storage_full")
        #expect(run["startedAt"] as? String == "2026-02-28T17:33:20Z")
        let set = try #require((request.body["sets"] as? [[String: Any]])?.first)
        #expect(Set(set.keys) == ["id", "name", "schedule", "needsAttention", "running", "destinations", "firstBackupOverdue"])
        #expect(set["firstBackupOverdue"] as? Bool == true)
        #expect((set["schedule"] as? [String: Any])?["kind"] as? String == "daily")
        for secret in ["Taxes", "alex", "abcdef12", "no space"] { #expect(!request.input.contains(secret)) }
    }

    /// Another user of the computer can read argument lists and environments.
    @Test func theKeyIsNeverAnArgument() async throws {
        let connection = try #require(try await connect())
        _ = try await checkIn()
        let key = try await secrets.password(destId: connection.secretId)
        for request in console.requests {
            #expect(request.key == key)
            #expect(!request.argv.contains { $0.contains(key) || $0.contains("console.example.com") })
            #expect(request.env == nil)
            #expect(request.argv.contains("=https"))
            #expect(!request.argv.contains { ["-L", "--location", "-k", "--insecure"].contains($0) })
        }
    }

    /// A long backup ends after one that started later. Sorted by start, it
    /// would be behind the last one sent and never go out.
    @Test func aRunThatStartedEarlierButEndedLaterIsSent() async throws {
        try await connect()
        try record(Self.run("short", start: 3600))
        _ = try await checkIn()
        try record(Self.run("long", start: 0))
        #expect(try await checkIn() == .done(runs: 1))
        #expect(sentIds() == [["short"], ["long"]])
        #expect(try await checkIn() == .done(runs: 0))
    }

    @Test func aCorrectedRunIsSentAgainAndHidesNothing() async throws {
        try await connect()
        try record(Self.run("a"), Self.run("b"))
        _ = try await checkIn()
        try record(Self.run("c"), Self.run("b", status: .failed), Self.run("b", status: .warning))
        _ = try await checkIn()
        #expect(sentIds() == [["a", "b"], ["c", "b"]])
        #expect(console.runs["b"]?["status"] as? String == "warning")
        clock.advance(10)
        #expect(try await checkIn(ifDue: true) == .notDue)
    }

    @Test func manyRunsGoInBatchesOldestFirst() async throws {
        try await connect()
        try append((0..<250).map { try Self.line(Self.run("r\($0)")) })
        #expect(try await checkIn() == .done(runs: 250))
        #expect(sentIds().map(\.count) == [100, 100, 50])
        #expect(console.checkIns.map { $0.body["moreRuns"] as? Bool } == [true, true, false])
        #expect(sentIds().flatMap { $0 } == (0..<250).map { "r\($0)" })
    }

    /// A slow console can't hold this for hours. The rest goes next time.
    @Test func theTimeLimitKeepsWhatWasSent() async throws {
        try await connect()
        try append((0..<250).map { try Self.line(Self.run("r\($0)")) })
        let clock = clock
        console.replace = { _ in clock.advance(40); return nil }
        #expect(try await checkIn() == .done(runs: 200))
        console.replace = nil
        #expect(try await checkIn(ifDue: true) == .done(runs: 50))
        #expect(console.runs.count == 250)
    }

    /// Stopped after the console stored a run and before it was recorded.
    @Test func sendingTwiceChangesNothing() async throws {
        try await connect()
        try record(Self.run("a"))
        let before = try connection()
        _ = try await checkIn()
        try ConsoleStore(paths: paths).save(before)
        _ = try await checkIn()
        #expect(sentIds() == [["a"], ["a"]])
        #expect(console.runs.count == 1)
    }

    @Test func aBrokenEntryHoldsNothingBack() async throws {
        try await connect()
        try append([Data("{broken".utf8)])
        try record(Self.run("a/../b"), Self.run("old", start: -9_000_000_000), Self.run("good"))
        #expect(try await checkIn() == .done(runs: 3))
        #expect(sentIds() == [["good"]])
        #expect(try await checkIn() == .done(runs: 0))
    }

    /// Restored from elsewhere, or cleared.
    @Test func anotherHistoryIsSentWhole() async throws {
        try await connect()
        try record(Self.run("a"), Self.run("b"))
        _ = try await checkIn()
        try FileManager.default.removeItem(at: paths.runsIndexFile)
        #expect(try await checkIn() == .done(runs: 0))
        try record(Self.run("x"), Self.run("y"), Self.run("z"))
        #expect(try await checkIn() == .done(runs: 3))
    }

    @Test func aHistoryThatCannotBeReadNeedsAttention() async throws {
        try await connect()
        try FileManager.default.createDirectory(at: paths.runsIndexFile, withIntermediateDirectories: true)
        #expect(try await checkIn() == .done(runs: 0))
        let body = try #require(console.checkIns.first?.body)
        #expect(body["needsAttention"] as? Bool == true)
        #expect(body["sets"] is NSNull)
        #expect(body["partialConfiguration"] == nil)
    }

    // MARK: - When

    @Test func checksInWhenThereIsNewsOrAfterAnHour() async throws {
        try await connect()
        #expect(try await checkIn(ifDue: true) == .done(runs: 0))
        clock.advance(120)
        #expect(try await checkIn(ifDue: true) == .notDue)
        try record(Self.run("a"))
        #expect(try await checkIn(ifDue: true) == .done(runs: 1))
        clock.advance(3599)
        #expect(try await checkIn(ifDue: true) == .notDue)
        clock.advance(1)
        #expect(try await checkIn(ifDue: true) == .done(runs: 0))
        clock.advance(-86400) // the clock was a day ahead
        #expect(try await checkIn(ifDue: true) == .done(runs: 0))
    }

    @Test func afterAFailureItWaits() async throws {
        try await connect()
        try record(Self.run("a"))
        console.replace = { _ in .curl(7) }
        #expect(try await checkIn(ifDue: true) == .failed(.unreachable))
        clock.advance(899)
        #expect(try await checkIn(ifDue: true) == .notDue)
        console.replace = nil
        clock.advance(1)
        #expect(try await checkIn(ifDue: true) == .done(runs: 1))
        #expect(try connection().problem == nil)
    }

    @Test func aRunningCheckInIsNotShownAsAProblem() async throws {
        try await connect()
        var connection = try connection()
        connection.problem = .unfinished
        connection.lastAttempt = clock.now
        #expect(connection.shownProblem(now: clock.now) == nil)
        #expect(connection.shownProblem(now: clock.now + 119) == nil)
        #expect(connection.shownProblem(now: clock.now + 121) == .unfinished)
        #expect(connection.shownProblem(now: clock.now - 1) == .unfinished)
        // It goes on being one while it is tried again.
        connection.problemBefore = .refused
        #expect(connection.shownProblem(now: clock.now) == .refused)
        #expect(connection.shownProblem(now: clock.now + 121) == .unfinished)
        connection.problem = nil
        #expect(connection.shownProblem(now: clock.now) == nil)
    }

    /// Killed in the middle of sending, for example by the time limit.
    @Test func aCheckInThatWasKilledAlsoWaits() async throws {
        try await connect()
        let paths = paths, seen = Heard()
        console.replace = { _ in
            if (try? ConsoleStore(paths: paths).load())?.problem == .unfinished { seen.statusAsked += 1 }
            return nil
        }
        _ = try await checkIn()
        #expect(seen.statusAsked == 1)
        #expect(try self.connection().problemBefore == nil)
        console.replace = { _ in .curl(7) }
        _ = try await checkIn()
        console.replace = nil
        _ = try await checkIn()
        #expect(try self.connection().problem == nil && self.connection().problemBefore == .unreachable)
    }

    @Test(arguments: [
        (FakeConsole.Reply.http(401, ""), ConsoleConnection.Problem.unexpectedAnswer),
        (.http(401, #"{"message":"x","code":"no_key"}"#), .unexpectedAnswer),
        (.http(200, "<html>Sign in to this Wi-Fi</html>"), .unexpectedAnswer),
        (.http(503, ""), .refused), (.http(429, ""), .refused), (.http(422, "{}"), .refused), (.curl(60), .unreachable),
    ])
    func aWrongAnswerIsNoEndAndLosesNothing(_ reply: FakeConsole.Reply, _ problem: ConsoleConnection.Problem) async throws {
        try await connect()
        try record(Self.run("a"))
        console.replace = { _ in reply }
        #expect(try await checkIn() == .failed(problem))
        #expect(try connection().problem == problem)
        console.replace = nil
        #expect(try await checkIn() == .done(runs: 1))
    }

    @Test func aConnectionThatWasEndedThereSendsNothingMore() async throws {
        try await connect()
        console.keys = []
        #expect(try await checkIn() == .ended)
        #expect(heard.hourly == [true, false])
        let count = console.requests.count
        #expect(try await checkIn() == .ended)
        #expect(try await checkIn(ifDue: true) == .ended)
        #expect(console.requests.count == count)
        #expect(heard.hourly == [true, false, false, false])
        #expect(heard.hourlyWithoutLock == 0)
    }

    /// Two computers with one key would overwrite each other's status, and
    /// disconnecting the copy would end the original's connection.
    /// Set up and removed while nothing else can connect or disconnect.
    @Test func theHourlyCheckInFollowsTheConnection() async throws {
        try await connect(agree: false)
        #expect(heard.hourly.isEmpty)
        try await connect()
        #expect(heard.hourly == [true])
        _ = try await service().disconnect()
        #expect(heard.hourly == [true, false])
        #expect(try await service().disconnect() == nil)
        #expect(heard.hourly == [true, false, false])
        #expect(heard.hourlyWithoutLock == 0)
    }

    /// Two computers without an id would look like the same one.
    @Test func aComputerWithoutAnIdSendsNothing() async throws {
        await #expect(throws: ConsoleError.noIdentity) { try await connect(service(identity: nil)) }
        #expect(console.requests.isEmpty)
        try await connect()
        let saved = try connection()
        try ConsoleStore(paths: paths).save(ConsoleConnection(
            address: saved.address, owner: saved.owner, secretId: saved.secretId, computer: nil, connectedAt: saved.connectedAt
        ))
        let before = console.requests.count
        #expect(try await checkIn(service(identity: nil)) == .failed(.noIdentity))
        #expect(try await service(identity: nil).disconnect()?.told == .leftAlone)
        #expect(console.requests.count == before)
    }

    @Test func aCopiedDataFolderSendsNothing() async throws {
        try await connect()
        let copy = service(identity: "another one"), count = console.requests.count
        #expect(try await checkIn(copy) == .failed(.copied))
        #expect(try await copy.disconnect()?.told == .leftAlone)
        #expect(console.requests.count == count)
        #expect(console.keys.count == 1)
    }

    @Test func twoAtOnceDoNotMix() async throws {
        try await connect()
        let lock = ConsoleStore(paths: paths).lock
        guard case .acquired = lock.acquire() else { Issue.record("no lock"); return }
        let count = console.requests.count
        #expect(try await checkIn() == .busy)
        await #expect(throws: ConsoleError.busy) { try await service().disconnect() }
        #expect(console.requests.count == count)
        lock.release()
        #expect(try await checkIn() == .done(runs: 0))
    }

    @Test func aKeyThatCannotBeReadIsAProblemAndNotAnEnd() async throws {
        let connection = try #require(try await connect())
        secrets.failPassword(for: connection.secretId, with: .itemNotFound)
        #expect(try await checkIn() == .failed(.keyUnreadable))
        #expect(try !self.connection().ended)
    }

    @Test func withoutCurl() async throws {
        await #expect(throws: ConsoleError.curlMissing) { try await connect(service(curl: nil)) }
        try await connect()
        #expect(try await checkIn(service(curl: nil)) == .failed(.curlMissing))
    }

    @Test func repairChecksCurrentConnectionUnderTheConsoleLock() async throws {
        let first = try #require(try await connect())
        try await service().repairHourly(for: first.secretId)
        #expect(heard.hourly == [true, true])
        console.keys = []
        _ = try await checkIn()
        await #expect(throws: ConsoleError.notConnected) { try await service().repairHourly(for: first.secretId) }
        try await connect()
        await #expect(throws: ConsoleError.notConnected) { try await service().repairHourly(for: first.secretId) }
        #expect(heard.hourly == [true, true, false, true])
        #expect(heard.hourlyWithoutLock == 0)
    }

    @Test func nothingHappensWithoutAConnection() async throws {
        #expect(try await checkIn() == .notConnected)
        #expect(console.requests.isEmpty && heard.statusAsked == 0)
        #expect(heard.hourly == [false])
    }

    @Test(arguments: [("{", false), (#"{"version":1}"#, false), (#"{"version":2,"new":true}"#, true)])
    func aFileThatCannotBeReadIsNeverNotConnected(_ text: String, _ newer: Bool) async throws {
        try Data(text.utf8).write(to: paths.consoleFile)
        await #expect(throws: newer ? ConsoleError.newerFile : .damagedFile(paths.consoleFile.path)) { try await checkIn() }
        await #expect(throws: ConsoleError.self) { try await connect() }
        #expect(try Data(contentsOf: paths.consoleFile) == Data(text.utf8))
    }
}
