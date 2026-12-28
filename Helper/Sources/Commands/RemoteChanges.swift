import ArgumentParser
import Foundation
import ResticStationCore

/// `remote-changes …`: what the web console may ask this computer to change
/// (#249, `docs/web-console.md` §Changes from the console).
struct RemoteChanges: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remote-changes",
        abstract: "Let the web console ask for other backup settings on this computer, and decide about them.",
        subcommands: [
            RemoteChangesAllow.self, RemoteChangesStop.self, RemoteChangesReview.self, RemoteChangesLog.self,
        ]
    )

    static func connection() throws -> ConsoleConnection {
        guard let connection = try ConsoleStore(paths: .default()).load(), !connection.ended else {
            HelperExit.fail("remote-changes: this computer isn't connected to a web console. `connect` does that first.")
        }
        return connection
    }

    static func ask(_ question: String, answer: () -> String? = { readLine() }) -> String {
        StandardStream.writeToStandardOutput(Data((question + " ").utf8))
        return answer()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }
}

struct RemoteChangesAllow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "allow",
        abstract: "Let the web console ask for other backup settings here. Asks first. Exit 0 allowed, 1 not."
    )

    func run() async throws {
        let paths = AppPaths.default()
        let connection = try RemoteChanges.connection()
        if connection.allowsChanges {
            say("The console may already ask for changes here.")
            return
        }
        say(Self.explanation(connection))
        guard ["y", "yes"].contains(RemoteChanges.ask("Allow this? [y/N]")) else {
            HelperExit.fail("Nothing was changed.")
        }
        let service = try ConsoleReporting.service(paths: paths)
        do {
            try service.allowChanges(true, over: connection.secretId)
        } catch let error as ConsoleError {
            HelperExit.fail("remote-changes allow: \(error.localizedDescription)")
        }
        say("Allowed. `remote-changes stop` ends it, and `remote-changes log` shows what was changed.")
        // The console can offer it right away.
        _ = try? await ConsoleReporting.checkIn(service, ifDue: false)
    }

    static func explanation(_ connection: ConsoleConnection) -> String {
        """
        \(connection.owner.name) (\(connection.owner.email)), and the people who look after their computers on \
        \(connection.address), may then ask this computer for:

          - another name for a backup set, less frequent backups, or keeping more of them. This computer does that by itself.
          - other folders, or anything that could delete older backups sooner: keeping fewer, more frequent backups, \
        or another time for them. That waits until someone here says yes, \
        with `remote-changes review`.

        Nothing else can be changed from there: no repository, command, exclusion or password, and nothing can be \
        restored or deleted. The console also gets the names of the folders that are backed up.

        If other computers use the same config.json without being named in it, a change counts for them too.

        """
    }
}

struct RemoteChangesStop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Take no more changes from the web console. What it changed before stays. Exit 0 ok, 1 error."
    )

    func run() async throws {
        let connection = try RemoteChanges.connection()
        let service = try ConsoleReporting.service(paths: .default())
        do {
            try service.allowChanges(false, over: connection.secretId)
        } catch let error as ConsoleError {
            HelperExit.fail("remote-changes stop: \(error.localizedDescription)")
        }
        say("The console can't change anything here any more.")
        // It then forgets the folders, and refuses what is still open.
        _ = try? await ConsoleReporting.checkIn(service, ifDue: false)
        await ConsoleReporting.updateCalendar(.default())
    }
}

struct RemoteChangesReview: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Show the changes from the web console that wait for a yes here, and decide about each. "
            + "Exit 0 ok or nothing to decide, 1 something couldn't be decided."
    )

    func run() async throws {
        let paths = AppPaths.default()
        let service = try ConsoleReporting.service(paths: paths)
        var failed = false
        do {
            var shown: Set<Int> = []
            // Fetched again after each, because a yes changes the settings
            // that the others are about.
            while let change = try await service.waitingChanges().first(where: { !shown.contains($0.change.id) }) {
                shown.insert(change.change.id)
                say(Self.describe(change))
                if change.reasons.contains(.fewerBackups) {
                    do {
                        say(try await Self.whatIsDeleted(change))
                    } catch let failure as CLIFailure {
                        say("It can't be allowed now, because it isn't known what would be deleted. \(failure.message)\n")
                        failed = true
                        continue
                    }
                }
                switch RemoteChanges.ask("Allow this? [y]es, [n]o, or anything else to decide later:") {
                case "y", "yes": failed = try await !Self.report(service.decide(change, yes: true)) || failed
                case "n", "no": _ = try await Self.report(service.decide(change, yes: false))
                default: say("Until you decide, everything stays as it is.\n")
                }
            }
            if shown.isEmpty { say("Nothing waits for a yes here.") }
        } catch let error as ConsoleError {
            HelperExit.fail("remote-changes review: \(error.localizedDescription)")
        } catch let error as ConfigStoreError {
            HelperExit.fail("remote-changes review: \(error)")
        }
        // The console sees the settings as they are now.
        _ = try? await ConsoleReporting.checkIn(service, ifDue: false)
        await ConsoleReporting.updateCalendar(paths)
        if failed { HelperExit.code(1) }
    }

    /// - Returns: whether it could be decided.
    private static func report(_ decision: ConsoleService.Decision) -> Bool {
        switch decision {
        case .applied: say("Done.\n")
        case .refused: say("Refused. Everything stays as it is, and the console is told.\n")
        case .gone: say("Nothing was changed: it was taken back on the console, or replaced. Run this again to see.\n")
        case .decidedAlready: say("Nothing was changed now: someone here already decided about it. See `remote-changes log`.\n")
        case .changedMeanwhile: say("Nothing was changed, because the settings here changed meanwhile. Run this again.\n")
        }
        return decision == .applied || decision == .refused(.saidNo)
    }

    static func describe(_ waiting: ConsoleService.WaitingChange) -> String {
        let when = waiting.change.askedAt.map { " on \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
        var lines = ["\(waiting.change.askedBy) asked\(when) for other settings of \"\(clean(waiting.before.name))\":", ""]
        lines += RemoteChangeText.differences(from: waiting.before, to: waiting.after).map { "  - \($0)" }
        lines.append("")
        lines += waiting.reasons.compactMap(RemoteChangeText.warning)
        return lines.joined(separator: "\n")
    }

    /// Fresh from every destination, with the policy that was asked for. One
    /// that can't be looked at is a failure: the person would say yes to
    /// something that nobody knows.
    private static func whatIsDeleted(_ waiting: ConsoleService.WaitingChange) async throws -> String {
        let context = try await HelperContext.make(.inspecting)
        var lines: [String] = []
        for destination in waiting.set.destinations {
            do {
                let preview = try await context.engine.previewRetention(waiting.set, destination: destination)
                lines.append(deletions(preview, label: destination.label))
            } catch {
                throw CLIFailure.classifyRepositoryQuery(error, setId: waiting.set.id)
            }
        }
        return (lines + [RemoteChangeText.deletedLater, ""]).joined(separator: "\n")
    }

    static func deletions(_ preview: RetentionPreview, label: String) -> String {
        let removed = preview.groups.flatMap(\.remove)
        return RemoteChangeText.deletions(
            of: removed.count, from: removed.count + preview.keepCount, oldest: removed.map(\.time).min(), label: label
        )
    }
}

struct RemoteChangesLog: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "log",
        abstract: "Show what the web console changed on this computer, and what was refused. Newest first."
    )

    @Option(name: .long, help: "How many to show.")
    var limit = 20

    func validate() throws {
        guard limit > 0 else { throw ValidationError("--limit must be at least 1.") }
    }

    func run() async throws {
        do {
            let entries = try RemoteChangeLog.load(.default()).entries.reversed().prefix(limit)
            say(entries.isEmpty ? "The console hasn't changed anything here." : entries.map(Self.describe).joined(separator: "\n\n"))
        } catch let error as ConsoleError {
            HelperExit.fail("remote-changes log: \(error.localizedDescription)")
        }
    }

    static func describe(_ entry: RemoteChangeLog.Entry) -> String {
        let lines = ["\(entry.at.formatted(.iso8601))  \(RemoteChangeText.outcome(of: entry))"]
            + RemoteChangeText.differences(in: entry).map { "  - \($0)" }
        return lines.joined(separator: "\n")
    }
}

private func clean(_ text: String) -> String { RemoteChangeText.clean(text) }
