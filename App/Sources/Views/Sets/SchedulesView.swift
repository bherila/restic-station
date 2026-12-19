import ResticStationCore
import SwiftUI

/// Read the same machine-resolved plans as the helper. The existing editor
/// owns config writes, and Back Up Now keeps its sync and recovery gates.
struct SchedulesView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var launchd: LaunchdManager
    @StateObject private var pane = PermissionsPaneModel()
    let onEdit: (UUID) -> Void

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Schedules on this Mac").font(.headline)
                        if let checked = launchd.lastChecked {
                            Text("Checked \(checked.formatted(date: .abbreviated, time: .standard))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(launchd.checking ? "Checking…" : "Check Now") { model.refresh() }
                        .disabled(launchd.checking)
                        .help("Refresh background status and backup history without starting a backup.")
                }
            }
            BackgroundAgentSection(pane: pane)
            ForEach(model.config.sets) { set in
                Section {
                    if model.configLoadError != nil || model.configChangedOnDisk {
                        Text("Reload settings to see the current schedule.")
                    } else if let effective = model.resolvedConfig.sets.first(where: { $0.id == set.id }),
                              let health = model.setHealth(for: set.id) {
                        LabeledContent("Schedule", value: SetsCopy.scheduleSummary(effective.schedule))
                        if set.machines?[model.machine.machineId]?.schedule != nil {
                            Text("This Mac uses a schedule override. Change it under Machine overrides.")
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("Last backup")
                            Spacer()
                            if let last = health.lastBackupAt { Text(last.formatted()) }
                            SetHealthBadge(health: health)
                        }
                        if model.scheduleStateFailure == nil {
                            HStack {
                                Text("Next due")
                                Spacer()
                                if model.overdueSetIDs.contains(set.id) {
                                    StatusBadge(tone: .warning, label: "Overdue")
                                }
                                Text(health.nextDue == .distantPast ? "Due now" : health.nextDue.formatted())
                            }
                        } else {
                            Text("Schedule state needs recovery.").foregroundStyle(.red)
                        }
                        if let reason = model.backUpNowUnavailableReason(setId: set.id) {
                            Text(reason).font(.callout).foregroundStyle(.secondary)
                        } else {
                            Button("Back Up Now") { model.backUpNow(setId: set.id) }
                        }
                    } else {
                        Text("Disabled on this Mac. Review Machine overrides to change this.")
                            .foregroundStyle(.secondary)
                    }
                    Button("Edit Backup Set…") { onEdit(set.id) }
                        .disabled(model.configLoadError != nil || model.configChangedOnDisk)
                } header: {
                    Text(set.name)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refresh()
        }
    }
}
