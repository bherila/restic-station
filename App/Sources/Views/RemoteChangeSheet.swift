import ResticStationCore
import SwiftUI

/// Shown in every window while the web console waits for a yes here
/// (`docs/ui-spec.md` §Settings, Web console).
struct RemoteChangeBanner: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var console: ConsoleModel
    @State private var reviews = false

    var body: some View {
        // The sheet belongs to the outer view: the banner itself goes away
        // while the sheet is still open.
        VStack(spacing: 0) {
            if console.connection?.asksForYes == true {
                HStack(spacing: 12) {
                    Image(systemName: "globe")
                        .foregroundStyle(.blue)
                    Text("The web console asks for a change that needs your yes. Until you decide, everything stays as it is.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Review…") { reviews = true }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
            }
        }
        .sheet(isPresented: $reviews) {
            RemoteChangeSheet(changes: model.remoteChanges)
        }
    }
}

/// One change after the other. "Decide Later" is the default button, so that
/// Return never allows anything.
struct RemoteChangeSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var changes: RemoteChangesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let question = changes.question {
                ask(question)
            } else if changes.end != nil {
                Text(verbatim: changes.message ?? "Nothing waits for your yes any more.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                if let message = changes.message { Text(verbatim: message) }
                progress("Asking the console…")
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .onExitCommand { dismiss() }
        .onAppear { changes.open(model.remoteChangeActions) }
        .onDisappear {
            let model = model
            let work = changes.close(model.remoteChangeActions)
            Task {
                await work.value
                model.console.reload(model.consoleActions)
            }
        }
        .onChange(of: changes.end) { _, end in
            if end == .seen { dismiss() }
        }
    }

    @ViewBuilder
    private func ask(_ question: RemoteChangesModel.Question) -> some View {
        Text(verbatim: "\(question.askedBy) wants to change how this Mac is backed up")
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
        if let message = changes.message {
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "Backup set “\(question.setName)”").foregroundStyle(.secondary)
                ForEach(Array(question.changes.enumerated()), id: \.offset) { _, change in
                    Text(verbatim: change)
                }
                ForEach(question.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                }
                deletions
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 320)
        Text(verbatim: "Asked by \(question.askedBy)\(Self.when(question.askedAt)). Until you decide, everything stays as it is.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            if changes.working { ProgressView().controlSize(.small) }
            Spacer()
            Button(changes.allowTitle, role: changes.allowTitle == "Allow" ? nil : .destructive) {
                changes.decide(true, model.remoteChangeActions)
            }
            .disabled(!changes.canAllow)
            Button("Don’t Allow") { changes.decide(false, model.remoteChangeActions) }
                .disabled(changes.working)
            Button("Decide Later") { changes.later() }
                .keyboardShortcut(.defaultAction)
                .disabled(changes.working)
        }
    }

    @ViewBuilder
    private var deletions: some View {
        switch changes.deletions {
        case .notNeeded:
            EmptyView()
        case .counting:
            progress("Counting the backups that would be deleted…")
        case .known(let removals):
            ForEach(Array(removals.enumerated()), id: \.offset) { _, removal in
                Text(verbatim: RemoteChangeText.deletions(
                    of: removal.removed, from: removal.all, oldest: removal.oldest, label: removal.label
                ))
            }
            Text(verbatim: RemoteChangeText.deletedLater).foregroundStyle(.secondary)
        case .unknown(let why):
            Text(verbatim: "It can’t be allowed now, because it isn’t known what would be deleted. \(why)")
        }
    }

    private static func when(_ date: Date?) -> String {
        date.map { " on \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
    }

    private func progress(_ text: String) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }
}
