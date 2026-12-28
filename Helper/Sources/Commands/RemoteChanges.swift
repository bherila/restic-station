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
        or a next one that comes sooner than planned. That waits until someone here says yes, \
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
        for reason in waiting.reasons {
            switch reason {
            case .folders: break
            case .fewerBackups: lines.append("Keeping fewer backups deletes older ones for good.")
            case .moreOften: lines.append("Backing up more often can delete older backups sooner, for good, also those of others in the same repository.")
            case .sooner:
                lines.append("The next backup would come sooner than planned now. Extra backups can delete older ones sooner, for good.")
            }
        }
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
        return (lines + ["The next scheduled backup does this. It looks again at what there is then.", ""]).joined(separator: "\n")
    }

    static func deletions(_ preview: RetentionPreview, label: String) -> String {
        let removed = preview.groups.flatMap(\.remove)
        guard let oldest = removed.map(\.time).min() else { return "\(clean(label)): no backup would be deleted now." }
        return "\(clean(label)): \(removed.count) of \(removed.count + preview.keepCount) backups would be deleted for good, "
            + "the oldest from \(oldest.formatted(date: .abbreviated, time: .omitted))."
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
        let set = entry.setName.map { "\"\(clean($0))\"" } ?? "an unknown set"
        let yes = entry.approved ? ", allowed here" : ""
        let what: String
        switch entry.outcome {
        case .applied: what = "changed\(yes)"
        case .refused: what = "refused, because \(entry.refusal?.explanation ?? "it couldn't be done")"
        case .started: what = "started\(yes), and it isn't known whether it was finished"
        }
        var lines = ["\(entry.at.formatted(.iso8601))  \(set): \(what). \(entry.askedBy) asked."]
        if let before = entry.before, let after = entry.after {
            lines += RemoteChangeText.differences(from: before, to: after).map { "  - \($0)" }
        }
        return lines.joined(separator: "\n")
    }
}

/// A change in words. Names of sets and folders are cleaned, because those
/// from a console can be anything.
enum RemoteChangeText {
    static func differences(from before: RemoteSettings, to after: RemoteSettings) -> [String] {
        var lines: [String] = []
        if !before.name.utf8.elementsEqual(after.name.utf8) { lines.append(name(before.name, after.name)) }
        if before.folders.map({ Data($0.utf8) }) != after.folders.map({ Data($0.utf8) }) { lines += folders(before.folders, after.folders) }
        if before.schedule != after.schedule { lines.append(schedule(before.schedule, after.schedule)) }
        if before.keep != after.keep { lines.append(keep(before.keep, after.keep)) }
        return lines
    }

    static func differences(from before: RemoteChangeLog.Entry.Values, to after: RemoteChangeLog.Entry.Values) -> [String] {
        var lines: [String] = []
        if let old = before.name, let new = after.name { lines.append(name(old, new)) }
        if let old = before.folders, let new = after.folders { lines += folders(old, new) }
        if let old = before.schedule, let new = after.schedule { lines.append(schedule(old, new)) }
        if let old = before.keep, let new = after.keep { lines.append(keep(old, new)) }
        return lines
    }

    private static func name(_ old: String, _ new: String) -> String { "Name: \"\(clean(old))\" becomes \"\(clean(new))\"" }

    private static func folders(_ old: [String], _ new: [String]) -> [String] {
        // Byte for byte, as a file system on Linux tells them apart.
        let oldBytes = Set(old.map { Data($0.utf8) }), newBytes = Set(new.map { Data($0.utf8) })
        let added = new.filter { !oldBytes.contains(Data($0.utf8)) }.map { folder in
            var isFolder = ObjCBool(false)
            let there = FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder)
            return "Also backs up \(clean(folder))\(there ? "" : " (not found here now)")"
        }
        let removed = old.filter { !newBytes.contains(Data($0.utf8)) }.map { "No longer backs up \(clean($0))" }
        return added.isEmpty && removed.isEmpty ? ["The same folders in another order"] : added + removed
    }

    private static func schedule(_ old: Schedule, _ new: Schedule) -> String { "Schedule: \(text(old)) becomes \(text(new))" }

    private static func keep(_ old: RetentionPolicy?, _ new: RetentionPolicy?) -> String { "Keeps: \(text(old)) becomes \(text(new))" }

    static func text(_ schedule: Schedule) -> String {
        func time(_ hour: Int, _ minute: Int) -> String { String(format: "%02d:%02d", hour, minute) }
        switch schedule {
        case .everyMinutes(let minutes): return "every \(minutes) minutes"
        case .hourly(let minute): return "every hour, \(minute) minutes past"
        case .daily(let hour, let minute): return "every day at \(time(hour, minute))"
        case .weekly(let weekday, let hour, let minute):
            let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
            return "every \(days.indices.contains(weekday - 1) ? days[weekday - 1] : "week") at \(time(hour, minute))"
        }
    }

    static func text(_ policy: RetentionPolicy?) -> String {
        let parts = policy.map {
            [($0.keepLast, "last"), ($0.keepHourly, "hourly"), ($0.keepDaily, "daily"), ($0.keepWeekly, "weekly"),
             ($0.keepMonthly, "monthly"), ($0.keepYearly, "yearly")].compactMap { count, kind in count.map { "\($0) \(kind)" } }
        } ?? []
        return parts.isEmpty ? "every backup" : parts.joined(separator: ", ")
    }
}

/// Without what could move the cursor or hide text in a terminal.
private func clean(_ text: String) -> String { ConsoleText.printable(text, most: 1000) }
