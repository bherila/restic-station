import Combine
import Foundation
import ResticStationCore
import ServiceManagement

#if canImport(Darwin)
import Darwin
#endif

/// The embedded service remains addressable so earlier installs can
/// unregister it. New installs use one conventional per-user calendar job.
@MainActor
public final class LaunchdManager: ObservableObject {
    /// Filename of the embedded plist; `SMAppService.agent(plistName:)`
    /// resolves it inside `Contents/Library/LaunchAgents/`. A mismatch here
    /// is exactly what produces `.notFound`.
    /// `nonisolated` so it is usable from the (nonisolated) default
    /// argument of `init` and from any context that just needs the name.
    public nonisolated static let plistName = LaunchctlCommand.helperPlistName
    /// The launchd label — must equal `plistName` minus `.plist`.
    public nonisolated static let label = LaunchctlCommand.helperLabel

    /// Last known registration status. Not observable by macOS push, so it
    /// is refreshed explicitly: on `init`, after `register`/`unregister`,
    /// and whenever the UI becomes active (e.g. the menu opens, or the app
    /// returns from System Settings after an approval).
    @Published public private(set) var status: SMAppService.Status
    /// Human-readable explanation of the current `status` — including the
    /// "copy to /Applications" hint when the app is running out of
    /// DerivedData, which is the overwhelmingly likely cause of `.notFound`
    /// during development. `nil` when everything is fine (`.enabled`).
    @Published public private(set) var diagnostic: String?
    /// Last failure requesting an immediate tick.
    @Published public private(set) var lastKickstartError: String?

    /// Whether this copy of the app actually contains the LaunchAgent plist.
    /// macOS can report `.notFound` before a first registration even when the
    /// resource is present, so the UI must not turn that status alone into a
    /// false "broken installation" diagnosis.
    public let embeddedAgentExists: Bool

    enum LoadState: Equatable, Sendable {
        case unchecked, loaded, missing, launchFailed, outdated, unknown, legacyConflict

        init(exitCode: Int32?, output: Data = Data()) {
            switch exitCode {
            case 0: self = LaunchctlCommand.launchFailed(in: output) ? .launchFailed : .loaded
            case 113: self = .missing // launchctl reports "could not find service"
            default: self = .unknown
            }
        }

        var needsAttention: Bool { self == .outdated || self == .missing || self == .unknown || self == .launchFailed || self == .legacyConflict }
    }

    @Published private(set) var loadState: LoadState = .unchecked
    @Published private(set) var lastChecked: Date?
    @Published private(set) var checking = false
    private var probeGeneration = 0
    @Published private(set) var calendarInstalled = false
    @Published private(set) var calendarError: String?
    private var updating = false
    private var pendingUpdate = false

    private var installedApp: Bool {
        bundlePath == "/Applications/Restic Station.app"
            && ProcessInfo.processInfo.environment["RESTIC_STATION_DATA_DIR", default: ""].isEmpty
    }

    private let service: SMAppService
    private let bundlePath: String

    public init(
        service: SMAppService = SMAppService.agent(plistName: LaunchdManager.plistName),
        bundlePath: String = Bundle.main.bundlePath
    ) {
        self.service = service
        self.bundlePath = bundlePath
        self.embeddedAgentExists = Self.embeddedAgentExists(in: bundlePath)
        self.status = service.status
        self.diagnostic = Self.diagnostic(for: service.status, bundlePath: bundlePath)
    }

    // MARK: - Status

    /// Re-reads `SMAppService.status` and recomputes `diagnostic`. Cheap;
    /// call it liberally (there is no notification for status changes —
    /// the user can toggle the login item in System Settings at any time,
    /// behind our back).
    public func refreshStatus() {
        calendarInstalled = FileManager.default.fileExists(atPath: CalendarAgent.file.path)
        status = calendarInstalled ? .enabled : service.status
        diagnostic = !calendarInstalled && status == .enabled
            ? "This installation uses the older interval agent. Switch to calendar scheduling to use your backup times."
            : Self.diagnostic(for: status, bundlePath: bundlePath)
        probeGeneration &+= 1
        let generation = probeGeneration
        guard status == .enabled else {
            checking = false
            lastChecked = Date()
            loadState = .unchecked
            return
        }
        checking = true
        Task { [weak self] in
            let result = try? await DefaultProcessRunner().run(
                [LaunchctlCommand.executablePath] + LaunchctlCommand.printArgv(uid: getuid()),
                env: nil, currentDirectory: nil, onStdoutLine: nil, onStderrLine: nil, timeout: 5
            )
            // Returning from System Settings or changing registration supersedes an old probe.
            guard let self, self.probeGeneration == generation else { return }
            let state = LoadState(exitCode: result?.exitCode, output: result?.stdout ?? Data())
            if self.calendarInstalled, self.service.status == .enabled, let result,
               CalendarAgentStore.isLegacyJob(result) {
                self.loadState = .legacyConflict
            } else if self.calendarInstalled, state == .loaded, let result {
                let plan = await Task.detached { try? CalendarAgentStore.currentPlan() }.value
                guard self.probeGeneration == generation else { return }
                self.loadState = plan?.matches(result.stdout) == true ? .loaded : .outdated
            } else {
                self.loadState = state
            }
            self.lastChecked = Date()
            self.checking = false
        }
    }

    /// Registration alone does not establish that launchd loaded the job.
    public var isEnabled: Bool {
        status == .enabled
    }

    /// `true` when the user must flip the switch themselves in System
    /// Settings → General → Login Items & Extensions; the UI's call to
    /// action is `openLoginItemsSettings()`.
    public var needsApproval: Bool {
        status == .requiresApproval
    }

    // MARK: - Registration

    /// A migration is an explicit user action. The old and new jobs share
    /// the label, so a second scheduler cannot start alongside the first.
    public func register() async throws {
        guard installedApp, FileManager.default.isExecutableFile(atPath: CalendarAgent.helper) else {
            throw CalendarAgentError.failed("Open the installed copy of Restic Station in Applications to enable schedules.")
        }
        defer { refreshStatus() }
        if !FileManager.default.fileExists(atPath: CalendarAgent.file.path),
           service.status == .enabled || service.status == .requiresApproval {
            _ = try CalendarAgentStore.currentPlan()
            try await removeLegacy()
        }
        try await CalendarAgentStore().apply(.enable)
        calendarError = nil
    }

    /// Invoked only after confirmation. A stale alert must never fall
    /// through to ordinary registration or remove a different job.
    func recoverCalendar() async throws {
        defer { refreshStatus() }
        guard installedApp, embeddedAgentExists, loadState == .legacyConflict,
              HelperInvoker.helperURL.path == CalendarAgent.helper else { throw CalendarAgentError.unmanaged }
        try await CalendarAgentStore().recoverLegacy(
            unregister: {
                guard self.service.status == .enabled else { throw CalendarAgentError.unmanaged }
                try await self.service.unregister()
            },
            removed: { self.service.status == .notRegistered }
        )
        calendarError = nil
    }

    private func removeLegacy() async throws {
        let paths = AppPaths.default()
        let lock = FileLock(path: paths.tickLockFile, trustedRoot: paths.root)
        try CalendarAgentStore.acquire(lock)
        defer { lock.release() }
        try await service.unregister()
    }

    public func unregister() async throws {
        guard installedApp else { throw CalendarAgentError.unmanaged }
        defer { refreshStatus() }
        if FileManager.default.fileExists(atPath: CalendarAgent.file.path) {
            try await CalendarAgentStore().apply(.remove)
        } else {
            try await removeLegacy()
        }
        calendarError = nil
    }

    /// Coalesce quick successive saves. The store reads the committed,
    /// machine-resolved plan under the installer lock on every attempt.
    func scheduleChanged() {
        guard installedApp else { return }
        guard FileManager.default.fileExists(atPath: CalendarAgent.file.path) else {
            if service.status == .enabled { kickstartTick() }
            return
        }
        pendingUpdate = true
        guard !updating else { return }
        updating = true
        Task {
            defer { updating = false; refreshStatus() }
            while pendingUpdate {
                pendingUpdate = false
                do {
                    let changed = try await CalendarAgentStore().apply(.update)
                    calendarError = nil
                    // Even if the trigger times were unchanged, an edit
                    // may have made a new set due.
                    if !changed && FileManager.default.fileExists(atPath: CalendarAgent.file.path) { kickstartTick() }
                } catch CalendarAgentError.busy {
                    calendarError = "Schedule update pending until the current job finishes."
                    pendingUpdate = true
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                } catch {
                    calendarError = error.localizedDescription
                }
            }
        }
    }

    /// Opens System Settings → General → Login Items & Extensions. The only
    /// possible remedy for `.requiresApproval`: there is no programmatic
    /// approval API.
    ///
    /// The symbol is `openSystemSettingsLoginItems()` — the SDK header
    /// declares `+ (void)openSystemSettingsLoginItems` with no
    /// `NS_SWIFT_NAME` override (checked against
    /// `MacOSX.sdk/…/ServiceManagement.framework/Headers/SMAppService.h`).
    /// `docs/keychain-and-fda.md` §3 wrote it as
    /// `openSystemSettingsLoginItemsSettings()`, which does not exist.
    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - kickstart

    /// Asks launchd to run the agent's `tick` immediately, instead of
    /// waiting for the next calendar slot. Called after any config save
    /// that changes schedules.
    ///
    /// Going through `launchctl` rather than spawning the helper directly
    /// is deliberate: the tick then runs in the **launchd context**, which
    /// is what the helper's TCC attribution and `state/fda-check.json`
    /// `context: "launchd"` result describe.
    ///
    /// - Parameter restart: passes `-k`, which kills a running instance
    ///   first. This is **only** for the FDA re-check flow
    ///   (`docs/keychain-and-fda.md` §2, "triggers a real launchd-context
    ///   probe via `launchctl kickstart -k`"). The default `false` must
    ///   never be changed: a plain `kickstart` against a busy service is a
    ///   no-op, so a scheduled backup in flight is left alone, whereas `-k`
    ///   would kill it mid-run.
    public func kickstartTick(restart: Bool = false) {
        let argv = LaunchctlCommand.kickstartArgv(uid: getuid(), restart: restart)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: LaunchctlCommand.executablePath)
        process.arguments = argv
        // launchctl's output is diagnostic only; discard it rather than
        // hold pipes open across a fire-and-forget spawn.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            // `Process.run()` is a `posix_spawn`, not a wait — nothing here
            // blocks the main actor, and we deliberately do NOT
            // `waitUntilExit()`: `kickstart` returns as soon as launchd has
            // accepted the request, but we don't need even that.
            // Outside any DefaultProcessRunner policy window (#156).
            try SpawnSerialization.run { try process.run() }
            lastKickstartError = nil
        } catch {
            lastKickstartError = "launchctl kickstart failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Diagnostics

    /// One user-facing sentence per `SMAppService.Status`. All four
    /// documented cases are handled explicitly (plus `@unknown default`,
    /// since `SMAppService.Status` is a non-frozen ObjC enum).
    nonisolated static func diagnostic(for status: SMAppService.Status, bundlePath: String) -> String? {
        switch status {
        case .enabled:
            return nil
        case .requiresApproval:
            return "Restic Station is registered but switched off. Turn it on in "
                + "System Settings → General → Login Items & Extensions, or scheduled "
                + "backups will not run."
        case .notRegistered:
            return "Background backups are not set up yet. Registering the background "
                + "agent lets Restic Station back up on schedule even while it is closed."
        case .notFound:
            if embeddedAgentExists(in: bundlePath) {
                return "Background backups are not set up yet. Registering the background "
                    + "agent lets Restic Station back up on schedule even while it is closed."
            }
            var message = "macOS could not find the background agent "
                + "(\(plistName)) inside this copy of Restic Station."
            if isDerivedDataPath(bundlePath) {
                message += " This build is running from Xcode's DerivedData: "
                    + "registrations made from a build directory break on every rebuild "
                    + "and confuse Full Disk Access attribution. Copy Restic Station.app "
                    + "to /Applications and launch it from there."
            } else {
                message += " Try reinstalling the app; if it was moved after being "
                    + "registered, re-register it from its new location."
            }
            return message
        @unknown default:
            return "Restic Station could not determine whether the background agent is "
                + "registered (unrecognized status \(status.rawValue))."
        }
    }

    /// A dev-build bundle path check. Substring, not prefix: DerivedData
    /// lives under `~/Library/Developer/Xcode/DerivedData/…` by default but
    /// is freely relocatable via build settings, and `swift build` output
    /// paths differ again — the marker component is what's reliable.
    nonisolated static func isDerivedDataPath(_ path: String) -> Bool {
        path.contains("DerivedData")
    }

    nonisolated static func embeddedAgentExists(in bundlePath: String) -> Bool {
        FileManager.default.fileExists(atPath: URL(fileURLWithPath: bundlePath, isDirectory: true)
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(plistName, isDirectory: false)
            .path)
    }
}

// MARK: - LaunchdError

/// Registration failures, with the status-specific hint already folded into
/// `localizedDescription` so any alert/`Text` can show it as-is.
public enum LaunchdError: LocalizedError {
    case registrationFailed(message: String, hint: String?)
    case unregistrationFailed(message: String, hint: String?)

    public var errorDescription: String? {
        switch self {
        case .registrationFailed(let message, let hint):
            return Self.combine("Could not register the background agent: \(message)", hint)
        case .unregistrationFailed(let message, let hint):
            return Self.combine("Could not remove the background agent: \(message)", hint)
        }
    }

    private static func combine(_ message: String, _ hint: String?) -> String {
        guard let hint, !hint.isEmpty else { return message }
        return message + "\n\n" + hint
    }
}
