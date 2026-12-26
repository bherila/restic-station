import AppKit
import ResticStationCore
import ServiceManagement
import SwiftUI

/// Settings → Permissions & background (`docs/ui-spec.md` §Settings,
/// `docs/keychain-and-fda.md` §2/§3).
///
/// Two cards, both of them alarms rather than settings: without Full Disk
/// Access the scheduled helper reads nothing but the files the user could
/// have copied by hand, and without the background agent nothing runs when
/// the app is closed. Neither failure produces an error dialog anywhere else
/// in the app — they produce backups that quietly contain less than the user
/// thinks, or no backups at all. Every state here therefore says what is
/// wrong, and offers exactly one next step.
struct PermissionsView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var pane = PermissionsPaneModel()

    var body: some View {
        Form {
            fullDiskAccessSection
            BackgroundAgentSection(pane: pane)
        }
        .formStyle(.grouped)
        .onAppear { pane.refreshAppVerdict() }
        .onDisappear { pane.cancelRecheck() }
        // Returning from System Settings is the moment a grant/revoke
        // becomes true, and nothing notifies us — re-probe on activation.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pane.refreshAppVerdict()
            model.refresh()
        }
    }

    // MARK: - Full Disk Access

    @ViewBuilder
    private var fullDiskAccessSection: some View {
        Section {
            StatusRow(
                title: "App",
                tone: tone(for: pane.appVerdict),
                badgeLabel: pane.appVerdict.label,
                detail: pane.appVerdict.detail
            )

            StatusRow(
                title: "Background agent",
                tone: tone(for: model.agentFullDiskAccess),
                badgeLabel: model.agentFullDiskAccess.label,
                detail: model.agentFullDiskAccess.detail,
                isBusy: pane.recheck == .waiting
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Re-check") {
                        pane.recheckAgent(model: model)
                    }
                    .disabled(pane.recheck == .waiting)

                    Button("Open Full Disk Access settings") {
                        pane.openFullDiskAccessSettings()
                    }
                }

                if let message = pane.recheck.message {
                    Label {
                        Text(message)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: pane.recheck.tone.symbolName)
                            .foregroundStyle(pane.recheck.tone.color)
                    }
                    .font(.callout)
                }
            }

            if !model.agentFullDiskAccess.isGranted {
                HelperAccessInstructions()
            }
        } header: {
            Text("Full Disk Access")
        } footer: {
            Text("macOS hides files like Mail and Safari data from apps without Full Disk Access, and "
                + "never asks — a backup would simply skip them. Restic Station checks the app and "
                + "the background agent separately, because macOS can grant one and not the other.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func tone(for verdict: FdaVerdict) -> StatusTone {
        switch verdict {
        case .granted: return .ok
        case .denied: return .problem
        case .unknown: return .unknown
        }
    }
}

/// One set of instructions for setup and the permanent permission pane.
struct HelperAccessInstructions: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Allow the backup helper").font(.headline)
            Text("1. Open Full Disk Access and turn on Restic Station. The helper may need its own entry.")
            Text("2. Click +, press ⇧⌘G, paste the path below and click Open. Turn on restic-station-helper.")
            CopyablePath(text: CalendarAgent.helper, helpText: "Copy the installed helper path")
            Button("Show Helper in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: CalendarAgent.helper)])
            }
            Text("3. Return here and choose Re-check. Only macOS can grant access. Re-check can start due backups.")
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Don't report setup complete merely because macOS accepted a registration.
enum AgentSetup: Equatable {
    case install, migrate, checking, repair, recover, ready

    init(enabled: Bool, calendar: Bool, state: LaunchdManager.LoadState) {
        if !enabled { self = .install }
        else if !calendar { self = .migrate }
        else if state == .legacyConflict { self = .recover }
        else if state == .unchecked { self = .checking }
        else if state == .loaded { self = .ready }
        else { self = .repair }
    }

    var title: String? {
        switch self {
        case .install: return "Enable Background Agent"
        case .migrate: return "Use Calendar Schedule"
        case .repair: return "Repair Schedule"
        case .recover: return "Recover Calendar…"
        case .ready, .checking: return nil
        }
    }
}

struct AgentSetupControls: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var launchd: LaunchdManager
    @ObservedObject var pane: PermissionsPaneModel
    var allowRemoval = false
    @State private var confirmingRecovery = false

    var body: some View {
        let setup = AgentSetup(enabled: launchd.isEnabled, calendar: launchd.calendarInstalled, state: launchd.loadState)
        VStack(alignment: .leading, spacing: 8) {
            if launchd.needsApproval || launchd.loadState == .missing {
                Text("Allow background activity in System Settings → General → Login Items & Extensions. Then return here.")
                Button("Open Login Items Settings") { launchd.openLoginItemsSettings() }
            }
            HStack {
                if let title = setup.title {
                    Button(title) {
                        if setup == .recover { confirmingRecovery = true }
                        else { pane.enableAgent(launchd: launchd) }
                    }
                    .disabled(model.configLoadError != nil || model.configChangedOnDisk)
                    .alert("Recover the calendar schedule?", isPresented: $confirmingRecovery) {
                        Button("Cancel", role: .cancel) {}
                        Button("Recover Calendar") { pane.enableAgent(launchd: launchd, recovering: true) }
                    } message: {
                        Text("The older background agent is using the calendar’s name. Remove its registration and "
                            + "load the saved calendar? Overdue backups and checks may start immediately.")
                    }
                }
                if allowRemoval && launchd.isEnabled && setup != .recover {
                    Button("Remove") { pane.removeAgent(launchd: launchd, model: model) }
                }
                if pane.agentOperationInProgress { ProgressView().controlSize(.small) }
            }
            .disabled(pane.agentOperationInProgress)
            if let error = pane.agentError ?? launchd.calendarError {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct BackgroundAgentSection: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var launchd: LaunchdManager
    @ObservedObject var pane: PermissionsPaneModel

    var body: some View {
        Section {
            StatusRow(
                title: "Background agent",
                tone: agentTone,
                badgeLabel: agentLabel,
                detail: launchd.diagnostic ?? loadDetail
            )

            AgentSetupControls(pane: pane, allowRemoval: true)
        } header: {
            Text("Background agent")
        } footer: {
            Text("macOS checks for due backups at login and at your scheduled times, even with the app closed. "
                + "Interval schedules also use a two-minute timer. Enabling the agent can start overdue work immediately.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var loadDetail: String {
        switch launchd.loadState {
        case .unchecked: return "Checking whether macOS loaded the helper…"
        case .loaded: return "macOS has loaded the helper. Check the last backup and next due time for each set."
        case .outdated: return "Your schedules differ from the active calendar. Check settings and repair the schedule."
        case .legacyConflict: return "The older agent is loaded instead of the saved calendar. Choose Recover Calendar."
        case .launchFailed: return LaunchctlCommand.launchFailureMessage
        case .missing: return "macOS hasn’t loaded the helper. Check Login Items, then choose Repair Schedule."
        case .unknown: return "Couldn’t verify the helper with macOS. Check again in Backup Sets → Schedules."
        }
    }

    private var agentTone: StatusTone {
        switch launchd.status {
        case .enabled: return launchd.calendarInstalled && launchd.loadState == .loaded ? .ok : .warning
        case .requiresApproval: return .warning
        case .notRegistered, .notFound: return .problem
        @unknown default: return .unknown
        }
    }

    private var agentLabel: String {
        switch launchd.status {
        case .enabled:
            if !launchd.calendarInstalled { return "Legacy agent" }
            switch launchd.loadState {
            case .loaded: return "Loaded"
            case .outdated: return "Out of date"
            case .legacyConflict: return "Legacy agent"
            case .launchFailed: return "Launch failed"
            case .missing: return "Not loaded"
            case .unknown: return "Unverified"
            case .unchecked: return "Checking"
            }
        case .requiresApproval: return "Requires approval"
        case .notRegistered: return "Not registered"
        case .notFound: return launchd.embeddedAgentExists ? "Not registered" : "Not found"
        @unknown default: return "Unknown"
        }
    }

}

// MARK: - PermissionsPaneModel

/// Transient state for the Permissions pane: the in-process FDA verdict, the
/// re-check state machine, and the last agent-registration error.
@MainActor
final class PermissionsPaneModel: ObservableObject {
    @Published private(set) var appVerdict: FdaVerdict = .unknown(reason: "Not checked yet.")
    @Published private(set) var recheck: RecheckPhase = .idle
    @Published private(set) var agentError: String?
    @Published private(set) var agentOperationInProgress = false

    /// How long to wait for the agent to write a fresh
    /// `state/fda-check.json` after the kickstart (T18: "timeout 30 s →
    /// keep unknown + hint").
    /// `nonisolated` so the (non-isolated) `RecheckPhase.message` strings
    /// can quote the same number the state machine actually uses.
    nonisolated static let recheckTimeout: TimeInterval = 30
    nonisolated private static let pollInterval: UInt64 = 400_000_000 // 400 ms

    private var recheckTask: Task<Void, Never>?

    // MARK: App probe

    func refreshAppVerdict() {
        appVerdict = FullDiskAccessProbe.probeInProcess()
    }

    // MARK: Re-check

    /// Triggers a **launchd-context** Full Disk Access probe by restarting
    /// the agent, then waits for the state file to change.
    ///
    /// The gate is the safety-critical part. `kickstartTick(restart: true)`
    /// passes `launchctl kickstart -k`, which **kills the running instance
    /// of the agent first** — and the agent is the process that runs
    /// backups. Firing it during a backup would abort that backup partway
    /// through (leaving an interrupted run for the next tick to recover),
    /// purely to satisfy a permissions check the user could have run a
    /// minute later. So: no run in flight, or no kickstart.
    ///
    /// The check is made against freshly re-read state, not the debounced
    /// copy in memory, and it counts app-initiated invocations that have not
    /// yet produced a `current-run-*.json` (`AppModel.pendingActionSetIds`)
    /// as busy. A residual race remains — a scheduled tick can start a
    /// backup in the milliseconds between the check and the kickstart — and
    /// is accepted: it is bounded by the tick interval, the interrupted run
    /// is recovered on the next tick, and the alternative (never offering a
    /// re-check) leaves the user with no way to verify the agent at all.
    func recheckAgent(model: AppModel) {
        guard recheckTask == nil else { return }

        // Re-read state synchronously: `StateWatcher` publishes on a 250 ms
        // debounce, and "is a backup running?" must not be answered from a
        // stale snapshot.
        model.refresh()

        let busy = model.setsWithWorkInFlight
        guard busy.isEmpty else {
            recheck = .blocked(setNames: busy)
            return
        }
        guard model.launchd.status == .enabled else {
            recheck = .agentUnavailable
            return
        }

        let before = model.stateWatcher.fdaCheck
        model.launchd.kickstartTick(restart: true)
        if let kickstartError = model.launchd.lastKickstartError {
            recheck = .failed(kickstartError)
            return
        }

        recheck = .waiting
        recheckTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(Self.recheckTimeout)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: Self.pollInterval)
                if Task.isCancelled { return }
                model.stateWatcher.reloadNow()
                if Self.isFresherLaunchdRecord(model.stateWatcher.fdaCheck, than: before) {
                    self?.recheck = .completed
                    self?.recheckTask = nil
                    return
                }
            }
            self?.recheck = .timedOut
            self?.recheckTask = nil
        }
    }

    func cancelRecheck() {
        recheckTask?.cancel()
        recheckTask = nil
        if recheck == .waiting {
            recheck = .idle
        }
    }

    /// Only a **new** record written from the **launchd** context ends the
    /// wait. Anything else (an unchanged file, or one written by a
    /// helper the app spawned itself) is not the evidence we asked for, and
    /// accepting it would let the badge claim the agent has access on the
    /// strength of the app's own permissions.
    private static func isFresherLaunchdRecord(_ current: FdaCheckResult?, than previous: FdaCheckResult?) -> Bool {
        guard let current, current.context == "launchd" else { return false }
        guard let previous else { return true }
        return current != previous && current.checkedAt > previous.checkedAt
    }

    // MARK: Agent registration

    func enableAgent(launchd: LaunchdManager, recovering: Bool = false) {
        guard !agentOperationInProgress else { return }
        agentOperationInProgress = true
        agentError = nil
        Task { @MainActor in
            defer { agentOperationInProgress = false }
            do {
                if recovering { try await launchd.recoverCalendar() }
                else { try await launchd.register() }
            } catch { agentError = error.localizedDescription }
        }
    }

    func removeAgent(launchd: LaunchdManager, model: AppModel) {
        guard !agentOperationInProgress else { return }
        model.refresh()
        let busy = model.setsWithWorkInFlight
        guard busy.isEmpty else {
            agentError = "Wait for the current backup to finish before removing the background agent: "
                + busy.joined(separator: ", ")
            return
        }

        agentOperationInProgress = true
        agentError = nil
        Task { @MainActor [weak self] in
            defer { self?.agentOperationInProgress = false }
            do {
                try await launchd.unregister()
            } catch {
                self?.agentError = error.localizedDescription
            }
        }
    }

    // MARK: Deep link

    /// `docs/keychain-and-fda.md` §2. There is no API to request Full Disk
    /// Access — opening the pane is the only thing an app can do.
    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - RecheckPhase

    enum RecheckPhase: Equatable {
        case idle
        /// Refused because a backup is running — `-k` would kill it.
        case blocked(setNames: [String])
        /// The agent is not enabled, so there is nothing to kickstart.
        case agentUnavailable
        case waiting
        case completed
        case timedOut
        case failed(String)

        var message: String? {
            switch self {
            case .idle:
                return nil
            case .blocked(let setNames):
                let list = setNames.joined(separator: ", ")
                return "Waiting for the current backup to finish — re-checking restarts the background "
                    + "agent, which would interrupt \(list). Try again when it is done."
            case .agentUnavailable:
                return "Enable the background agent before checking its permissions."
            case .waiting:
                return "Restarting the background agent and waiting for its report (up to "
                    + "\(Int(PermissionsPaneModel.recheckTimeout)) seconds)…"
            case .completed:
                return "The background agent reported just now."
            case .timedOut:
                return "The background agent did not report within "
                    + "\(Int(PermissionsPaneModel.recheckTimeout)) seconds, so its Full Disk Access "
                    + "status stays unknown. Check that the agent is enabled, then try again — or add "
                    + "the helper to Full Disk Access by hand using the steps below."
            case .failed(let reason):
                return reason
            }
        }

        var tone: StatusTone {
            switch self {
            case .idle, .waiting: return .inProgress
            case .completed: return .ok
            case .blocked, .agentUnavailable, .timedOut: return .warning
            case .failed: return .problem
            }
        }
    }
}
