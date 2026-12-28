import ResticStationCore
import SwiftUI

/// Settings → Web console (`docs/ui-spec.md` §Settings).
struct WebConsoleSettings: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var console: ConsoleModel
    @StateObject private var changes = RemoteChangesModel()

    @State private var address = ""
    @State private var confirmsLogOut = false
    @State private var confirmsChanges = false
    /// The one that was on the screen when the switch was clicked.
    @State private var mayAsk: ConsoleConnection?

    var body: some View {
        Form {
            if let problem = console.problem {
                message(problem, symbol: "exclamationmark.triangle.fill", color: .red)
            }
            if let notice = console.notice {
                message(notice, symbol: "info.circle.fill", color: .secondary)
            }
            switch console.step {
            case .idle:
                if let connection = console.connection, !connection.ended {
                    account(connection)
                    changesFromThere(connection)
                } else {
                    connectForm
                }
            case .starting:
                progress("Connecting…")
            case .connecting:
                progress("One moment…")
            case .repairing:
                progress("Checking hourly reporting…")
            case .loggingOut:
                progress("Logging out…")
            case .waiting(let code, let enterAt):
                waiting(code: code, enterAt: enterAt)
            case .asking(let owner):
                asking(owner)
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                console.reload(model.consoleActions)
                changes.readLog(model.remoteChangeActions)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .task(id: console.connection?.secretId) {
            while console.isConnected && !Task.isCancelled {
                await console.inspect(model.consoleActions)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onDisappear { if console.step == .idle { console.clearMessages() } }
        .confirmationDialog("Log out of the web console?", isPresented: $confirmsLogOut) {
            Button("Log Out", role: .destructive) { console.logOut(model.consoleActions) }
        } message: {
            Text("This Mac stops reporting to it. Backups go on, and the console keeps what it already has.")
        }
        .confirmationDialog(
            "Let the console ask for other backup settings?", isPresented: $confirmsChanges, presenting: mayAsk
        ) { connection in
            Button("Allow") { allowChanges(true, connection) }
        } message: { connection in
            Text(verbatim: "\(connection.owner.name) (\(connection.owner.email)), and the people who look after their computers on "
                + "\(connection.address), can then ask this Mac for another name, other folders, another schedule or another retention "
                + "policy. Another name, less frequent backups and keeping more happen by themselves. Other folders, another time, and "
                + "anything else that could delete older backups sooner wait for a yes on this Mac. The console also gets the names of "
                + "the folders that are backed up. If other computers use the same configuration without settings of their own in it, "
                + "a change counts for them too.")
        }
    }

    // MARK: - Connected

    @ViewBuilder
    private func account(_ connection: ConsoleConnection) -> some View {
        let problem = console.checkInProblem
        Section {
            StatusRow(
                title: connection.owner.name,
                tone: console.reporting ? .ok : .warning,
                badgeLabel: console.reporting ? "Connected" : "Check reporting",
                detail: connection.owner.email
            )
            LabeledContent("Console") {
                if let url = URL(string: connection.address) {
                    Link(connection.address, destination: url)
                } else {
                    Text(connection.address)
                }
            }
            LabeledContent("This Mac’s name there", value: model.machine.machineId)
            LabeledContent("Connected since") {
                Text(connection.connectedAt, format: .dateTime.year().month().day())
            }
            LabeledContent("Last check-in") {
                if let last = connection.lastSuccess {
                    Text(last, format: .dateTime.year().month().day().hour().minute())
                } else {
                    Text("None yet")
                }
            }
            if let issue = console.hourlyProblem {
                Text("Hourly check-in needs attention. \(issue)").font(.callout)
            }
            if console.overdue {
                Text("No recent check-in. The console expects contact within two hours. Email alerts can wait longer.")
                    .font(.callout)
            }
            if console.helperFailed && problem == nil {
                Text("The helper couldn’t check in. Check the installed app and try again.").font(.callout)
            }
            if let problem {
                Text(problem == .copied
                    ? "This data folder was copied from another computer. Log out, then connect again to report this Mac as a computer of its own."
                    : problem.explanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(console.hourlyProblem == nil ? "Check In Now" : "Repair and Check In") {
                console.retry(model.consoleActions)
            }
            .disabled(console.sending)
            Button("Log Out…") { confirmsLogOut = true }
        } header: {
            Text("Account")
        } footer: {
            footer((ConsoleAgent.isForThisData(model.paths)
                ? "This Mac checks in after scheduled backups and about once an hour. "
                : "Hourly check-ins apply only to the default data folder of a signed-in user. ") + Self.whatIsSent)
        }
    }

    // MARK: - Changes from there

    @ViewBuilder
    private func changesFromThere(_ connection: ConsoleConnection) -> some View {
        Section {
            Toggle("Let the console ask for other backup settings", isOn: Binding(
                get: { connection.allowsChanges },
                set: { wanted in
                    guard wanted else { return allowChanges(false, connection) }
                    mayAsk = connection
                    confirmsChanges = true
                }
            ))
            ForEach([changes.problem, changes.logProblem].compactMap { $0 }, id: \.self) {
                Text(verbatim: $0).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !changes.log.isEmpty {
                DisclosureGroup("Last changes") {
                    ForEach(Array(changes.log.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.at, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: RemoteChangeText.outcome(of: entry))
                            ForEach(RemoteChangeText.differences(in: entry), id: \.self) { Text(verbatim: $0).font(.callout) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    }
                }
            }
        } header: {
            Text("Changes from the console")
        } footer: {
            footer("Another name, less frequent backups and keeping more are applied by themselves. Other folders, and anything that could "
                + "delete older backups sooner, wait for your yes here. Nothing else can be changed from there.")
        }
    }

    private func allowChanges(_ allowed: Bool, _ connection: ConsoleConnection) {
        changes.allow(allowed, over: connection, model.remoteChangeActions)
        console.reload(model.consoleActions)
    }

    // MARK: - Connecting

    @ViewBuilder
    private var connectForm: some View {
        Section {
            if let ended = console.connection, ended.ended {
                Text("\(ended.owner.name) (\(ended.owner.email)) was connected at \(ended.address). The connection was ended there, "
                    + "so nothing is sent any more.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Log Out…") { confirmsLogOut = true }
            }
            TextField("Address", text: $address, prompt: Text(verbatim: "https://console.example.com"))
                .autocorrectionDisabled()
                .onSubmit(connect)
            Button("Connect…", action: connect)
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Web console")
        } footer: {
            footer("Optional. A Restic Station web console shows how several computers’ backups are doing on one page. "
                + Self.whatIsSent)
        }
    }

    @ViewBuilder
    private func waiting(code: String, enterAt: String) -> some View {
        Section {
            if let url = URL(string: enterAt) {
                Link("Open the console and sign in", destination: url)
            }
            Text("Then type in this code there:")
            Text(code)
                .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            HStack {
                ProgressView().controlSize(.small)
                Text("Waiting. The code works for 15 minutes.").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { console.cancel() }
            }
        } header: {
            Text("Connect this Mac")
        }
    }

    @ViewBuilder
    private func asking(_ owner: ConsoleConnection.Owner) -> some View {
        Section {
            Text("\(owner.name) (\(owner.email)) typed in the code. Report to this person?")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Don’t Connect") { console.reply(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { console.reply(true) }
            }
        } header: {
            Text("Connect this Mac")
        } footer: {
            footer(Self.whatIsSent)
        }
    }

    // MARK: - Small parts

    private static let whatIsSent = "It sees this Mac’s name, its backup sets, schedules and destination labels, and when each "
        + "backup ran, how it ended and its size. It never sees file names, repository addresses or passwords. It can’t change anything here, or see the names of "
        + "folders, unless you allow that later."

    private func connect() {
        console.connect(to: address, model.consoleActions)
    }

    private func footer(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    private func progress(_ text: String) -> some View {
        Section {
            HStack {
                ProgressView().controlSize(.small)
                Text(text)
            }
        }
    }

    private func message(_ text: String, symbol: String, color: Color) -> some View {
        Section {
            Label {
                Text(text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).foregroundStyle(color)
            }
            .font(.callout)
        }
    }
}
