import Foundation
import ResticStationCore
import Testing
@testable import Restic_Station

/// Deciding about changes from the web console, without a console or restic.
@Suite("Changes from the web console")
@MainActor
struct RemoteChangesModelTests {
    typealias Model = RemoteChangesModel
    private struct Failed: LocalizedError { var errorDescription: String? { "It failed." } }

    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _waiting: [Model.Question] = []
        var events: [String] { lock.withLock { _events } }
        var waiting: [Model.Question] {
            get { lock.withLock { _waiting } }
            set { lock.withLock { _waiting = newValue } }
        }
        func note(_ event: String) { lock.withLock { _events.append(event) } }
    }

    private nonisolated static let some = Model.Deletions.known([.init(label: "Office", removed: 6, all: 12, oldest: Date(timeIntervalSince1970: 0))])

    private func actions(_ world: World) -> Model.Actions {
        Model.Actions(
            allow: { allowed, _ in world.note("allow \(allowed)") }, waiting: { world.waiting }, log: { [] },
            finish: { world.note("finish") }
        )
    }

    private func question(
        _ id: Int, _ world: World, count: (@Sendable () async -> Model.Deletions)? = nil,
        result: ConsoleService.Decision = .applied
    ) -> Model.Question {
        Model.Question(
            id: id, askedBy: "Alex Rivera", askedAt: nil, setName: "Documents", changes: ["x"], warnings: [], count: count,
            decide: { yes in
                world.note("\(id) \(yes)")
                return yes ? result : .refused(.saidNo)
            }
        )
    }

    @Test("a yes needs numbers from every destination", arguments: [some, .unknown("Office is away."), .known([])])
    func numbersFirst(_ counted: Model.Deletions) async {
        let world = World(), model = Model(), gate = Gate()
        world.waiting = [question(1, world, count: { await gate.wait(); return counted })]
        let opened = model.open(actions(world))
        #expect(!model.canAllow)
        for _ in 0..<500 where model.question == nil { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(model.deletions == .counting)
        #expect(!model.canAllow && model.decide(true, actions(world)) == nil)
        await gate.open()
        await opened.value
        #expect(model.deletions == counted)
        if case .unknown = counted {
            #expect(!model.canAllow && model.decide(true, actions(world)) == nil)
            #expect(world.events == [])
            await model.decide(false, actions(world))?.value // a no is always possible
            #expect(world.events == ["1 false"])
        } else {
            #expect(model.canAllow)
            await model.decide(true, actions(world))?.value
            #expect(world.events == ["1 true"])
        }
    }

    @Test("the button says how many")
    func title() async {
        let world = World(), model = Model()
        #expect(model.allowTitle == "Allow")
        let one = Model.Removal(label: "Office", removed: 6, all: 12, oldest: nil)
        for (removals, title) in [([one], "Allow and Delete 6"), ([one, one], "Allow and Delete"),
                                  ([.init(label: "x", removed: 0, all: 3, oldest: nil)], "Allow")] {
            world.waiting = [question(1, world, count: { .known(removals) })]
            await model.open(actions(world)).value
            #expect(model.allowTitle == title)
        }
    }

    @Test("later decides nothing, and the next one follows")
    func later() async {
        let world = World(), model = Model()
        world.waiting = [question(1, world), question(2, world)]
        await model.open(actions(world)).value
        #expect(model.question?.id == 1 && model.canAllow)
        await model.later()?.value
        #expect(model.question?.id == 2 && model.end == nil)
        await model.later()?.value
        #expect(model.question == nil && model.end == .seen)
        await model.close(actions(world)).value
        #expect(world.events == ["finish"]) // looking may have applied another one
    }

    @Test("closing while it still looks tells the console afterwards")
    func closedWhileLooking() async {
        let world = World(), model = Model(), gate = Gate()
        var slow = actions(world)
        slow.waiting = { await gate.wait(); return [] }
        let opened = model.open(slow)
        await model.close(slow).value
        #expect(world.events == [])
        await gate.open()
        await opened.value
        #expect(world.events == ["finish"] && model.end == nil)
    }

    @Test("the console is told once, after the last decision")
    func finishes() async {
        let world = World(), model = Model()
        world.waiting = [question(1, world), question(2, world)]
        await model.open(actions(world)).value
        await model.decide(true, actions(world))?.value
        await model.decide(false, actions(world))?.value
        #expect(model.end == .seen && model.message == nil)
        #expect(world.events == ["1 true", "2 false"])
        await model.close(actions(world)).value
        await model.close(actions(world)).value
        #expect(world.events == ["1 true", "2 false", "finish"])
    }

    /// A yes counts only for the settings that were shown, and the first yes
    /// changed them.
    @Test("after a yes, the others are asked about the new settings")
    func askedAgain() async {
        let world = World(), model = Model()
        let stale = [1, 2, 3].map { question($0, world, result: .changedMeanwhile) }
        world.waiting = [question(1, world)] + stale[1...]
        await model.open(actions(world)).value
        world.waiting = [question(1, world), question(2, world), question(3, world)]
        await model.decide(true, actions(world))?.value
        #expect(model.question?.id == 2 && model.message == nil)
        await model.later()?.value
        #expect(model.question?.id == 3)
        await model.decide(true, actions(world))?.value
        #expect(model.question == nil && model.end == .seen && model.message == nil) // 2 was put off
        #expect(world.events == ["1 true", "3 true"])
    }

    @Test("what was taken back or changed meanwhile is said, and looked up again", arguments: [
        ConsoleService.Decision.gone, .changedMeanwhile, .decidedAlready,
    ])
    func meanwhile(_ result: ConsoleService.Decision) async {
        let world = World(), model = Model()
        world.waiting = [question(1, world, result: result)]
        await model.open(actions(world)).value
        world.waiting = [question(2, world)]
        await model.decide(true, actions(world))?.value
        #expect(model.message?.hasPrefix("Nothing was changed") == true)
        #expect(model.question?.id == 2)
    }

    /// `.seen` would close the sheet before anyone could read it.
    @Test("that nothing was changed stays on the screen", arguments: [
        ConsoleService.Decision.gone, .changedMeanwhile, .decidedAlready,
    ], [false, true])
    func saidWithNothingLeft(_ result: ConsoleService.Decision, _ afterAnother: Bool) async {
        let world = World(), model = Model()
        world.waiting = [question(1, world, result: result)]
        if afterAnother { world.waiting.insert(question(2, world), at: 0) }
        await model.open(actions(world)).value
        if afterAnother { await model.later()?.value }
        world.waiting = []
        await model.decide(true, actions(world))?.value
        #expect(model.message?.hasPrefix("Nothing was changed") == true && model.end == .nothing)
    }

    @Test("a change that was made is said, also when the rest can't be found out")
    func awayAfterwards() async {
        let world = World(), model = Model()
        world.waiting = [question(1, world)]
        await model.open(actions(world)).value
        var away = actions(world)
        away.waiting = { throw ConfigStoreError.changedOnDisk }
        await model.decide(true, away)?.value
        #expect(model.message?.hasPrefix("The change was made.") == true && model.message?.contains("reload the latest settings") == true)
        #expect(model.end == .nothing)
    }

    @Test("closing while it decides tells the console afterwards")
    func closedWhileDeciding() async {
        let world = World(), model = Model(), gate = Gate()
        world.waiting = [Model.Question(
            id: 1, askedBy: "Alex", askedAt: nil, setName: "x", changes: [], warnings: [], count: nil,
            decide: { _ in await gate.wait(); world.note("decided"); return .applied }
        )]
        await model.open(actions(world)).value
        model.decide(true, actions(world))
        #expect(!model.canAllow && model.decide(false, actions(world)) == nil && model.later() == nil)
        let closed = model.close(actions(world))
        // Time for a check-in that shouldn't start yet.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(world.events == [])
        await gate.open()
        await closed.value
        #expect(world.events == ["decided", "finish"]) // a check-in before could get in its way
        #expect(model.question == nil && model.end == nil)
    }

    @Test("two quick clicks on Decide Later skip nothing")
    func laterTwice() async {
        let world = World(), model = Model()
        world.waiting = [question(1, world), question(2, world)]
        await model.open(actions(world)).value
        let clicks = [model.later(), model.later()]
        for click in clicks { await click?.value }
        #expect(model.question?.id == 2)
    }

    @Test("the switch and the log say what went wrong, and stop saying it")
    func settings() async throws {
        let world = World(), model = Model()
        let connection = ConsoleConnection(
            address: "https://console.example.com", owner: .init(name: "Alex Rivera", email: "alex@example.com"),
            secretId: UUID(), computer: "x", connectedAt: Date()
        )
        var bad = actions(world)
        bad.allow = { _, _ in throw Failed() }
        bad.log = { throw Failed() }
        #expect(model.allow(true, over: connection, bad) == nil && model.problem == "It failed.")
        model.readLog(bad)
        #expect(model.logProblem == "It failed." && world.events == [])
        await model.allow(true, over: connection, actions(world))?.value
        model.readLog(actions(world))
        #expect(model.problem == nil && model.logProblem == nil && world.events == ["allow true", "finish"])
    }

    @Test("it asks again about a change whose settings moved on")
    func movedOn() async {
        let world = World(), model = Model()
        world.waiting = [question(1, world, result: .changedMeanwhile)]
        await model.open(actions(world)).value
        world.waiting = [question(1, world)]
        await model.decide(true, actions(world))?.value
        #expect(model.question?.id == 1)
        await model.decide(true, actions(world))?.value
        #expect(model.end == .seen && model.message == nil)
        #expect(world.events == ["1 true", "1 true"])
    }

    @Test("nothing waiting, or a console that is away, is said")
    func nothing() async {
        let world = World(), model = Model()
        await model.open(actions(world)).value
        #expect(model.end == .nothing && model.message == nil)
        await model.close(actions(world)).value
        #expect(world.events == ["finish"])
        var away = actions(world)
        away.waiting = { throw Failed() }
        await model.open(away).value
        #expect(model.end == .nothing && model.message == "It failed.")
        await model.close(away).value
        #expect(world.events == ["finish", "finish"]) // it may have failed after it applied one
    }

    @Test("numbers that arrive after closing belong to nothing")
    func closedMeanwhile() async {
        let world = World(), model = Model(), gate = Gate()
        world.waiting = [question(1, world, count: { await gate.wait(); return Self.some })]
        let opened = model.open(actions(world))
        for _ in 0..<500 where model.question == nil { try? await Task.sleep(for: .milliseconds(2)) }
        await model.close(actions(world)).value
        world.waiting = [question(2, world, count: { .unknown("away") })]
        await model.open(actions(world)).value
        await gate.open()
        await opened.value
        #expect(model.question?.id == 2 && model.deletions == .unknown("away") && !model.canAllow)
    }

    @Test("a decision that fails can be tried again")
    func failure() async {
        let world = World(), model = Model()
        world.waiting = [Model.Question(
            id: 1, askedBy: "Alex", askedAt: nil, setName: "x", changes: [], warnings: [], count: nil, decide: { _ in throw Failed() }
        )]
        await model.open(actions(world)).value
        await model.decide(true, actions(world))?.value
        #expect(model.message == "It failed." && model.question?.id == 1 && model.canAllow)
    }
}

private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
