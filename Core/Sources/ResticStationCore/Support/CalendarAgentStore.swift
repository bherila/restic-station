#if os(macOS)
import Foundation

/// Only the owner of the login session manages this job. Never run as root.
/// Serialize GUI changes across app instances and hold tick.lock through
/// bootout, so a racing launch cannot be killed in the middle of a backup.
public struct CalendarAgentStore: Sendable {
    public enum Action: Sendable { case enable, update, remove }
    let file: URL
    let paths: AppPaths
    let runner: any ProcessRunning

    public init() {
        self.init(file: CalendarAgent.file, paths: .default(), runner: DefaultProcessRunner())
    }

    init(file: URL, paths: AppPaths, runner: any ProcessRunning) {
        self.file = file
        self.paths = paths
        self.runner = runner
    }

    public static func acquire(_ lock: FileLock) throws {
        switch lock.acquire() {
        case .acquired: return
        case .busy: throw CalendarAgentError.busy
        case .failed(let failure):
            throw CalendarAgentError.failed("Cannot use \(lock.path.lastPathComponent): \(failure)")
        }
    }

    public static func currentPlan(paths: AppPaths = .default()) throws -> CalendarAgent {
        let config = try ConfigStore(paths: paths).inspect().config
        let machine = try MachineStore.persistentIdentity(paths: paths).load()
        return CalendarAgent(config: config.resolved(for: machine).config)
    }

    @discardableResult
    public func apply(_ action: Action) async throws -> Bool {
        guard ProcessInfo.processInfo.environment["RESTIC_STATION_DATA_DIR", default: ""].isEmpty,
              getuid() != 0 else { throw CalendarAgentError.unmanaged }
        let lock = try installerLock()
        defer { lock.release() }
        return try await replace(action, with: action == .remove ? nil : Self.currentPlan(paths: paths))
    }

    func installerLock() throws -> FileLock {
        try paths.ensureDirectories()
        let lock = FileLock(path: paths.locksDir.appendingPathComponent("calendar.lock"), trustedRoot: paths.root)
        try CalendarAgentStore.acquire(lock)
        return lock
    }

    var domain: String { "gui/\(getuid())" }
    func command(_ args: [String], missingOK: Bool = false) async throws -> ProcessResult {
        let result = try await runner.run(
            [LaunchctlCommand.executablePath] + args, env: nil, currentDirectory: nil,
            onStdoutLine: nil, onStderrLine: nil, timeout: 10
        )
        guard result.exitCode == 0 || (missingOK && result.exitCode == 113) else {
            throw CalendarAgentError.failed("launchctl \(args[0]) failed (\(result.exitCode)). Check Login Items in System Settings.")
        }
        return result
    }

    func read() throws -> Data? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CalendarAgentError.unmanaged
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_size < 4_194_304 else { throw CalendarAgentError.unmanaged }
        let bytes = try Data(contentsOf: file)
        _ = try CalendarAgent.marker(in: bytes)
        return bytes
    }

    /// Stage privately even with a group-writable umask. Install and
    /// rollback both require the exact revision we observed on disk.
    private func install(_ data: Data, replacing previous: Data?) throws {
        let temp = file.deletingLastPathComponent().appendingPathComponent(".calendar-" + UUID().uuidString)
        try DurableFile.writeSynced(data, to: temp, exclusive: true, mode: 0o600)
        let installed = try AtomicFile.replaceIfMatches(
            from: temp, to: file,
            expectedFingerprint: previous.map { SHA256Digest.hex($0) } ?? "absent",
            candidateFingerprint: SHA256Digest.hex(data)
        )
        guard installed else {
            try? FileManager.default.removeItem(at: temp)
            throw CalendarAgentError.unmanaged
        }
        DurableFile.syncDirectoryAfterInstall(of: file)
    }

    func checkDirectory() throws {
        let directory = file.deletingLastPathComponent()
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o022 == 0 else { throw CalendarAgentError.unmanaged }
    }

    @discardableResult
    func replace(_ action: Action, with plan: CalendarAgent?) async throws -> Bool {
        let fm = FileManager.default
        let directory = file.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        let previous = try read()
        if action == .update && previous == nil { return false } // removal always wins over a queued edit
        let next = try plan?.propertyList()
        let query = LaunchctlCommand.printArgv(uid: getuid())
        let result = try await command(query, missingOK: true)
        let loaded = result.exitCode == 0
        if loaded {
            let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
            guard previous != nil, lines.contains(where: {
                $0.trimmingCharacters(in: .whitespaces) == "path = \(file.path)"
            }) else { throw CalendarAgentError.unmanaged }
            if action == .update, previous == next, plan?.matches(result.stdout) == true { return false }
        } else if action == .update {
            // Don't reactivate a job disabled by the operator.
            throw CalendarAgentError.failed("The calendar agent is not loaded. Check Login Items, then repair the schedule.")
        }

        let tick = FileLock(path: paths.tickLockFile, trustedRoot: paths.root)
        try CalendarAgentStore.acquire(tick)
        defer { tick.release() }
        guard try read() == previous else { throw CalendarAgentError.unmanaged }
        if loaded { _ = try await command(["bootout", domain, file.path]) }
        do {
            if let next {
                try install(next, replacing: previous)
                tick.release() // RunAtLoad must be able to take the lock
                _ = try await command(["bootstrap", domain, file.path])
            } else if previous != nil {
                try fm.removeItem(at: file)
            }
        } catch {
            // Never replace a concurrently edited file or a job that may
            // already have loaded after a timed out bootstrap.
            tick.release()
            if let probe = try? await command(query, missingOK: true), probe.exitCode == 113 {
                let disk = try read()
                if disk == next || disk == previous {
                    if let previous {
                        try install(previous, replacing: disk)
                        if loaded { _ = try await command(["bootstrap", domain, file.path]) }
                    } else if disk != nil {
                        try fm.removeItem(at: file)
                    }
                }
            }
            throw error
        }
        return true
    }
}
#endif
