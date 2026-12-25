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
        ("Something nobody thought of", .other),
    ])
    func problems(_ summary: String, _ expected: ConsoleProblem) {
        #expect(ConsoleProblem.category(status: .failed, summary: summary) == expected)
        #expect(ConsoleProblem.category(status: .success, summary: summary) == nil)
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
        func run(
            _ argv: [String], env: [String: String]?, stdin: Data?, currentDirectory: String?,
            onStdoutLine: (@Sendable (String) -> Void)?, onStderrLine: (@Sendable (String) -> Void)?, timeout: TimeInterval?
        ) async throws -> ProcessResult {
            calls.append(Array(argv.dropFirst()))
            return ProcessResult(exitCode: argv.contains("bootstrap") ? bootstrap : 3, stdout: Data(), stderr: Data())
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
        #expect(launchctl.calls.map { $0.first } == ["bootout", "bootstrap"])

        try await agent.remove()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(launchctl.calls.last?.first == "bootout")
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
    #endif
}
