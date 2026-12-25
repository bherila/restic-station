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

    private let runner: any ProcessRunning
    private let during: Task<Void, Never>

    /// nil when this computer isn't connected: then nothing is started.
    static func start(
        paths: AppPaths, runner: any ProcessRunning = DefaultProcessRunner(), every: Duration = .seconds(900)
    ) -> ConsoleReporting? {
        guard FileManager.default.fileExists(atPath: paths.consoleFile.path) else { return nil }
        // A first backup can take days. On Linux no other tick starts in the
        // meantime, so without this the computer would seem silent.
        let during = Task {
            while (try? await Task.sleep(for: every)) != nil {
                await run(runner)
            }
        }
        return ConsoleReporting(runner: runner, during: during)
    }

    /// After the work, so that its result is sent right away.
    func finish() async {
        during.cancel()
        await during.value
        await Self.run(runner)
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
            computer: ConsoleComputer(name: name, version: Version.version)
        )
    }

    static func checkIn(_ service: ConsoleService, ifDue: Bool) async throws -> ConsoleService.CheckIn {
        try await service.checkIn(ifDue: ifDue) { await status(paths: .default()) }
    }

    /// The part of `status` that a console shows. A `status` that fails is
    /// itself something to look at.
    static func status(paths: AppPaths) async -> ConsoleStatus {
        guard let (report, config, needsAttention) = try? await Status.collect(paths: paths) else { return .unreadable }
        return ConsoleStatus(needsAttention: needsAttention, sets: report.sets.compactMap { set in
            guard let schedule = config.sets.first(where: { $0.id == set.id })?.schedule else { return nil }
            return ConsoleStatus.Set(
                id: set.id, name: set.name, schedule: schedule, needsAttention: set.needsAttention,
                running: set.isRunning, nextDue: set.nextDue,
                destinations: set.destinations.map {
                    ConsoleStatus.Destination(id: $0.id, label: $0.label, primary: $0.isPrimary, reachable: $0.reachable)
                }
            )
        })
    }

    // MARK: - The hourly check-in on a Mac

    static func installHourlyCheckIn() async {
        #if os(macOS)
        guard ConsoleAgent.isForThisData else { return }
        do {
            try await ConsoleAgent().install()
        } catch {
            print("The hourly check-in couldn't be set up: \(error.localizedDescription) This Mac still reports after backups.")
        }
        #else
        print("It reports after backups and about once an hour, whenever the scheduler runs.")
        #endif
    }

    static func removeHourlyCheckIn() async {
        #if os(macOS)
        guard ConsoleAgent.isForThisData else { return }
        do {
            try await ConsoleAgent().remove()
        } catch {
            print("The hourly check-in couldn't be removed: \(error.localizedDescription) It does nothing while this Mac isn't connected.")
        }
        #endif
    }
}
