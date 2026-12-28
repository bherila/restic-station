import Foundation
import ResticStationCore
import SwiftUI

/// Deciding about changes that the web console asks for (`docs/web-console.md`
/// §Changes from the console). The rules are in Core's `ConsoleService`,
/// which the `remote-changes` command uses too.
@MainActor
final class RemoteChangesModel: ObservableObject {
    /// What one change needs from the rest of the program is in the closures,
    /// so that tests need no console, keychain or restic.
    struct Actions: Sendable {
        /// The connection that the person here saw.
        var allow: @Sendable (Bool, UUID) throws -> Void
        var waiting: @Sendable () async throws -> [Question]
        /// Newest first.
        var log: @Sendable () throws -> [RemoteChangeLog.Entry]
        /// Tells the console, and reads the settings again.
        var finish: @Sendable () async -> Void
    }

    struct Question: Identifiable, Sendable {
        let id: Int
        let askedBy: String
        let askedAt: Date?
        let setName: String
        let changes: [String]
        let warnings: [String]
        /// nil when no backup is deleted because of it.
        let count: (@Sendable () async -> Deletions)?
        let decide: @Sendable (Bool) async throws -> ConsoleService.Decision
    }

    struct Removal: Equatable, Sendable {
        let label: String
        let removed: Int
        let all: Int
        let oldest: Date?
    }

    enum Deletions: Equatable, Sendable {
        case notNeeded
        case counting
        case known([Removal])
        /// It can't be allowed then: nobody knows what it would do.
        case unknown(String)
    }

    enum End: Equatable, Sendable {
        /// There was nothing to decide, or it couldn't be found out.
        case nothing
        /// The person has seen every one.
        case seen
    }

    @Published private(set) var question: Question?
    @Published private(set) var deletions = Deletions.notNeeded
    /// Looking for changes, or doing what was decided.
    @Published private(set) var working = false
    @Published private(set) var end: End?
    @Published private(set) var message: String?
    @Published private(set) var log: [RemoteChangeLog.Entry] = []
    /// Why the switch didn't work.
    @Published private(set) var problem: String?
    @Published private(set) var logProblem: String?

    private var queue: [Question] = []
    /// Decided, or put off. They aren't shown again until it is opened again.
    private var seen: Set<Int> = []
    /// The review that is open. What an earlier one still finds out is ignored.
    private var review: UUID?
    /// The helper has to check in: looking already applies what needs no yes,
    /// also when it fails later.
    private var outOfDate = false
    /// The one that is being carried out.
    private var decision: Task<Void, Never>?

    var canAllow: Bool {
        guard question != nil, !working else { return false }
        switch deletions {
        case .notNeeded, .known: return true
        case .counting, .unknown: return false
        }
    }

    var allowTitle: String {
        guard case .known(let removals) = deletions, removals.contains(where: { $0.removed > 0 }) else { return "Allow" }
        // The same backup can be at several destinations.
        return removals.count == 1 ? "Allow and Delete \(removals[0].removed)" : "Allow and Delete"
    }

    // MARK: - Reviewing

    @discardableResult
    func open(_ actions: Actions) -> Task<Void, Never> {
        message = nil
        seen = []
        return load(actions)
    }

    /// - Parameter done: a change was just made. It has to be said when the
    ///   rest can't be found out.
    private func load(_ actions: Actions, done: Bool = false) -> Task<Void, Never> {
        let id = UUID()
        review = id
        question = nil
        queue = []
        end = nil
        working = true
        return Task {
            let found = await Result { try await actions.waiting() }
            outOfDate = true
            guard review == id else {
                await tell(actions)
                return
            }
            working = false
            switch found {
            case .success(let questions):
                queue = questions.filter { !seen.contains($0.id) }
                // `.seen` closes the sheet, so what was said has to be read first.
                await next(in: id, otherwise: message != nil || seen.isEmpty ? .nothing : .seen)
            case .failure(let error):
                let before = done ? "The change was made." : message
                message = before.map { "\($0) It couldn’t be found out whether something else waits. \(Self.text(error))" } ?? Self.text(error)
                end = .nothing
            }
        }
    }

    private func next(in id: UUID, otherwise: End = .seen) async {
        question = queue.isEmpty ? nil : queue.removeFirst()
        guard let question else {
            end = otherwise
            return
        }
        seen.insert(question.id)
        guard let count = question.count else {
            deletions = .notNeeded
            return
        }
        deletions = .counting
        let counted = await count()
        guard review == id, self.question?.id == question.id else { return }
        deletions = counted
    }

    @discardableResult
    func decide(_ yes: Bool, _ actions: Actions) -> Task<Void, Never>? {
        guard let question, let id = review, !working, !yes || canAllow else { return nil }
        working = true
        message = nil
        let task = Task {
            let result = await Result { try await question.decide(yes) }
            decision = nil
            outOfDate = true
            guard review == id else {
                // Closed meanwhile. It was still decided.
                await tell(actions)
                return
            }
            working = false
            switch result {
            case .success(.applied):
                // The settings are others now, so the questions that are left
                // have to be asked about those.
                await load(actions, done: true).value
            case .success(.refused):
                await next(in: id)
            case .success(.gone):
                seen.remove(question.id)
                message = "Nothing was changed: it was taken back on the console, or replaced."
                await load(actions).value
            case .success(.decidedAlready):
                message = "Nothing was changed now: someone here already decided about it."
                await load(actions).value
            case .success(.changedMeanwhile):
                seen.remove(question.id)
                message = "Nothing was changed, because the settings here changed meanwhile."
                await load(actions).value
            case .failure(let error):
                message = Self.text(error)
            }
        }
        decision = task
        return task
    }

    /// Everything stays as it is until someone decides.
    @discardableResult
    func later() -> Task<Void, Never>? {
        guard let id = review, let question, !working else { return nil }
        message = nil
        return Task {
            // A second click must not skip one that nobody saw.
            guard review == id, self.question?.id == question.id else { return }
            await next(in: id)
        }
    }

    @discardableResult
    func close(_ actions: Actions) -> Task<Void, Never> {
        review = nil
        question = nil
        queue = []
        working = false
        end = nil
        message = nil
        // A check-in now could take the lock that a decision still waits for.
        // The decision tells the console itself then.
        if let decision { return decision }
        return Task { await tell(actions) }
    }

    private func tell(_ actions: Actions) async {
        guard outOfDate else { return }
        outOfDate = false
        await actions.finish()
    }

    // MARK: - Settings

    @discardableResult
    func allow(_ allowed: Bool, over connection: ConsoleConnection, _ actions: Actions) -> Task<Void, Never>? {
        do {
            try actions.allow(allowed, connection.secretId)
            problem = nil
        } catch {
            problem = Self.text(error)
            return nil
        }
        return Task { await actions.finish() }
    }

    func readLog(_ actions: Actions) {
        do {
            let entries = try Array(actions.log().prefix(10))
            if entries != log { log = entries }
            if logProblem != nil { logProblem = nil }
        } catch {
            if logProblem != Self.text(error) { logProblem = Self.text(error) }
        }
    }

    private static func text(_ error: any Error) -> String {
        (error as? ConfigStoreError).map { "\($0)" } ?? error.localizedDescription
    }
}

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
