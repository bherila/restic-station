import Foundation
import Testing
@testable import ResticStationCore

@Suite struct ConsolePartsTests {
    @Test(arguments: [
        ("https://console.example.com", "https://console.example.com"),
        ("  Console.Example.com/ ", "https://console.example.com"),
        ("https://example.com:8443/backups//", "https://example.com:8443/backups"),
        ("http://localhost:8000", "http://localhost:8000"),
        ("http://127.0.0.1", "http://127.0.0.1"),
        ("https://[2001:db8::1]:8443", "https://[2001:db8::1]:8443"),
    ])
    func goodAddresses(_ typed: String, _ expected: String) throws {
        #expect(try ConsoleAddress.normalize(typed) == expected)
    }

    @Test(arguments: [
        "", "http://example.com", "http://localhost.example.com", "ftp://example.com", "https://", "file:///etc/passwd",
        "https://user:pass@example.com", "https://example.com/?a=1", "https://example.com/#x", "https://exa mple.com",
        "https://example.com/\"\nurl = \"https://evil.example", "https://example.com/{a,b}", "https://exämple.com",
    ])
    func badAddresses(_ typed: String) {
        #expect(throws: ConsoleError.self) { try ConsoleAddress.normalize(typed) }
    }

    /// A line that the value could add to curl's settings would be a way to
    /// read files or send the key elsewhere.
    @Test(.enabled(if: ConsoleClient.findCurl() != nil), arguments: ["plain", "a\"b", "a\\", "a\\\"b", "a\nurl = \"https://evil.example\"", "\r\n\t", "ünï 👩‍👩‍👧 {[*]} @/etc/passwd"])
    func realCurlReadsBackWhatWasQuoted(_ value: String) async throws {
        let curl = try #require(ConsoleClient.findCurl())
        let input = "url = \"file:///dev/null\"\nwrite-out = \(ConsoleClient.quoted(value))\n"
        let result = try await DefaultProcessRunner().run(
            [curl, "--disable", "--config", "-", "--silent"], env: nil, stdin: Data(input.utf8), currentDirectory: nil,
            onStdoutLine: nil, onStderrLine: nil, timeout: 20
        )
        #expect(String(decoding: result.stdout, as: UTF8.self) == value)
    }

    /// Without TLS, a proxy would see the key.
    @Test(arguments: [("http://localhost:8000", true), ("https://console.example.com", false)])
    func aProxyIsOnlyUsedWithTLS(_ address: String, _ direct: Bool) async throws {
        let console = FakeConsole()
        _ = try? await ConsoleClient(runner: console, curl: "/usr/bin/curl").send("GET", "/connection", address: address, key: "rsc_x")
        let argv = try #require(console.requests.first).argv
        #expect((argv.suffix(2) == ["--noproxy", "*"]) == direct)
    }

    /// The console refuses more than 1,000,000 bytes, and with them all runs.
    @Test(arguments: [(1, 1, 200, 1), (30, 50, 40, 50), (200, 50, 40, 10), (201, 1, 200, 1), (1, 51, 200, 50)])
    func aReportAlwaysFits(_ sets: Int, _ destinations: Int, _ nameLength: Int, _ kept: Int) throws {
        let label = String(repeating: "😀", count: 300)
        let status = ConsoleStatus(needsAttention: false, sets: (0..<sets).map { _ in
            .init(
                id: UUID(), name: label, schedule: .daily(hour: 1, minute: 2), needsAttention: true, running: false, nextDue: Date(),
                destinations: (0..<destinations).map { _ in .init(id: UUID(), label: label, primary: false, reachable: false) }
            )
        })
        let long = String(repeating: "a", count: 100)
        let runs = (0..<ConsoleReport.runsPerReport).map { number in
            RunIndexEntry(
                runId: String(long.dropLast(3)) + String(100 + number), kind: .backup, setId: UUID(), destId: UUID(), groupId: long,
                status: .failed, start: Date(), end: Date(), trigger: .scheduled, snapshotId: nil,
                filesNew: .max, filesChanged: .max, dataAdded: .max, errorSummary: "no space left"
            )
        }
        let report = ConsoleReport(status: status, runs: runs, moreRuns: false, computer: ConsoleComputer(name: label, version: "1"), now: Date())
        #expect(report.sets?.count == min(sets, 200) && report.runs.count == 100)
        #expect(report.sets?.first?.name.unicodeScalars.count == nameLength)
        #expect(report.sets?.first?.destinations.count == kept)
        let bytes = try JSONEncoder().encode(report)
        #expect(bytes.count < 1_000_000)
        let fields = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(fields["partialConfiguration"] as? Bool == (sets > 200 || destinations > kept))
    }

    @Test func findsCurlOnlyAtAbsolutePaths() {
        #expect(ConsoleClient.findCurl(searchPath: ".:relative") == ConsoleClient.findCurl(searchPath: nil))
    }

    /// The summaries that runs really get, from the types that write them.
    @Test(arguments: [
        (ResticExitClass.wrongPassword.userFacingMessage, ConsoleProblem.passwordWrong),
        (ResticExitClass.repoLocked.userFacingMessage, .repositoryLocked),
        (ResticExitClass.repoDoesNotExist.userFacingMessage, .repositoryMissing),
        (ResticExitClass.warningIncompleteRead.userFacingMessage, .filesUnreadable),
        (ResticRunnerError.secretsNotConfigured(destinationId: UUID()).userFacingMessage, .passwordMissing),
        (ResticRunnerError.secretsStoreUnusable(destinationId: UUID()).userFacingMessage, .passwordUnreadable),
        ("Save: write /repo/data/00: no space left on device", .storageFull),
        ("dial tcp 192.0.2.1:22: connect: connection refused", .destinationOffline),
        ("The run was interrupted", .interrupted),
        ("Fatal: config or key 0123 is damaged: ciphertext verification failed", .repositoryErrors),
        ("Something nobody thought of", .other),
    ])
    func problems(_ summary: String, _ expected: ConsoleProblem) {
        #expect(ConsoleProblem.category(status: .failed, summary: summary) == expected)
        #expect(ConsoleProblem.category(status: .success, summary: summary) == nil)
    }

    /// What restic 0.19.1 really prints, which is longer than a summary.
    @Test(arguments: ["err-check-damaged.txt", "err-check-missing.txt"])
    func damage(_ fixture: String) throws {
        let stderr = try FixtureLoader.string(fixture)
        #expect(stderr.count > ResticExitClass.summaryCharacterLimit)
        let summary = ResticExitClass.classify(exitCode: 1, stderr: stderr).userFacingMessage
        #expect(ConsoleProblem.category(status: .failed, summary: summary) == .repositoryErrors)
    }

    /// The console takes any word of this form, so new kinds need no update there.
    @Test func everyWordHasTheAgreedForm() {
        let words = ConsoleProblem.allCases.map(\.rawValue) + [RunKind.backup, .copy, .check, .prune, .purge, .restore, .`init`].map(\.rawValue)
            + [RunStatus.success, .warning, .failed, .skipped].map(\.rawValue) + [RunTrigger.scheduled, .manual].map(\.rawValue)
        for word in words { #expect(word.wholeMatch(of: /[a-z][a-zA-Z_]{0,29}/) != nil, "\(word)") }
    }

    @Test func namesFitWhatTheConsoleTakes() {
        #expect(ConsoleText.name(" \n\u{7}") == "Unnamed")
        #expect(ConsoleText.name(String(repeating: "👨‍👩‍👧", count: 100)).unicodeScalars.count <= 200)
    }

    #if os(macOS)
    final class Launchctl: ProcessRunning, @unchecked Sendable {
        var calls: [[String]] = []
        var bootstrap: Int32 = 0
        var loaded: String?
        var executable = true
        var compatible = true
        var disabled = false
        var removal: Int32 = 0
        var missingAfterBootstrap = false
        func job(_ path: String, helper: String = CalendarAgent.helper, command: String = "check-in") -> String {
            """
            gui/501/label = {
                path = \(path)
                program = \(helper)
                arguments = {
                    \(helper)
                    \(command)
                }
            }
            """
        }
        func run(
            _ argv: [String], env: [String: String]?, stdin: Data?, currentDirectory: String?,
            onStdoutLine: (@Sendable (String) -> Void)?, onStderrLine: (@Sendable (String) -> Void)?, timeout: TimeInterval?
        ) async throws -> ProcessResult {
            calls.append(Array(argv.dropFirst()))
            func answer(_ code: Int32 = 0, _ text: String = "") -> ProcessResult {
                ProcessResult(exitCode: code, stdout: Data(text.utf8), stderr: Data())
            }
            switch argv[1] {
            case "check-in":
                guard executable else { throw CocoaError(.fileNoSuchFile) }
                return answer(0, compatible ? "USAGE: restic-station-helper check-in" : "USAGE: restic-station-helper")
            case "print": return answer(loaded == nil ? 113 : 0, loaded ?? "")
            case "print-disabled": return answer(0, disabled ? "\"\(ConsoleAgent.label)\" => disabled" : "")
            case "bootstrap":
                if bootstrap == 0 && !missingAfterBootstrap { loaded = job(argv.last!) }
                return answer(bootstrap)
            case "bootout":
                if removal == 0 { loaded = nil }
                return answer(removal)
            default: return answer(1)
            }
        }
    }

    @Test func theHourlyJobIsInstalledAndRemoved() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let launchctl = Launchctl(), file = folder.appendingPathComponent("agent.plist")
        let agent = ConsoleAgent(file: file, runner: launchctl)

        try await agent.install(minute: 17)
        let job = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        #expect(job["StartCalendarInterval"] as? [String: Int] == ["Minute": 17])
        #expect(job["ProgramArguments"] as? [String] == [CalendarAgent.helper, "check-in"])
        #expect(launchctl.calls.map { $0.first }.contains("bootstrap"))
        #expect(!launchctl.calls.map { $0.first }.contains("bootout"))
        #expect(launchctl.calls.contains(["check-in", "--help"]))

        try await agent.remove()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(launchctl.calls.map { $0.first }.contains("bootout"))
    }

    @Test func aForeignFileIsLeftAlone() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("mine".utf8).write(to: file)
        let launchctl = Launchctl(), agent = ConsoleAgent(file: file, runner: launchctl)
        await #expect(throws: CalendarAgentError.self) { try await agent.install(minute: 1) }
        await #expect(throws: CalendarAgentError.self) { try await agent.remove() }
        #expect(try Data(contentsOf: file) == Data("mine".utf8))
        #expect(launchctl.calls.isEmpty)
    }

    @Test(arguments: ["wrong path", "wrong helper", "wrong command", "extra argument", "custom data"])
    func aLoadedJobNeedsMoreThanTheLabel(_ fault: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let runner = Launchctl(), agent = ConsoleAgent(file: file, runner: runner)
        let saved = try ConsoleAgent.propertyList(minute: 7)
        try saved.write(to: file)
        runner.loaded = runner.job(fault == "wrong path" ? "/other.plist" : file.path,
                                   helper: fault == "wrong helper" ? "/other" : CalendarAgent.helper,
                                   command: fault == "wrong command" ? "tick" : fault == "extra argument" ? "check-in\nother" : "check-in")
        if fault == "custom data" { runner.loaded?.append("\nRESTIC_STATION_DATA_DIR => /other") }
        await #expect(throws: CalendarAgentError.self) { try await agent.remove() }
        await #expect(throws: CalendarAgentError.self) { try await agent.install(minute: 12) }
        #expect(!runner.calls.contains { ["bootout", "bootstrap"].contains($0.first ?? "") })
        #expect(try Data(contentsOf: file) == saved)
    }

    @Test(arguments: ["missing", "incompatible", "disabled", "not loaded"])
    func installationNeedsTheInstalledCommandAndAWorkingJob(_ fault: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let runner = Launchctl(), agent = ConsoleAgent(file: file, runner: runner)
        runner.executable = fault != "missing"
        runner.compatible = fault != "incompatible"
        runner.disabled = fault == "disabled"
        runner.missingAfterBootstrap = fault == "not loaded"
        await #expect(throws: CalendarAgentError.self) { try await agent.install(minute: 1) }
        if fault != "not loaded" { #expect(!FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test func theAgentDirectoryCannotBeRedirected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agents = root.appendingPathComponent("LaunchAgents")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: agents, withDestinationURL: root)
        let runner = Launchctl(), agent = ConsoleAgent(file: agents.appendingPathComponent("agent.plist"), runner: runner)
        await #expect(throws: CalendarAgentError.self) { try await agent.install(minute: 5) }
        await #expect(throws: CalendarAgentError.self) { try await agent.remove() }
        #expect(runner.calls.isEmpty)
    }

    @Test func repairAndRemovalSurviveAnInterruptedChange() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let runner = Launchctl(), agent = ConsoleAgent(file: file, runner: runner)
        #expect(!ConsoleAgent.isForThisData(AppPaths(root: file)))
        try await agent.install(minute: 5)
        runner.disabled = true
        await #expect(throws: CalendarAgentError.self) { try await agent.verify() }
        runner.disabled = false
        runner.loaded = nil
        await #expect(throws: CalendarAgentError.self) { try await agent.verify() }
        try await agent.install(minute: 8)
        #expect(try Data(contentsOf: file) == ConsoleAgent.propertyList(minute: 5))
        runner.removal = 5
        await #expect(throws: CalendarAgentError.self) { try await agent.remove() }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        runner.removal = 0
        try await agent.remove()
        #expect(runner.loaded == nil)
    }

    /// The old job can take a moment to end.
    @Test func startingTheHourlyJobIsTriedAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let launchctl = Launchctl()
        launchctl.bootstrap = 5
        var agent = ConsoleAgent(file: file, runner: launchctl)
        agent.retryAfter = .zero
        await #expect(throws: CalendarAgentError.self) { try await agent.install(minute: 1) }
        #expect(launchctl.calls.filter { $0.first == "bootstrap" }.count == 4)
    }
    #endif
}
