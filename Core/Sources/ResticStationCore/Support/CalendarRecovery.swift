#if os(macOS)
import Foundation

extension CalendarAgentStore {
    /// Match the submitted ServiceManagement job, never just its label or a
    /// string in its environment. Unknown launchctl formats fail closed.
    public static func isLegacyJob(_ result: ProcessResult) -> Bool {
        guard let job = PrintedJob(result),
              let path = job.value("path"),
              path.range(of: #"^\(submitted by smd\.[0-9]+\)$"#, options: .regularExpression) != nil else { return false }
        return job.value("type") == "Submitted"
            && job.value("managed_by") == "com.apple.xpc.ServiceManagement"
            && job.value("parent bundle identifier") == "net.herila.ResticStation"
            && job.value("program identifier") == "Contents/MacOS/restic-station-helper (mode: 2)"
            && job.value("run interval") == "120 seconds"
            && !job.fields.contains(where: { $0.hasPrefix("\tprogram = ") })
            && job.hasTickArguments("restic-station-helper")
    }

    private struct PrintedJob {
        let lines: [String]
        let fields: [String]

        init?(_ result: ProcessResult) {
            guard result.exitCode == 0, result.outputComplete,
                  let text = String(data: result.stdout, encoding: .utf8) else { return nil }
            lines = text.split(separator: "\n").map(String.init)
            guard lines.first == "gui/\(getuid())/\(LaunchctlCommand.helperLabel) = {", lines.last == "}" else { return nil }
            fields = lines.filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") }
        }

        func value(_ key: String) -> String? {
            let prefix = "\t\(key) = "
            let matching = fields.filter { $0.hasPrefix(prefix) }
            return matching.count == 1 ? String(matching[0].dropFirst(prefix.count)) : nil
        }

        func hasTickArguments(_ executable: String) -> Bool {
            guard value("arguments") == "{", let i = lines.firstIndex(of: "\targuments = {") else { return false }
            return lines.dropFirst(i + 1).starts(with: ["\t\t" + executable, "\t\ttick", "\t}"])
        }
    }

    /// Only the explicit recovery action can unregister a submitted agent
    /// while a managed calendar exists. No bootout, rollback or file writes.
    public func recoverLegacy(
        unregister: @MainActor @Sendable () async throws -> Void,
        removed: @MainActor @Sendable () -> Bool
    ) async throws {
        guard getuid() != 0, ProcessInfo.processInfo.environment["RESTIC_STATION_DATA_DIR", default: ""].isEmpty
        else { throw CalendarAgentError.unmanaged }
        try await recoverLegacy(
            bundle: URL(fileURLWithPath: "/Applications/Restic Station.app"),
            plan: { try Self.currentPlan(paths: paths) }, unregister: unregister, removed: removed
        )
    }

    func recoverLegacy(
        bundle: URL, plan: @Sendable () throws -> CalendarAgent,
        unregister: @MainActor @Sendable () async throws -> Void,
        removed: @MainActor @Sendable () -> Bool
    ) async throws {
        let installer = try installerLock()
        defer { installer.release() }
        let tick = FileLock(path: paths.tickLockFile, trustedRoot: paths.root)
        try Self.acquire(tick)
        defer { tick.release() }

        let expected = try plan()
        let original = try expected.propertyList()
        let helper = bundle.appendingPathComponent("Contents/MacOS/restic-station-helper")
        func identity() throws -> String {
            var info = stat()
            guard lstat(helper.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & 0o022 == 0, info.st_uid == getuid() || info.st_uid == 0,
                  helper.resolvingSymlinksInPath().path == bundle.resolvingSymlinksInPath()
                    .appendingPathComponent("Contents/MacOS/restic-station-helper").path,
                  FileManager.default.isExecutableFile(atPath: helper.path)
            else { throw CalendarAgentError.unmanaged }
            return SHA256Digest.hex(try Data(contentsOf: helper))
        }
        let fingerprint = try identity()
        func verify() throws {
            try checkDirectory()
            guard try read() == original, try plan() == expected, try identity() == fingerprint
            else { throw CalendarAgentError.unmanaged }
        }
        try verify()
        let signature = try await runner.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", bundle.path], env: nil,
            currentDirectory: nil, onStdoutLine: nil, onStderrLine: nil, timeout: 15
        )
        guard signature.exitCode == 0, signature.outputComplete else {
            throw CalendarAgentError.failed("The installed app or helper failed signature verification. Reinstall the app.")
        }

        let query = LaunchctlCommand.printArgv(uid: getuid())
        let before = try await command(query)
        guard Self.isLegacyJob(before) else { throw CalendarAgentError.unmanaged }
        try verify()
        try await unregister()
        guard await removed() else { throw CalendarAgentError.unmanaged }
        try verify()
        let vacancy = try await command(query, missingOK: true)
        guard vacancy.exitCode == 113, vacancy.outputComplete, await removed() else { throw CalendarAgentError.unmanaged }
        try verify()

        let state = StateStore(paths: paths)
        let previous = state.readFdaCheck()?.checkedAt
        let started = Date().timeIntervalSince1970.rounded(.down)
        tick.release() // RunAtLoad needs tick.lock. Keep the installer lock throughout.
        _ = try await command(["bootstrap", domain, file.path])
        let after = try await command(query)
        guard let job = PrintedJob(after), job.value("path") == file.path,
              job.value("type") == "LaunchAgent", job.value("program") == CalendarAgent.helper,
              job.hasTickArguments(CalendarAgent.helper), expected.matches(after.stdout),
              !LaunchctlCommand.launchFailed(in: after.stdout), await removed()
        else { throw CalendarAgentError.failed("Could not verify the loaded calendar. Check Schedules before retrying.") }
        try verify()

        for _ in 0..<40 {
            if let probe = state.readFdaCheck(), probe.context == "launchd",
               probe.checkedAt.timeIntervalSince1970 >= started, probe.checkedAt > (previous ?? .distantPast) {
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CalendarAgentError.failed("Calendar loaded, but no new helper check arrived. Check Login Items and Schedules.")
    }
}
#endif
