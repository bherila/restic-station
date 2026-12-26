import Foundation
import ServiceManagement
import Testing
@testable import Restic_Station

@Suite("Launchd registration presentation")
struct LaunchdManagerTests {
    @Test("a present embedded agent is not diagnosed as a broken installation")
    func presentAgentBeforeRegistration() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("launchd-present-\(UUID().uuidString).app", isDirectory: true)
        let agents = bundle.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data().write(to: agents.appendingPathComponent(LaunchdManager.plistName))

        #expect(LaunchdManager.embeddedAgentExists(in: bundle.path))
        let message = LaunchdManager.diagnostic(for: .notFound, bundlePath: bundle.path)
        #expect(message?.contains("not set up yet") == true)
        #expect(message?.contains("could not find") == false)
    }

    @Test("a genuinely absent embedded agent retains reinstall guidance")
    func missingAgent() {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("launchd-missing-\(UUID().uuidString).app", isDirectory: true)

        #expect(!LaunchdManager.embeddedAgentExists(in: bundle.path))
        let message = LaunchdManager.diagnostic(for: .notFound, bundlePath: bundle.path)
        #expect(message?.contains("could not find") == true)
        #expect(message?.contains("reinstalling") == true)
    }
}

@Suite("Schedule checks")
struct ScheduleCheckTests {
    @Test("Only a successful query establishes launchd presence")
    func loadState() {
        typealias State = LaunchdManager.LoadState
        #expect(State(exitCode: 0) == .loaded)
        let failed = State(exitCode: 0, output: Data("  job state = spawn failed\n".utf8))
        #expect(failed == .launchFailed)
        #expect(failed.needsAttention)
        #expect(State(exitCode: 0, output: Data("state = not running\njob state = exited".utf8)) == .loaded)
        #expect(State(exitCode: 113) == .missing)
        #expect(State(exitCode: 1) == .unknown)
        #expect(State(exitCode: nil) == .unknown)
        #expect(State.missing.needsAttention)
        #expect(State.unknown.needsAttention)
        #expect(!State.loaded.needsAttention)
        #expect(!State.unchecked.needsAttention)
    }

    @Test("A past slot warns after two ticks, without overriding busy or the first-backup policy")
    func overdue() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func late(_ due: Date, first: Bool = false, busy: Bool = false) -> Bool {
            AppModel.scheduleOverdue(nextDue: due, firstBackupOverdue: first, busy: busy, now: now)
        }
        #expect(!late(now.addingTimeInterval(1)))
        #expect(!late(now.addingTimeInterval(-239)))
        #expect(late(now.addingTimeInterval(-240)))
        #expect(!late(now.addingTimeInterval(-86400), busy: true))
        #expect(!late(.distantPast))
        #expect(late(.distantPast, first: true))
        #expect(!late(.distantPast, first: true, busy: true))
    }
}

@Suite struct AgentSetupTests {
    @Test func registrationAloneDoesNotCompleteSetup() {
        #expect(AgentSetup(enabled: false, calendar: false, state: .unchecked) == .install)
        #expect(AgentSetup(enabled: true, calendar: false, state: .loaded) == .migrate)
        #expect(AgentSetup(enabled: true, calendar: true, state: .unchecked) == .checking)
        for state in [LaunchdManager.LoadState.missing, .launchFailed, .outdated, .unknown] {
            #expect(AgentSetup(enabled: true, calendar: true, state: state) == .repair)
        }
        #expect(AgentSetup(enabled: true, calendar: true, state: .loaded) == .ready)
        #expect(LaunchdManager.LoadState.legacyConflict.needsAttention)
        #expect(AgentSetup(enabled: true, calendar: true, state: .legacyConflict) == .recover)
    }
}
