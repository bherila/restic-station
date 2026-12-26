#if os(macOS)
import Foundation
import Testing
@testable import ResticStationCore

@Suite struct CalendarRecoveryTests {
    private typealias Step = FakeProcessRunner.Expectation
    private static let target = "gui/\(getuid())/" + LaunchctlCommand.helperLabel
    private static let query = ["/bin/launchctl", "print", target]
    private static let legacy = [
        target + " = {", "\tpath = (submitted by smd.123)", "\ttype = Submitted",
        "\tmanaged_by = com.apple.xpc.ServiceManagement",
        "\tprogram identifier = Contents/MacOS/restic-station-helper (mode: 2)",
        "\tparent bundle identifier = net.herila.ResticStation",
        "\targuments = {", "\t\trestic-station-helper", "\t\ttick", "\t}",
        "\trun interval = 120 seconds", "\tjob state = spawn failed", "}",
    ]

    private struct Fixture {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let runner = FakeProcessRunner()
        let plan = CalendarAgent(schedules: [.daily(hour: 1, minute: 12), .daily(hour: 3, minute: 45)], checks: false)
        var file: URL { paths.root.appendingPathComponent("agent.plist") }
        var helper: URL { paths.root.appendingPathComponent("Contents/MacOS/restic-station-helper") }
        var store: CalendarAgentStore { CalendarAgentStore(file: file, paths: paths, runner: runner) }
        var signature: Step { .init(argvPrefix: ["/usr/bin/codesign", "--verify", "--deep", "--strict", paths.root.path]) }
        var legacyJob: Step { .init(argvPrefix: query, stdoutLines: legacy) }
        var missing: Step { .init(argvPrefix: query, exitCode: 113) }
        var load: [String] { ["/bin/launchctl", "bootstrap", "gui/\(getuid())", file.path] }

        init() throws {
            try paths.ensureDirectories()
            try plan.propertyList().write(to: file)
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("helper".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        }

        func cleanup() { try? FileManager.default.removeItem(at: paths.root) }

        func calendar() throws -> Step {
            let marker = try CalendarAgent.marker(in: plan.propertyList())
            return .init(argvPrefix: query, stdoutLines: [
                target + " = {", "\tpath = " + file.path, "\ttype = LaunchAgent",
                "\tprogram = " + CalendarAgent.helper, "\targuments = {", "\t\t" + CalendarAgent.helper,
                "\t\ttick", "\t}", "\tenvironment = {", "\t\tRESTIC_STATION_CALENDAR => " + marker, "\t}", "}",
            ])
        }

        func recover(
            removed: Bool = true,
            unregister: @MainActor @Sendable () async throws -> Void
        ) async throws {
            try await store.recoverLegacy(
                bundle: paths.root, plan: { plan }, unregister: unregister, removed: { removed }
            )
        }
    }

    @Test func migrationAndNextLogin() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let loaded = try f.calendar()
        f.runner.script = [
            f.signature, f.legacyJob, f.missing, Step(argvPrefix: f.load, onRun: {
                let tick = FileLock(path: f.paths.tickLockFile, trustedRoot: f.paths.root)
                guard case .acquired = tick.acquire() else { Issue.record("RunAtLoad blocked"); return }
                defer { tick.release() }
                try? StateStore(paths: f.paths).writeFdaCheck(.init(
                    checkedAt: Date(), hasFullDiskAccess: true, probedPath: "/example", context: "launchd"
                ))
            }), loaded,
        ]
        var calls = 0
        try await f.recover {
            calls += 1
            for path in [f.paths.locksDir.appendingPathComponent("calendar.lock"), f.paths.tickLockFile] {
                let lock = FileLock(path: path, trustedRoot: f.paths.root)
                guard case .busy = lock.acquire() else { Issue.record("lock not held"); return }
            }
        }
        #expect(calls == 1)
        #expect(f.runner.script.isEmpty)
        #expect(try Data(contentsOf: f.file) == f.plan.propertyList())
        // Next login already loaded the same calendar. A stale confirmation
        // cannot unregister it, and an ordinary update is a no-op.
        f.runner.script = [f.signature, loaded, loaded]
        await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("unregistered twice") } }
        #expect(try await !f.store.replace(.update, with: f.plan))
        #expect(f.runner.script.isEmpty)
    }

    @Test(arguments: ["calendar.lock", "tick.lock"])
    func busy(lockName: String) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let lock = FileLock(path: f.paths.locksDir.appendingPathComponent(lockName), trustedRoot: f.paths.root)
        try CalendarAgentStore.acquire(lock)
        defer { lock.release() }
        await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("busy") } }
        #expect(f.runner.invocations.isEmpty)
    }

    @Test(arguments: ["unregister", "stillRegistered", "otherJob", "bootstrap", "edited", "helperChanged", "unverified"])
    func interrupted(step: String) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let original = try f.plan.propertyList()
        let changed = Data("changed".utf8)
        f.runner.script = [f.signature, f.legacyJob]
        if step == "otherJob" { f.runner.script.append(f.legacyJob) }
        if ["bootstrap", "unverified"].contains(step) {
            f.runner.script += [f.missing, Step(argvPrefix: f.load, exitCode: step == "bootstrap" ? 5 : 0)]
            if step == "unverified" { f.runner.script.append(f.legacyJob) }
        }
        await #expect(throws: CalendarAgentError.self) {
            try await f.recover(removed: step != "stillRegistered") {
                switch step {
                case "unregister": throw CalendarAgentError.busy
                case "edited": try changed.write(to: f.file)
                case "helperChanged": try changed.write(to: f.helper)
                default: break
                }
            }
        }
        #expect(f.runner.script.isEmpty)
        #expect(try Data(contentsOf: f.file) == (step == "edited" ? changed : original))
    }

    @Test func editedCalendarStopsBeforeUnregister() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let other = try CalendarAgent(schedules: [.hourly(minute: 5)], checks: false).propertyList()
        try other.write(to: f.file)
        await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("calendar changed") } }
        #expect(f.runner.invocations.isEmpty)
        #expect(try Data(contentsOf: f.file) == other)
    }

    @Test func rejectsForeignOrTruncatedEvidence() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for index in [1, 2, 3, 4, 5, 7, 8, 10] {
            var lines = Self.legacy
            lines[index] += ".foreign"
            f.runner.script = [f.signature, Step(argvPrefix: Self.query, stdoutLines: lines)]
            await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("foreign legacy job") } }
            #expect(f.runner.script.isEmpty)
        }
        f.runner.script = [f.signature, Step(argvPrefix: Self.query, stdoutLines: Self.legacy, outputComplete: false)]
        await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("truncated print") } }
        f.runner.script = [Step(argvPrefix: f.signature.argvPrefix, exitCode: 1)]
        await #expect(throws: CalendarAgentError.self) { try await f.recover { Issue.record("bad signature") } }
        // An ordinary repair or removal never takes the recovery path.
        for action in [CalendarAgentStore.Action.enable, .remove] {
            f.runner.script = [f.legacyJob]
            await #expect(throws: CalendarAgentError.self) { try await f.store.replace(action, with: f.plan) }
            #expect(f.runner.script.isEmpty)
        }
    }
}
#endif
