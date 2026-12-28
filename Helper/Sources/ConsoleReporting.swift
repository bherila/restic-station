import Foundation
import ResticStationCore

/// What the helper's commands need to report to a web console
/// (`docs/web-console.md`).
///
/// `tick` never talks to the console itself. It starts `check-in` as a
/// process of its own, with a time limit, and ignores what becomes of it: a
/// slow, broken or hostile console can't fail a backup, hold a lock that a
/// backup needs, or crash the process that runs it.
struct ConsoleReporting {
    /// Longer than one check-in takes (``ConsoleService``), and still short.
    static let timeLimit: TimeInterval = 120

    let paths: AppPaths
    /// A check-in must not keep a set's lock when `tick` dies.
    var runner: any ProcessRunning = DefaultProcessRunner.withoutLocks
    var every: Duration = .seconds(900)

    /// Asked each time: someone can connect while a backup runs.
    private var connected: Bool { FileManager.default.fileExists(atPath: paths.consoleFile.path) }

    /// Reports every now and then while `work` goes on. A first backup can
    /// take days. On Linux no other tick starts in the meantime, so without
    /// this the computer would seem silent.
    func during(_ work: () async throws -> Void) async rethrows {
        let reports = Task {
            while (try? await Task.sleep(for: every)) != nil {
                // In a task of its own, which isn't cancelled with this one:
                // a check-in that is stopped counts as failed, and the one
                // after the work would then wait 15 minutes.
                _ = await Task { await report() }.value
            }
        }
        let result: Result<Void, any Error>
        do {
            try await work()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        reports.cancel()
        await reports.value
        switch result {
        case .success: return
        case .failure(let error): try { throw error }()
        }
    }

    /// - Returns: whether a check-in was started. It is over by then.
    @discardableResult
    func report() async -> Bool {
        guard connected else { return false }
        await Self.run(runner)
        return true
    }

    private static func run(_ runner: any ProcessRunning) async {
        _ = try? await runner.run(
            [FileSecretStore.currentExecutablePath(), "check-in", "--if-due"],
            env: nil, currentDirectory: nil, onStdoutLine: nil, onStderrLine: nil, timeout: timeLimit
        )
    }

    // MARK: -

    static func service(paths: AppPaths) throws -> ConsoleService {
        let name = (try? MachineStore(paths: paths).load().machineId) ?? ProcessInfo.processInfo.hostName
        return ConsoleService(
            paths: paths,
            secrets: try HelperContext.makeSecretStore(paths: paths, runner: DefaultProcessRunner()),
            computer: ConsoleComputer(name: name, version: Version.version),
            hourly: { $0 ? await installHourlyCheckIn(paths) : await removeHourlyCheckIn(paths) }
        )
    }

    static func checkIn(_ service: ConsoleService, ifDue: Bool) async throws -> ConsoleService.CheckIn {
        try await service.checkIn(ifDue: ifDue) { await status(paths: .default()) }
    }

    /// The part of `status` that a console shows. A `status` that fails is
    /// itself something to look at.
    static func status(paths: AppPaths) async -> ConsoleStatus {
        guard let (report, config, needsAttention) = try? await Status.collect(paths: paths, takingLocks: false) else { return .unreadable }
        let settings = (try? RemoteSettings.current(paths: paths)) ?? [:]
        return ConsoleStatus(needsAttention: needsAttention, sets: report.sets.compactMap { set in
            guard let schedule = config.sets.first(where: { $0.id == set.id })?.schedule else { return nil }
            // Read separately, so perhaps a moment later. Two that differ
            // must not go into one report.
            let settings = settings[set.id].flatMap { $0.name == set.name && $0.schedule == schedule ? $0 : nil }
            return ConsoleStatus.Set(
                id: set.id, name: set.name, schedule: schedule, needsAttention: set.needsAttention,
                running: set.isRunning, nextDue: set.nextDue,
                destinations: set.destinations.map {
                    ConsoleStatus.Destination(id: $0.id, label: $0.label, primary: $0.isPrimary, reachable: $0.reachable)
                }, firstBackupOverdue: set.firstBackupOverdue, settings: settings
            )
        })
    }

    /// A Mac wakes up for the times in a calendar job, which has to follow a
    /// schedule that the console changed. Does nothing when it already does.
    ///
    /// Also once the console may not ask any more: what it changed stays.
    ///
    /// Never from the calendar job itself or what it started: replacing it
    /// would stop this process half way. The hourly check-in does it then.
    static func updateCalendar(_ paths: AppPaths) async {
        #if os(macOS)
        guard ProcessInfo.processInfo.environment["RESTIC_STATION_CALENDAR"] == nil,
              (try? RemoteChangeLog.load(paths))?.entries.isEmpty == false, ConsoleAgent.isForThisData(paths) else { return }
        // Busy, or switched off by hand: `status` says so, and the next
        // check-in tries again.
        _ = try? await CalendarAgentStore().apply(.update)
        #endif
    }

    // MARK: - The hourly check-in on a Mac

    private static func installHourlyCheckIn(_ paths: AppPaths) async {
        #if os(macOS)
        guard ConsoleAgent.isForThisData(paths) else { return }
        do {
            try await ConsoleAgent().install()
        } catch {
            print("The hourly check-in couldn't be set up: \(error.localizedDescription) This Mac still reports after backups.")
        }
        #endif
    }

    private static func removeHourlyCheckIn(_ paths: AppPaths) async {
        #if os(macOS)
        guard ConsoleAgent.isForThisData(paths) else { return }
        do {
            try await ConsoleAgent().remove()
        } catch {
            print("The hourly check-in couldn't be removed: \(error.localizedDescription) It does nothing while this Mac isn't connected.")
        }
        #endif
    }
}
