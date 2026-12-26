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
    public static func isForThisData(_ paths: AppPaths) -> Bool {
        paths == .default(environment: [:]) &&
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
        try await install(minute: Int.random(in: 0..<60))
    }

    /// Called with console.lock held. A repair doesn't need to unload a
    /// working job or change the minute picked when first connecting.
    func install(minute: Int) async throws {
        let previous = try ownedFile()
        try await checkHelper()
        try await checkEnabled()
        let loaded = try await ownedJob()
        guard try ownedFile() == previous else { throw CalendarAgentError.unmanaged }
        if previous == nil {
            let directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try ownedFile() == nil else { throw CalendarAgentError.unmanaged }
            let bytes = try Self.propertyList(minute: minute)
            let temp = directory.appendingPathComponent(".check-in-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try DurableFile.writeSynced(bytes, to: temp, exclusive: true, mode: 0o600)
            guard try AtomicFile.replaceIfMatches(
                from: temp, to: file, expectedFingerprint: "absent", candidateFingerprint: SHA256Digest.hex(bytes)
            ) else { throw CalendarAgentError.unmanaged }
            DurableFile.syncDirectoryAfterInstall(of: file)
        }
        // A previous bootout can take a moment. Never evict a competing job.
        if !loaded {
            for attempt in 0...3 {
                if attempt > 0 { try await Task.sleep(for: retryAfter) }
                guard try ownedFile() != nil else { throw CalendarAgentError.unmanaged }
                let result = try await launchctl("bootstrap", domain, file.path)
                if result.exitCode == 0 { break }
                if try await ownedJob() { break }
                if attempt == 3 {
                    throw CalendarAgentError.failed("launchctl bootstrap failed (\(result.exitCode)). Check Login Items in System Settings.")
                }
            }
        }
        try await verify()
    }

    /// Always inspect current state. A successful report after a backup says
    /// nothing about the hourly job, and an installer can be interrupted.
    public func verify() async throws {
        try await checkHelper()
        try await checkEnabled()
        guard try ownedFile() != nil, try await ownedJob() else {
            throw CalendarAgentError.failed("The hourly check-in isn’t installed or loaded.")
        }
    }

    public func remove() async throws {
        let previous = try ownedFile()
        let loaded = try await ownedJob()
        guard try ownedFile() == previous else { throw CalendarAgentError.unmanaged }
        // A check-in can be removing itself. Save the end of the connection
        // and remove the plist before bootout can terminate this process.
        if previous != nil {
            try FileManager.default.removeItem(at: file)
            DurableFile.syncDirectoryAfterInstall(of: file)
        }
        if loaded, try await ownedJob() {
            let result = try await launchctl("bootout", target)
            guard result.exitCode == 0 || result.exitCode == 113 else {
                throw CalendarAgentError.failed("Couldn’t unload the hourly check-in. Try disconnecting again.")
            }
        }
    }

    /// Version strings can be the same across builds with different commands.
    /// Asking for help neither reports nor reads configuration or secrets.
    private func checkHelper() async throws {
        let result = try? await runner.run(
            [CalendarAgent.helper, "check-in", "--help"], env: nil, currentDirectory: nil,
            onStdoutLine: nil, onStderrLine: nil, timeout: 5
        )
        guard let result, result.exitCode == 0, result.outputComplete,
              String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
                .contains("USAGE: restic-station-helper check-in") else {
            throw CalendarAgentError.failed("Install a version of Restic Station in Applications that supports check-in.")
        }
    }

    private func checkEnabled() async throws {
        let result = try await launchctl("print-disabled", domain)
        guard result.exitCode == 0, result.outputComplete else {
            throw CalendarAgentError.failed("Couldn’t verify Login Items in System Settings.")
        }
        for line in String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let pair = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.first == "\"" + Self.label + "\"" else { continue }
            guard pair.count == 2, ["enabled", "false"].contains(pair[1]) else {
                throw CalendarAgentError.failed("Hourly reporting is disabled. Allow Restic Station in Login Items, then retry.")
            }
        }
    }

    /// A missing file can mean the previous process stopped just before
    /// bootout. Require all three launchd fields even in that recovery case.
    private func ownedJob() async throws -> Bool {
        let result = try await launchctl("print", target)
        if result.exitCode == 113 { return false }
        guard result.exitCode == 0, result.outputComplete else {
            throw CalendarAgentError.failed("Couldn’t inspect the hourly check-in. Check Login Items in System Settings.")
        }
        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.filter({ $0.hasPrefix("path = ") }) == ["path = \(file.path)"],
              lines.filter({ $0.hasPrefix("program = ") }) == ["program = \(CalendarAgent.helper)"],
              !lines.contains(where: { $0.hasPrefix("RESTIC_STATION_DATA_DIR =>") }),
              let start = lines.firstIndex(of: "arguments = {"),
              lines.dropFirst(start + 1).prefix(3).elementsEqual([CalendarAgent.helper, "check-in", "}"])
        else { throw CalendarAgentError.unmanaged }
        return true
    }

    /// Accept exactly the plist we write, including the original markerless
    /// format. A modified executable, extra argument or symlink is not ours.
    private func ownedFile() throws -> Data? {
        var info = stat()
        guard lstat(file.deletingLastPathComponent().path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CalendarAgentError.unmanaged
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o022 == 0 else { throw CalendarAgentError.unmanaged }
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CalendarAgentError.unmanaged
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_size < 16_384,
              let data = FileManager.default.contents(atPath: file.path),
              let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let minute = (job["StartCalendarInterval"] as? [String: Int])?["Minute"],
              (0..<60).contains(minute), data == (try Self.propertyList(minute: minute))
        else { throw CalendarAgentError.unmanaged }
        return data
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
