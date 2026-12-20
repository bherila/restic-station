#if os(macOS)
import Foundation
import Testing
@testable import ResticStationCore

@Suite struct CalendarAgentTests {
    @Test func calendarOnly() throws {
        let early = Schedule.daily(hour: 2, minute: 30)
        let late = Schedule.daily(hour: 3, minute: 30)
        let plan = CalendarAgent(schedules: [late, early, early], checks: false)
        let bytes = try plan.propertyList()
        let job = try #require(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        #expect(job["StartInterval"] == nil)
        #expect(job["RunAtLoad"] as? Bool == true)
        #expect(job["Label"] as? String == LaunchctlCommand.helperLabel)
        #expect(job["ProgramArguments"] as? [String] == [CalendarAgent.helper, "tick"])
        #expect(job["StartCalendarInterval"] as? [[String: Int]] == [
            ["Hour": 2, "Minute": 30], ["Hour": 3, "Minute": 30],
        ])
        #expect(try CalendarAgent(schedules: [early, late], checks: false).propertyList() == bytes)
        let marker = try CalendarAgent.marker(in: bytes)
        let output = Data("  RESTIC_STATION_CALENDAR => \(marker)\n".utf8)
        #expect(plan.matches(output))
        #expect(!CalendarAgent(schedules: [early], checks: false).matches(output))
    }

    @Test func mixedSchedulesAndChecks() throws {
        let plan = CalendarAgent(schedules: [
            .weekly(weekday: 7, hour: 22, minute: 4), .hourly(minute: 5),
            .weekly(weekday: 1, hour: 0, minute: 1), .everyMinutes(15),
        ], checks: true)
        #expect(plan.interval == 120)
        #expect(plan.slots == [
            ["Minute": 5], ["Weekday": 0, "Hour": 0, "Minute": 1],
            ["Weekday": 6, "Hour": 22, "Minute": 4],
        ])
        let checks = CalendarAgent(schedules: [.daily(hour: 12, minute: 0)], checks: true)
        #expect(checks.slots == [["Hour": 12, "Minute": 0], ["Hour": 12, "Minute": 1]])
        #expect(checks.interval == nil)
        let empty = CalendarAgent(schedules: [], checks: false)
        let job = try PropertyListSerialization.propertyList(from: empty.propertyList(), format: nil) as? [String: Any]
        #expect(job?["StartCalendarInterval"] == nil)
        #expect(job?["StartInterval"] == nil)
    }

    @Test func badTickLockIsNotContention() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.ensureDirectories()
        try FileManager.default.createDirectory(at: paths.tickLockFile, withIntermediateDirectories: false)
        let runner = FakeProcessRunner()
        runner.script = [.init(argvPrefix: ["/bin/launchctl", "print"], exitCode: 113)]
        let file = paths.root.appendingPathComponent("agents/test.plist")
        let store = CalendarAgentStore(file: file, paths: paths, runner: runner)
        do {
            try await store.replace(.enable, with: CalendarAgent(schedules: [], checks: false))
            Issue.record("installed despite invalid lock")
        } catch CalendarAgentError.failed(let message) {
            #expect(message.contains("tick.lock"))
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func installEditRollbackAndRemove() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.ensureDirectories()
        let file = paths.root.appendingPathComponent("agents/test.plist")
        let runner = FakeProcessRunner()
        let store = CalendarAgentStore(file: file, paths: paths, runner: runner)
        let plan = CalendarAgent(schedules: [.daily(hour: 1, minute: 0)], checks: false)
        let edit = CalendarAgent(schedules: [.daily(hour: 2, minute: 0)], checks: false)
        func expectPrivatePlist() throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
        let domain = "gui/\(getuid())"
        typealias Step = FakeProcessRunner.Expectation
        let query = ["/bin/launchctl", "print", domain + "/" + LaunchctlCommand.helperLabel]
        let missing = Step(argvPrefix: query, exitCode: 113)
        let loaded = Step(argvPrefix: query, stdoutLines: ["path = " + file.path])
        let load = Step(argvPrefix: ["/bin/launchctl", "bootstrap", domain, file.path])
        let unload = Step(argvPrefix: ["/bin/launchctl", "bootout", domain, file.path])
        try await store.replace(.update, with: plan)
        #expect(runner.invocations.isEmpty)
        runner.script = [missing, load]
        try await store.replace(.enable, with: plan)
        try expectPrivatePlist()
        #expect(try Data(contentsOf: file) == plan.propertyList())
        #expect(runner.script.isEmpty)
        let tick = FileLock(path: paths.tickLockFile, trustedRoot: paths.root)
        guard case .acquired = tick.acquire() else { Issue.record("tick lock"); return }
        runner.script = [loaded]
        await #expect(throws: CalendarAgentError.self) { try await store.replace(.update, with: edit) }
        tick.release()
        try expectPrivatePlist()
        #expect(try Data(contentsOf: file) == plan.propertyList())
        runner.script = [loaded, unload, Step(argvPrefix: load.argvPrefix, exitCode: 5), missing, load]
        await #expect(throws: CalendarAgentError.self) { try await store.replace(.update, with: edit) }
        #expect(runner.script.isEmpty)
        try expectPrivatePlist()
        #expect(try Data(contentsOf: file) == plan.propertyList())
        runner.script = [loaded, unload, load]
        try await store.replace(.update, with: edit)
        try expectPrivatePlist()
        #expect(try Data(contentsOf: file) == edit.propertyList())
        runner.script = [loaded, unload]
        try await store.replace(.remove, with: nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(runner.script.isEmpty)
        try Data("foreign".utf8).write(to: file)
        await #expect(throws: CalendarAgentError.self) { try await store.replace(.enable, with: plan) }
        #expect(try Data(contentsOf: file) == Data("foreign".utf8))
    }
}
#endif
