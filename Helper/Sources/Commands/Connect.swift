import ArgumentParser
import Foundation
import ResticStationCore

/// `connect <address>` — report this computer's backup status to a web
/// console (#246, `docs/web-console.md`). Without an address: say whether
/// and where it reports.
struct Connect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Report how backups are doing to a Restic Station web console. Shows a code to type in "
            + "there, then who typed it in, and connects after a yes here. Without an address: show "
            + "the current connection. Exit 0 ok, 1 error or not agreed."
    )

    @Argument(help: "The console's address, such as https://console.example.com.")
    var address: String?

    func run() async throws {
        let paths = AppPaths.default()
        guard let address else {
            let current = try ConsoleStore(paths: paths).load()
            Self.printConnection(current)
            #if os(macOS)
            if current?.ended == false, ConsoleAgent.isForThisData(paths) {
                do { try await ConsoleAgent().verify() }
                catch { say("Hourly check-in needs attention: \(error.localizedDescription)") }
            }
            #endif
            return
        }
        let service = try ConsoleReporting.service(paths: paths)
        do {
            let connection = try await service.connect(to: address) { code in
                say("On the web, go to \(code.enterAt) and type in this code:\n\n    \(code.code)\n\nIt lasts 15 minutes. Waiting…")
            } agree: { owner in
                Self.ask(owner)
            }
            guard let connection else {
                HelperExit.fail("Not connected.")
            }
            say("Connected to \(connection.address). Sending the first report.")
        } catch let error as ConsoleError {
            HelperExit.fail("connect: \(error.localizedDescription)")
        }

        // The console shows something right away. A failure here is tried
        // again later, like any other.
        _ = try? await ConsoleReporting.checkIn(service, ifDue: false)
    }

    /// Whoever typed the code in is the person who will see this computer,
    /// so this is the moment to notice that it was someone else.
    static func ask(_ owner: ConsoleConnection.Owner, answer: () -> String? = { readLine() }) -> Bool {
        say(
            """

            \(owner.name) (\(owner.email)) typed in the code.
            They will see this computer's name, its backup sets, schedules and destination labels, and when \
            each backup ran, how it ended and its size. Never file names, repository addresses or passwords. They can't \
            change anything here unless you allow it later, and only then see the names of the folders.

            """
        )
        StandardStream.writeToStandardOutput(Data("Report to this person? [y/N] ".utf8))
        return ["y", "yes"].contains(answer()?.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static func printConnection(_ connection: ConsoleConnection?) {
        guard let connection else {
            say("This computer isn't connected to a web console.")
            return
        }
        say("This computer reports to \(connection.address), account \(connection.owner.name) (\(connection.owner.email)).")
        if connection.ended {
            say("The connection was ended there, so nothing is sent any more. Run `disconnect`, or `connect` again.")
            return
        }
        say("Last check-in: \(connection.lastSuccess.map { $0.formatted(.iso8601) } ?? "none yet").")
        say(connection.allowsChanges
            ? "It may ask for other backup settings here. `remote-changes stop` ends that."
            : "It can't change anything here. `remote-changes allow` lets it ask.")
        if connection.contactOverdue() { say("The two-hour check-in is overdue. Email alerts may wait longer.") }
        if let problem = connection.shownProblem() {
            say("The last try didn't work. \(problem.explanation)")
        }
    }
}

struct Disconnect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disconnect",
        abstract: "Stop reporting to the web console and remove this computer's key for it. "
            + "Backups go on, and the console keeps what it already has. Exit 0 ok, 1 error."
    )

    func run() async throws {
        let service = try ConsoleReporting.service(paths: .default())
        do {
            guard let (connection, told) = try await service.disconnect() else {
                say("This computer isn't connected to a web console.")
                return
            }
            say("Disconnected from \(connection.address).")
            switch told {
            case .yes: break
            case .couldNot: say("The console couldn't be told. Disconnect this computer there too, on its Computers page.")
            case .leftAlone:
                say("This data folder may be a copy of another computer's. That computer stays connected, so leave it on the console.")
            }
            // No hourly check-in does it any more.
            await ConsoleReporting.updateCalendar(.default())
        } catch let error as ConsoleError {
            HelperExit.fail("disconnect: \(error.localizedDescription)")
        }
    }
}

struct CheckIn: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-in",
        abstract: "Send the backup status to the connected web console now. Runs by itself after backups "
            + "and about once an hour. Exit 0 sent or nothing to do, 1 it didn't arrive."
    )

    @Flag(name: .long, help: .hidden)
    var ifDue = false

    func run() async throws {
        let paths = AppPaths.default()
        let result = try await ConsoleReporting.checkIn(ConsoleReporting.service(paths: paths), ifDue: ifDue)
        await ConsoleReporting.updateCalendar(paths)
        switch result {
        case .done(let runs): say("Sent, with \(runs) new run\(runs == 1 ? "" : "s").")
        case .notConnected: say("This computer isn't connected to a web console.")
        case .busy: say("Another check-in is running.")
        case .notDue: break
        case .ended: HelperExit.fail("check-in: the connection was ended on the console. Run `disconnect`, or `connect` again.")
        case .failed(let problem): HelperExit.fail("check-in: \(problem.explanation)")
        }
    }
}

/// `print` holds text back while output goes to a pipe, and a code that lasts
/// 15 minutes must show up at once.
func say(_ text: String) {
    StandardStream.writeToStandardOutput(Data((text + "\n").utf8))
}
