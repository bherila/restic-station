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

private final class HourlyProblem: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var text: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
