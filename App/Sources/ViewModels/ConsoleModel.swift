import Foundation
import ResticStationCore
import SwiftUI

/// Settings → Web console: connecting this Mac, showing whose account it
/// reports to, and logging out (`docs/web-console.md`). The rules are in
/// Core's `ConsoleService`, which the `connect` command uses too.
@MainActor
final class ConsoleModel: ObservableObject {
    enum Step: Equatable {
        case idle
        case starting
        case waiting(code: String, enterAt: String)
        /// Someone typed the code in. Nothing is connected before a yes here.
        case asking(ConsoleConnection.Owner)
        case connecting
        case loggingOut
        case repairing
    }

    typealias Show = @Sendable (ConsoleService.Code) async -> Void
    typealias Agree = @Sendable (ConsoleConnection.Owner) async -> Bool

    /// What the pane needs from the rest of the program, so that its tests
    /// need no console, keychain or launchd.
    struct Actions: Sendable {
        var load: @Sendable () throws -> ConsoleConnection?
        /// nil when the person here said no. Sets up the hourly check-in too.
        var connect: @Sendable (String, @escaping Show, @escaping Agree) async throws -> Connected?
        /// Removes the hourly check-in too.
        var disconnect: @Sendable () async throws -> Disconnected
        var checkIn: @Sendable () async -> Bool
        var inspect: @Sendable () async -> String?
        var repair: @Sendable (UUID) async throws -> String?
    }

    struct Connected: Sendable {
        let connection: ConsoleConnection
        /// Why the hourly check-in couldn't be set up.
        let hourlyProblem: String?
    }

    struct Disconnected: Sendable {
        /// nil when there was no connection.
        let told: ConsoleService.ConsoleTold?
        let hourlyProblem: String?
    }

    @Published private(set) var connection: ConsoleConnection?
    /// What to say about the last check-in. Kept apart from the connection,
    /// because it also changes with the time alone.
    @Published private(set) var checkInProblem: ConsoleConnection.Problem?
    @Published private(set) var hourlyProblem: String?
    @Published private(set) var overdue = false
    @Published private(set) var helperFailed = false
    @Published private(set) var sending = false
    @Published private(set) var step = Step.idle
    /// Why the last action or reading the connection didn't work.
    @Published private(set) var problem: String?
    /// Something to know that didn't stop the last action.
    @Published private(set) var notice: String?

    private var loadProblem = false
    private var work: Task<Void, Never>?
    private var answer: CheckedContinuation<Bool, Never>?

    var isConnected: Bool { connection.map { !$0.ended } ?? false }

    var reporting: Bool {
        isConnected && connection?.lastSuccess != nil && !overdue && !helperFailed
            && checkInProblem == nil && hourlyProblem == nil
    }

    private var inspection: UUID?

    /// Recheck launchd on opening Settings and periodically while visible.
    /// A failed setup survives closing the pane because we inspect the job
    /// itself, independently of the most recent report.
    func inspect(_ actions: Actions) async {
        guard step == .idle, let current = connection, !current.ended else { return }
        let id = UUID()
        inspection = id
        let result = await actions.inspect()
        guard !Task.isCancelled, inspection == id, step == .idle,
              current.secretId == connection?.secretId, isConnected else { return }
        if result != hourlyProblem { hourlyProblem = result }
    }

    /// Also called every few seconds while the pane is open: check-ins happen
    /// in other processes, and so can `connect` and `disconnect`.
    func reload(_ actions: Actions, now: Date = Date()) {
        reload(load: actions.load, now: now)
    }

    func reload(load: () throws -> ConsoleConnection?, now: Date = Date()) {
        guard step == .idle else { return }
        do {
            let current = try load()
            // What was said about another connection isn't true of this one.
            if current?.secretId != connection?.secretId || current?.ended != connection?.ended {
                clearMessages()
                hourlyProblem = nil
                helperFailed = false
            }
            if current?.lastSuccess != connection?.lastSuccess { helperFailed = false }
            let late = current?.contactOverdue(now: now) ?? false
            if overdue != late { overdue = late }
            if current != connection { connection = current }
            let shown = current?.shownProblem(now: now)
            if shown != checkInProblem { checkInProblem = shown }
            if loadProblem {
                loadProblem = false
                problem = nil
            }
        } catch {
            if connection != nil { connection = nil }
            loadProblem = true
            if problem != error.localizedDescription { problem = error.localizedDescription }
        }
    }

    @discardableResult
    func connect(to address: String, _ actions: Actions) -> Task<Void, Never>? {
        guard step == .idle else { return nil }
        begin(.starting)
        let work = Task {
            do {
                let result = try await actions.connect(
                    address,
                    { [weak self] code in await self?.show(code) },
                    { [weak self] owner in await self?.ask(owner) ?? false }
                )
                if let result {
                    connection = result.connection
                    checkInProblem = result.connection.shownProblem()
                    hourlyProblem = result.hourlyProblem
                    helperFailed = false
                    overdue = result.connection.contactOverdue()
                    // The console shows something right away. A failure is
                    // recorded with the connection and tried again later.
                    Task {
                        await send(actions, for: result.connection.secretId)
                    }
                }
            } catch is CancellationError {
                // Cancel was clicked.
            } catch {
                if !Task.isCancelled { failed(error, actions) }
            }
            step = .idle
        }
        self.work = work
        return work
    }

    private func send(_ actions: Actions, for id: UUID) async {
        guard !sending, connection?.secretId == id else { return }
        sending = true
        defer { sending = false }
        let success = await actions.checkIn()
        reload(actions)
        if isConnected, connection?.secretId == id { helperFailed = !success }
    }

    @discardableResult
    func retry(_ actions: Actions) -> Task<Void, Never>? {
        guard step == .idle, !sending, let current = connection, !current.ended else { return nil }
        begin(.repairing)
        return Task {
            do {
                hourlyProblem = try await actions.repair(current.secretId)
                step = .idle
                reload(actions)
                guard current.secretId == connection?.secretId, isConnected else { return }
                await send(actions, for: current.secretId)
            } catch {
                failed(error, actions)
            }
        }
    }

    private func show(_ code: ConsoleService.Code) {
        guard step == .starting else { return }
        step = .waiting(code: code.code, enterAt: code.enterAt)
    }

    private func ask(_ owner: ConsoleConnection.Owner) async -> Bool {
        guard !Task.isCancelled else { return false }
        step = .asking(owner)
        return await withCheckedContinuation { answer = $0 }
    }

    func reply(_ yes: Bool) {
        guard let answer else { return }
        self.answer = nil
        step = .connecting
        answer.resume(returning: yes)
    }

    private var canBeCancelled: Bool {
        switch step {
        case .starting, .waiting: return true
        case .idle, .asking, .connecting, .loggingOut, .repairing: return false
        }
    }

    func cancel() {
        if answer != nil {
            reply(false)
        } else if canBeCancelled {
            // The console is told that the code is useless, which can take
            // a moment.
            step = .connecting
            work?.cancel()
        }
    }

    @discardableResult
    func logOut(_ actions: Actions) -> Task<Void, Never>? {
        guard step == .idle else { return nil }
        begin(.loggingOut)
        return Task {
            do {
                let result = try await actions.disconnect()
                connection = nil
                let notices = [
                    result.told == .couldNot
                        ? "The console couldn’t be told. Disconnect this Mac there too, on its Computers page." : nil,
                    result.told == .leftAlone
                        ? "This data folder may be a copy of another computer’s. That computer stays connected, so leave it on the console."
                        : nil,
                    result.hourlyProblem.map {
                        "The hourly check-in couldn’t be removed. \($0) It does nothing while this Mac isn’t connected."
                    },
                ].compactMap { $0 }
                notice = notices.isEmpty ? nil : notices.joined(separator: " ")
            } catch {
                failed(error, actions)
            }
            step = .idle
        }
    }

    /// An action that fails can still have changed the connection. That is
    /// read first, so that the next reload doesn't take it for someone
    /// else's change and clear the reason.
    private func failed(_ error: Error, _ actions: Actions) {
        step = .idle
        reload(actions)
        loadProblem = false
        problem = error.localizedDescription
    }

    private func begin(_ next: Step) {
        inspection = nil // never publish a check started before a repair
        step = next
        clearMessages()
    }

    /// Also when the pane is left: what was said there has been read then.
    func clearMessages() {
        problem = nil
        loadProblem = false
        notice = nil
    }
}
