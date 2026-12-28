import Foundation
import ResticStationCore

@MainActor
extension AppModel {
    /// The Web console pane's actions, on the same Core code and the same
    /// secret store as the helper's `connect` and `disconnect`.
    var consoleActions: ConsoleModel.Actions {
        let paths = paths
        let helper = helper
        let name = machine.machineId
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let secrets = Result { try makeSecretStore() }
        let service: @Sendable (HourlyProblem) throws -> ConsoleService = { problem in
            ConsoleService(
                paths: paths, secrets: try secrets.get(), computer: ConsoleComputer(name: name, version: version),
                hourly: { wanted in
                    guard ConsoleAgent.isForThisData(paths) else { return }
                    do {
                        if wanted { try await ConsoleAgent().install() } else { try await ConsoleAgent().remove() }
                    } catch {
                        problem.text = error.localizedDescription
                    }
                }
            )
        }
        return ConsoleModel.Actions(
            load: { try ConsoleStore(paths: paths).load() },
            connect: { address, show, agree in
                let problem = HourlyProblem()
                return try await service(problem).connect(to: address, show: show, agree: agree)
                    .map { ConsoleModel.Connected(connection: $0, hourlyProblem: problem.text) }
            },
            disconnect: {
                let problem = HourlyProblem()
                let ended = try await service(problem).disconnect()
                return ConsoleModel.Disconnected(told: ended?.told, hourlyProblem: problem.text)
            },
            checkIn: { await helper.run(.checkIn).isSuccess },
            inspect: {
                guard ConsoleAgent.isForThisData(paths) else { return nil }
                do { try await ConsoleAgent().verify(); return nil }
                catch { return error.localizedDescription }
            },
            repair: { id in
                let issue = HourlyProblem()
                try await service(issue).repairHourly(for: id)
                return issue.text
            }
        )
    }
}

@MainActor
extension AppModel {
    /// Deciding about what the web console asks for, on the same Core code as
    /// the helper's `remote-changes`.
    var remoteChangeActions: RemoteChangesModel.Actions {
        let paths = paths
        let helper = helper
        let name = machine.machineId
        let secrets = Result { try makeSecretStore() }
        let runner = Result { try MaintenanceLookup.resticRunner(self) }
        let service: @Sendable () throws -> ConsoleService = {
            ConsoleService(
                paths: paths, secrets: try secrets.get(), computer: ConsoleComputer(name: name, version: ""), hourly: { _ in }
            )
        }
        return RemoteChangesModel.Actions(
            allow: { try service().allowChanges($0, over: $1) },
            waiting: {
                let made = try service()
                return try await made.waitingChanges().map { waiting in
                    RemoteChangesModel.Question(
                        id: waiting.change.id, askedBy: waiting.change.askedBy, askedAt: waiting.change.askedAt,
                        setName: RemoteChangeText.clean(waiting.before.name),
                        changes: RemoteChangeText.differences(from: waiting.before, to: waiting.after),
                        warnings: waiting.reasons.compactMap(RemoteChangeText.warning),
                        count: waiting.reasons.contains(.fewerBackups) ? { @Sendable in
                            await Self.deletions(waiting.set, runner: runner)
                        } : nil,
                        decide: { try await made.decide(waiting, yes: $0) }
                    )
                }
            },
            log: { try RemoteChangeLog.load(paths).entries.reversed() },
            // The helper tells the console, and sets the Mac's wake-up times.
            // It takes a while, and may make more changes.
            finish: { [weak self] in
                await self?.reloadConfigFromDisk()
                _ = await helper.run(.checkIn)
                await self?.reloadConfigFromDisk()
            }
        )
    }

    /// From every destination, with the policy that was asked for. One that
    /// can't be looked at makes all of it unknown.
    private nonisolated static func deletions(
        _ set: BackupSet, runner: Result<ResticRunner, any Error>
    ) async -> RemoteChangesModel.Deletions {
        guard let policy = set.retention, !policy.isEmpty else { return .unknown("There is no retention policy to look at.") }
        let previews: [DestinationForgetPreview]
        do {
            previews = await MaintenanceModel.dryRun(set: set, policy: policy, runner: try runner.get())
        } catch {
            return .unknown(error.localizedDescription)
        }
        if let failed = previews.first(where: { $0.failure != nil }) {
            return .unknown("\(RemoteChangeText.clean(failed.label)): \(failed.failure ?? "")")
        }
        guard !previews.isEmpty else { return .unknown("This set has no destination on this Mac.") }
        return .known(previews.map {
            RemoteChangesModel.Removal(
                label: $0.label, removed: $0.removeCount, all: $0.removeCount + $0.keepCount, oldest: $0.remove.map(\.time).min()
            )
        })
    }
}

private final class HourlyProblem: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var text: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
