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
        var calls: [(argv: [String], timeout: TimeInterval?)] { lock.lock(); defer { lock.unlock() }; return _calls }

        init(fails: Bool = false) { self.fails = fails }

        func run(
            _ argv: [String], env: [String: String]?, stdin: Data?, currentDirectory: String?,
            onStdoutLine: (@Sendable (String) -> Void)?, onStderrLine: (@Sendable (String) -> Void)?, timeout: TimeInterval?
        ) async throws -> ProcessResult {
            record(argv, timeout)
            if fails { throw ProcessRunnerError.timeout }
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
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
            #expect(ConsoleReporting.start(paths: paths, runner: Runner()) == nil)
        }
    }

    @Test(arguments: [false, true])
    func oneCheckInAfterTheWorkWhateverBecomesOfIt(_ fails: Bool) async throws {
        try await withFolder(connected: true) { paths in
            let runner = Runner(fails: fails)
            let reporting = try #require(ConsoleReporting.start(paths: paths, runner: runner))
            await reporting.finish()
            #expect(runner.calls.map { Array($0.argv.dropFirst()) } == [["check-in", "--if-due"]])
            #expect(runner.calls.map(\.timeout) == [ConsoleReporting.timeLimit])
        }
    }

    @Test func longWorkReportsMeanwhile() async throws {
        try await withFolder(connected: true) { paths in
            let runner = Runner()
            let reporting = try #require(ConsoleReporting.start(paths: paths, runner: runner, every: .milliseconds(5)))
            for _ in 0..<1000 where runner.calls.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(runner.calls.count >= 3)
            await reporting.finish()
            let count = runner.calls.count
            try await Task.sleep(for: .milliseconds(50))
            #expect(runner.calls.count == count)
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
