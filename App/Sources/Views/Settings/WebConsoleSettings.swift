import ResticStationCore
import SwiftUI

/// Settings → Web console (`docs/ui-spec.md` §Settings).
struct WebConsoleSettings: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var console: ConsoleModel

    @State private var address = ""
    @State private var confirmsLogOut = false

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
                } else {
                    connectForm
                }
            case .starting:
                progress("Connecting…")
            case .connecting:
                progress("One moment…")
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
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onDisappear { if console.step == .idle { console.clearMessages() } }
        .confirmationDialog("Log out of the web console?", isPresented: $confirmsLogOut) {
            Button("Log Out", role: .destructive) { console.logOut(model.consoleActions) }
        } message: {
            Text("This Mac stops reporting to it. Backups go on, and the console keeps what it already has.")
        }
    }

    // MARK: - Connected

    @ViewBuilder
    private func account(_ connection: ConsoleConnection) -> some View {
        let problem = connection.shownProblem()
        Section {
            StatusRow(
                title: connection.owner.name,
                tone: problem == nil ? .ok : .warning,
                badgeLabel: problem == nil ? "Connected" : "Not reporting",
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
            if let problem {
                Text(problem == .copied
                    ? "This data folder was copied from another computer. Log out, then connect again to report this Mac as a computer of its own."
                    : problem.explanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Log Out…") { confirmsLogOut = true }
        } header: {
            Text("Account")
        } footer: {
            footer("This Mac reports after scheduled backups and about once an hour. " + Self.whatIsSent)
        }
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
        + "backup ran, how it ended and its size. It never sees file or folder names, repository addresses or passwords."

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
