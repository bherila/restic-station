import Foundation
import ResticStationCore
import Testing

@testable import restic_station_helper

/// What `tick` does for a web console: start another process, and ignore it.
@Suite struct ConsoleReportingTests {
    final class Runner: ProcessRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(argv: [String], timeout: TimeInterval?)] = []
        let fails: Bool
        /// How long a check-in takes, and how many were stopped on the way.
        let takes: Duration
        private var _stopped = 0
        var stopped: Int { lock.lock(); defer { lock.unlock() }; return _stopped }
        var calls: [(argv: [String], timeout: TimeInterval?)] { lock.lock(); defer { lock.unlock() }; return _calls }

        init(fails: Bool = false, takes: Duration = .zero) {
            self.fails = fails
            self.takes = takes
        }

        func run(
            _ argv: [String], env: [String: String]?, stdin: Data?, currentDirectory: String?,
            onStdoutLine: (@Sendable (String) -> Void)?, onStderrLine: (@Sendable (String) -> Void)?, timeout: TimeInterval?
        ) async throws -> ProcessResult {
            record(argv, timeout)
            do { try await Task.sleep(for: takes) } catch { stop() }
            if fails { throw ProcessRunnerError.timeout }
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }

        private func stop() {
            lock.lock()
            _stopped += 1
            lock.unlock()
        }

        private func record(_ argv: [String], _ timeout: TimeInterval?) {
            lock.lock()
            _calls.append((argv, timeout))
            lock.unlock()
        }
    }

    private func withFolder(connected: Bool, _ body: (AppPaths) async throws -> Void) async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try paths.ensureDirectories()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        if connected { try Data("{}".utf8).write(to: paths.consoleFile) }
        try await body(paths)
    }

    @Test func nothingStartsWithoutAConnection() async throws {
        try await withFolder(connected: false) { paths in
            let runner = Runner()
            #expect(await ConsoleReporting(paths: paths, runner: runner).report() == false)
            #expect(runner.calls.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func oneCheckInWhateverBecomesOfIt(_ fails: Bool) async throws {
        try await withFolder(connected: true) { paths in
            let runner = Runner(fails: fails)
            #expect(await ConsoleReporting(paths: paths, runner: runner).report())
            #expect(runner.calls.map { Array($0.argv.dropFirst()) } == [["check-in", "--if-due"]])
            #expect(runner.calls.map(\.timeout) == [ConsoleReporting.timeLimit])
        }
    }

    /// Also when the computer is connected only after the work began.
    @Test(arguments: [true, false])
    func longWorkReportsMeanwhile(_ connectedBefore: Bool) async throws {
        try await withFolder(connected: connectedBefore) { paths in
            let runner = Runner()
            let reporting = ConsoleReporting(paths: paths, runner: runner, every: .milliseconds(5))
            try await reporting.during {
                if !connectedBefore {
                    try await Task.sleep(for: .milliseconds(30))
                    #expect(runner.calls.isEmpty)
                    try Data("{}".utf8).write(to: paths.consoleFile)
                }
                for _ in 0..<1000 where runner.calls.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
            }
            let count = runner.calls.count
            #expect(count >= 3)
            try await Task.sleep(for: .milliseconds(50))
            #expect(runner.calls.count == count)
        }
    }

    /// Stopped halfway it would count as failed, and the one after the work
    /// would then wait 15 minutes to say how it went.
    @Test func workThatEndsDuringACheckInLetsItFinish() async throws {
        try await withFolder(connected: true) { paths in
            let runner = Runner(takes: .milliseconds(100))
            let started = ContinuousClock.now
            try await ConsoleReporting(paths: paths, runner: runner, every: .milliseconds(1)).during {
                for _ in 0..<1000 where runner.calls.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
            }
            #expect(runner.calls.count == 1 && runner.stopped == 0)
            #expect(ContinuousClock.now - started >= .milliseconds(100))
        }
    }

    @Test func theWorksOwnErrorComesThrough() async throws {
        struct Failed: Error {}
        try await withFolder(connected: true) { paths in
            await #expect(throws: Failed.self) {
                try await ConsoleReporting(paths: paths, runner: Runner()).during { throw Failed() }
            }
        }
    }

    /// Reporting to a web console can take two minutes, and launchd starts no
    /// second job for a slot that comes meanwhile.
    @Test func aSlotDuringTheReportIsNotMissed() async throws {
        for connected in [false, true] {
            var events: [String] = [], due = 1
            try await Tick.runPasses(calendarJob: true) { work in
                events.append("pass")
                try #require(events.count < 20)
                if due > 0 {
                    due -= 1
                    work.record(backup: .completed(status: .success, groupId: "g", children: []))
                }
            } report: {
                events.append("report")
                if connected, events.filter({ $0 == "report" }).count == 1 { due += 1 }
                return connected
            } wait: { Issue.record("nothing was deferred") }
            #expect(due == 0)
            #expect(events == (connected
                ? ["pass", "pass", "report", "pass", "pass", "report", "pass"] : ["pass", "pass", "report"]))
        }
    }

    @Test func aFailedTickStillReportsWhereItCanWait() async throws {
        struct Failed: Error {}
        for calendarJob in [false, true] {
            var reports = 0
            await #expect(throws: Failed.self) {
                try await Tick.runPasses(calendarJob: calendarJob) { _ in throw Failed() } report: {
                    reports += 1
                    return true
                } wait: {}
            }
            #expect(reports == (calendarJob ? 0 : 1))
        }
    }

    /// Both locks are held by someone else here, as during a purge.
    @Test func theStatusForAConsoleWaitsForNoLock() async throws {
        try await withFolder(connected: true) { paths in
            try ConfigStore(paths: paths).save(AppConfig())
            let locks = [paths.runPublicationLockFile, paths.destructiveAuditLockFile].map { FileLock(path: $0, trustedRoot: paths.root) }
            for lock in locks { #expect(lock.acquire() == .acquired) }
            defer { locks.forEach { $0.release() } }
            _ = try await Status.collect(paths: paths, takingLocks: false)
        }
    }

    /// The same facts as `status`, which is where they come from.
    @Test func aConfigurationThatCannotBeReadNeedsAttention() async throws {
        try await withFolder(connected: false) { paths in
            try Data("{".utf8).write(to: paths.configFile)
            await #expect(throws: (any Error).self) { _ = try await Status.collect(paths: paths) }
        }
    }

    @Test(arguments: [("y", true), (" YES ", true), ("n", false), ("", false), (nil, false), ("yeah", false)] as [(String?, Bool)])
    func onlyAClearYesConnects(_ typed: String?, _ expected: Bool) {
        #expect(Connect.ask(.init(name: "Alex Rivera", email: "alex@example.com"), answer: { typed }) == expected)
    }
}
