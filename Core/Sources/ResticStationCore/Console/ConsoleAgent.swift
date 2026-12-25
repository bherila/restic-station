#if os(macOS)
import Darwin
import Foundation

/// The LaunchAgent that checks in with the console once an hour. It exists
/// only while this Mac is connected: a Mac otherwise wakes for its schedule
/// only, so a quiet one would look silent (`docs/web-console.md`).
///
/// Apart from the backup job on purpose. It can't delay it, and it still
/// runs during a backup that takes days.
public struct ConsoleAgent: Sendable {
    public static let label = "net.herila.ResticStation.check-in"

    /// Like the backup schedule: only for the data of whoever is logged in.
    public static var isForThisData: Bool {
        ProcessInfo.processInfo.environment["RESTIC_STATION_DATA_DIR", default: ""].isEmpty && getuid() != 0
    }

    let file: URL
    let runner: any ProcessRunning
    var retryAfter: Duration = .seconds(1)

    public init() {
        self.init(
            file: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents/\(Self.label).plist"),
            runner: DefaultProcessRunner()
        )
    }

    init(file: URL, runner: any ProcessRunning) {
        self.file = file
        self.runner = runner
    }

    /// A calendar time, because launchd makes up for one missed asleep. The
    /// minute differs per Mac, so they don't all report at once.
    static func propertyList(minute: Int) throws -> Data {
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [CalendarAgent.helper, "check-in"],
            "StartCalendarInterval": ["Minute": minute],
            "RunAtLoad": true,
            "ProcessType": "Background",
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    public func install() async throws {
        guard FileManager.default.isExecutableFile(atPath: CalendarAgent.helper) else {
            throw CalendarAgentError.failed("Restic Station isn't in the Applications folder.")
        }
        try await install(minute: Int.random(in: 0..<60))
    }

    func install(minute: Int) async throws {
        try checkFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.propertyList(minute: minute).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        _ = try await launchctl("bootout", target) // one from before, if any
        var result = try await launchctl("bootstrap", domain, file.path)
        // `bootout` can return before a check-in that was running has ended.
        for _ in 0..<3 where result.exitCode != 0 {
            try await Task.sleep(for: retryAfter)
            result = try await launchctl("bootstrap", domain, file.path)
        }
        guard result.exitCode == 0 else {
            throw CalendarAgentError.failed("launchctl bootstrap failed (\(result.exitCode)). Check Login Items in System Settings.")
        }
    }

    public func remove() async throws {
        try checkFile()
        _ = try await launchctl("bootout", target)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Someone else's file under this name is left alone.
    private func checkFile() throws {
        guard let data = FileManager.default.contents(atPath: file.path) else { return }
        let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard job?["Label"] as? String == Self.label,
              (job?["ProgramArguments"] as? [String])?.last == "check-in" else { throw CalendarAgentError.unmanaged }
    }

    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(Self.label)" }

    private func launchctl(_ arguments: String...) async throws -> ProcessResult {
        try await runner.run(
            [LaunchctlCommand.executablePath] + arguments, env: nil, currentDirectory: nil,
            onStdoutLine: nil, onStderrLine: nil, timeout: 10
        )
    }
}
#endif
