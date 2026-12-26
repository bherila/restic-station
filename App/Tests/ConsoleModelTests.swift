import Foundation
import ResticStationCore
import Testing
@testable import Restic_Station

/// Settings → Web console, without a console, keychain or launchd.
@Suite("Web console pane")
@MainActor
struct ConsoleModelTests {
    private struct Failed: LocalizedError { var errorDescription: String? { "It failed." } }

    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _connection: ConsoleConnection?
        var events: [String] { lock.withLock { _events } }
        var connection: ConsoleConnection? {
            get { lock.withLock { _connection } }
            set { lock.withLock { _connection = newValue } }
        }
        func note(_ event: String) { lock.withLock { _events.append(event) } }
    }

    private nonisolated static let owner = ConsoleConnection.Owner(name: "Alex Rivera", email: "alex@example.com")
    private nonisolated static let checkedIn = Date(timeIntervalSince1970: 1_772_362_800)
    private nonisolated static let connection = ConsoleConnection(
        address: "https://console.example.com", owner: owner, secretId: UUID(), computer: nil,
        connectedAt: Date(timeIntervalSince1970: 1_772_359_200)
    )

    private func actions(_ world: World, hourlyProblem: String? = nil, told: ConsoleService.ConsoleTold = .yes) -> ConsoleModel.Actions {
        ConsoleModel.Actions(
            load: { world.connection },
            connect: { address, show, agree in
                world.note("connect \(address)")
                await show(.init(code: "ABCD-EFGH", enterAt: address + "/computers/add"))
                try await Task.sleep(for: .milliseconds(20))
                guard await agree(Self.owner) else { return nil }
                world.connection = Self.connection
                return .init(connection: Self.connection, hourlyProblem: hourlyProblem)
            },
            disconnect: {
                world.note("disconnect")
                world.connection = nil
                return .init(told: told, hourlyProblem: hourlyProblem)
            },
            checkIn: { world.note("check-in"); world.connection?.lastSuccess = Date(); return true },
            inspect: { hourlyProblem },
            repair: { _ in world.note("repair"); return hourlyProblem }
        )
    }

    private func wait(_ model: ConsoleModel, for condition: (ConsoleModel.Step) -> Bool) async throws {
        for _ in 0..<500 where !condition(model.step) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(condition(model.step), "still \(model.step)")
    }

    @Test("connects only after a yes, and checks in then")
    func connects() async throws {
        let world = World(), model = ConsoleModel()
        let work = model.connect(to: "https://console.example.com", actions(world))
        #expect(model.step == .starting)
        try await wait(model) { $0 == .waiting(code: "ABCD-EFGH", enterAt: "https://console.example.com/computers/add") }
        try await wait(model) { $0 == .asking(Self.owner) }
        #expect(!model.isConnected && world.connection == nil && world.events.count == 1)

        model.reply(true)
        await work?.value
        #expect(model.isConnected && model.connection?.owner == Self.owner)
        #expect(model.step == .idle && model.problem == nil && model.notice == nil)
        // The first check-in goes on behind the page, which then shows it.
        for _ in 0..<500 where model.connection?.lastSuccess == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.reporting)
        #expect(world.events == ["connect https://console.example.com", "check-in"])
    }

    @Test("a no connects nothing", arguments: [true, false])
    func no(_ byCancel: Bool) async throws {
        let world = World(), model = ConsoleModel()
        let work = model.connect(to: "a", actions(world))
        try await wait(model) { $0 == .asking(Self.owner) }
        if byCancel { model.cancel() } else { model.reply(false) }
        await work?.value
        #expect(!model.isConnected && model.step == .idle && model.problem == nil)
        #expect(world.events == ["connect a"])
    }

    @Test("Cancel while waiting for the code ends it without an error")
    func cancelWhileWaiting() async throws {
        let world = World(), model = ConsoleModel()
        let work = model.connect(to: "a", actions(world))
        try await wait(model) { if case .waiting = $0 { true } else { false } }
        model.cancel()
        // At once, though telling the console can take a while.
        #expect(model.step == .connecting)
        model.cancel()
        await work?.value
        #expect(!model.isConnected && model.step == .idle && model.problem == nil)
    }

    @Test("a check-in that broke off shows after two minutes, though nothing else changed")
    func brokenOffCheckIn() {
        let world = World(), model = ConsoleModel()
        var started = Self.connection
        started.problem = .unfinished
        started.lastAttempt = Self.checkedIn
        world.connection = started
        model.reload(actions(world), now: Self.checkedIn + 5)
        #expect(model.isConnected && model.checkInProblem == nil)
        model.reload(actions(world), now: Self.checkedIn + 125)
        #expect(model.checkInProblem == .unfinished)
        started.problem = nil
        world.connection = started
        model.reload(actions(world), now: Self.checkedIn + 130)
        #expect(model.checkInProblem == nil)
    }

    @Test("the reason stays when an action that fails has changed the connection itself")
    func reasonSurvivesItsOwnChange() async {
        let world = World(), model = ConsoleModel()
        var ended = Self.connection
        ended.ended = true
        world.connection = ended
        var failing = actions(world)
        failing.connect = { _, _, _ in
            await MainActor.run { world.connection = nil }
            throw Failed()
        }
        model.reload(failing)
        await model.connect(to: "https://console.example.com", failing)?.value
        #expect(model.connection == nil && model.step == .idle)
        model.reload(failing)
        #expect(model.problem == "It failed.")
    }

    @Test("a message goes when the connection it was about does", arguments: [true, false])
    func messagesDoNotOutliveTheirConnection(_ endedThere: Bool) async throws {
        let world = World(), model = ConsoleModel()
        world.connection = Self.connection
        var failing = actions(world)
        failing.disconnect = { throw Failed() }
        model.reload(failing)
        await model.logOut(failing)?.value
        var later = Self.connection
        later.lastSuccess = Self.checkedIn
        world.connection = later
        model.reload(failing)
        #expect(model.problem == "It failed.")
        later.ended = true
        world.connection = endedThere ? later : nil
        model.reload(failing)
        #expect(model.problem == nil)
    }

    @Test("a failure is shown, and the next try clears it")
    func failure() async throws {
        let world = World(), model = ConsoleModel()
        var failing = actions(world)
        failing.connect = { _, _, _ in throw Failed() }
        await model.connect(to: "a", failing)?.value
        #expect(model.problem == "It failed." && model.step == .idle)
        model.reload(actions(world))
        #expect(model.problem == "It failed.")
        model.connect(to: "a", actions(world))
        #expect(model.problem == nil)
        model.cancel()
    }

    @Test("a Mac without the hourly check-in is still connected, and says so")
    func hourlyCheckInFails() async throws {
        let world = World(), model = ConsoleModel()
        let work = model.connect(to: "a", actions(world, hourlyProblem: "It failed."))
        try await wait(model) { $0 == .asking(Self.owner) }
        model.reply(true)
        await work?.value
        #expect(model.isConnected && model.problem == nil)
        #expect(model.hourlyProblem == "It failed.")
        for _ in 0..<500 where model.connection?.lastSuccess == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.connection?.lastSuccess != nil && !model.reporting)
        let reopened = ConsoleModel()
        let failed = actions(world, hourlyProblem: "Disabled")
        reopened.reload(failed)
        await reopened.inspect(failed)
        #expect(!reopened.reporting && reopened.hourlyProblem == "Disabled")
        await reopened.retry(actions(world))?.value
        #expect(reopened.reporting && reopened.hourlyProblem == nil)
        #expect(world.events.suffix(2) == ["repair", "check-in"])
    }

    @Test("a first check-in that never started leaves a warning and can be retried")
    func failedLaunch() async throws {
        let world = World(), model = ConsoleModel()
        var failed = actions(world)
        failed.checkIn = { false }
        let work = model.connect(to: "a", failed)
        try await wait(model) { $0 == .asking(Self.owner) }
        model.reply(true)
        await work?.value
        for _ in 0..<500 where !model.helperFailed { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!model.reporting && model.helperFailed)
        let retry = model.retry(actions(world))
        #expect(model.retry(actions(world)) == nil)
        await retry?.value
        #expect(model.reporting && !model.helperFailed)
    }

    @Test("an inspection from before a repair cannot put back a warning")
    func inspectionDuringRepair() async {
        let world = World(), model = ConsoleModel()
        world.connection = Self.connection
        let (began, begin) = AsyncStream.makeStream(of: Void.self)
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        var stale = actions(world)
        stale.inspect = {
            begin.finish()
            for await _ in finished {}
            return "Before repair"
        }
        model.reload(stale)
        let checking = Task { await model.inspect(stale) }
        for await _ in began {}
        await model.retry(actions(world))?.value
        finish.finish()
        await checking.value
        #expect(model.reporting && model.hourlyProblem == nil)
    }

    @Test("a stale, missing or failed check-in is never healthy")
    func failedContact() async {
        let world = World(), model = ConsoleModel()
        var actions = actions(world)
        world.connection = Self.connection
        model.reload(actions, now: Self.checkedIn)
        #expect(!model.reporting)
        world.connection?.lastSuccess = Self.checkedIn
        model.reload(actions, now: Self.checkedIn + 7199)
        #expect(model.reporting && !model.overdue)
        model.reload(actions, now: Self.checkedIn + 7200)
        #expect(!model.reporting && model.overdue)
        world.connection?.lastSuccess = Date()
        actions.checkIn = { false }
        await model.retry(actions)?.value
        #expect(!model.reporting && model.helperFailed)
        await model.retry(self.actions(world))?.value
        #expect(model.reporting && !model.helperFailed)
    }

    @Test("logging out removes the connection, and says what went wrong")
    func logOut() async throws {
        for (told, hourly, words) in [
            (ConsoleService.ConsoleTold.yes, nil, []),
            (.couldNot, "It failed.", ["Disconnect this Mac there too", "couldn’t be removed. It failed."]),
            // Disconnecting there would end the other computer's connection.
            (.leftAlone, nil, ["leave it on the console"]),
        ] as [(ConsoleService.ConsoleTold, String?, [String])] {
            let world = World(), model = ConsoleModel()
            world.connection = Self.connection
            let actions = actions(world, hourlyProblem: hourly, told: told)
            model.reload(actions)
            #expect(model.isConnected)
            await model.logOut(actions)?.value
            model.reload(actions)
            #expect(!model.isConnected && model.step == .idle)
            #expect(world.events == ["disconnect"])
            #expect((model.notice == nil) == words.isEmpty)
            #expect(words.allSatisfy { model.notice?.contains($0) == true })
            #expect(told == .couldNot || model.notice?.contains("Disconnect") != true)
        }
    }

    @Test("a failed logout keeps the connection on the screen")
    func logOutFails() async throws {
        let world = World(), model = ConsoleModel()
        world.connection = Self.connection
        var actions = actions(world)
        actions.disconnect = { throw Failed() }
        model.reload(actions)
        await model.logOut(actions)?.value
        #expect(model.isConnected && model.problem == "It failed.")
        #expect(world.events.isEmpty)
    }

    @Test("follows what other processes change, but not while connecting")
    func reload() async throws {
        let world = World(), model = ConsoleModel()
        let actions = actions(world)
        model.reload(actions)
        #expect(model.connection == nil)
        var changed = Self.connection
        changed.problem = .unreachable
        world.connection = changed
        model.reload(actions)
        #expect(model.connection == changed)

        var unreadable = actions
        unreadable.load = { throw Failed() }
        model.reload(unreadable)
        #expect(model.connection == nil && model.problem == "It failed.")
        model.reload(actions)
        #expect(model.connection == changed && model.problem == nil)
    }

    @Test("a second click does nothing")
    func oneAtATime() async throws {
        let world = World(), model = ConsoleModel()
        let work = model.connect(to: "a", actions(world))
        #expect(model.connect(to: "b", actions(world)) == nil)
        #expect(model.logOut(actions(world)) == nil)
        model.cancel()
        await work?.value
        #expect(world.events == ["connect a"] || world.events.isEmpty)
    }
}
