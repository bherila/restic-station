import Foundation
import Testing
@testable import ResticStationCore

/// #238: after a purge, a plain `copy` adds every purged snapshot to the
/// mirror again, and `forget --keep-last N` then drops snapshots the primary
/// keeps.
@Suite("Mirror copy: no duplicates after a purge (#238)")
struct MirrorCopySelectionTests {
    private typealias T = BackupEngineTests

    private static func hash(_ number: Int) -> String {
        let hex = String(number, radix: 16)
        return String(repeating: "0", count: 64 - hex.count) + hex
    }

    /// `content` picks the tree, so equal numbers mean equal content.
    private struct Listed {
        let id: Int
        let content: Int
        var original: Int?
        var host = "one"

        var json: String {
            let origin = original.map { #","original":"\#(hash($0))""# } ?? ""
            return #"{"time":"2026-07-12T02:30:0\#(content).000000001Z","tree":"\#(hash(content))","#
                + #""paths":["/data"],"hostname":"\#(host)","username":"u","id":"\#(hash(id))"\#(origin)}"#
        }
    }

    private static func json(_ snapshots: [Listed]) -> String {
        "[" + snapshots.map(\.json).joined(separator: ",") + "]"
    }

    private enum Selected: Equatable {
        case asRequested, nothingToName, noneFromHost
        case only([String], held: Int)
    }

    private static func select(
        _ primary: [Listed], _ mirror: [Listed], requested: [Int] = [], host: String? = nil
    ) throws -> Selected {
        func records(_ snapshots: [Listed]) throws -> [SnapshotRecord] {
            try JSONDecoder().decode([SnapshotRecord].self, from: Data(json(snapshots).utf8))
        }
        let selection = MirrorCopySelection(
            requested: requested.map(hash), host: host, primary: try records(primary), mirror: try records(mirror)
        )
        switch selection {
        case .asRequested: return .asRequested
        case .nothingToName: return .nothingToName
        case .noneFromHost: return .noneFromHost
        case .only(let ids, let held): return .only(ids, held: held)
        }
    }

    /// Ids 21 and 22 replaced 1 and 2 on the primary, 41 and 42 replaced
    /// their copies 31 and 32 on the mirror.
    private static let purgedPrimary = [Listed(id: 21, content: 1, original: 1), Listed(id: 22, content: 2, original: 2)]
    private static let purgedMirror = [Listed(id: 41, content: 1, original: 31), Listed(id: 42, content: 2, original: 32)]
    private static let new = Listed(id: 23, content: 3)

    // MARK: - The rule

    @Test("a mirror that was only ever copied to gets the plain copy")
    func plainCopy() throws {
        let primary = [Listed(id: 1, content: 1), Listed(id: 2, content: 2, original: 9)]
        #expect(try Self.select(primary, []) == .asRequested)
        #expect(try Self.select(primary, [Listed(id: 11, content: 1, original: 1)]) == .asRequested)
        // A copy keeps the source's own `original`, and a mirror whose files
        // were copied has the source's id itself.
        #expect(try Self.select(primary, [Listed(id: 12, content: 2, original: 9)]) == .asRequested)
        #expect(try Self.select(primary, [Listed(id: 1, content: 1)]) == .asRequested)
        #expect(try Self.select([], Self.purgedMirror) == .asRequested)
    }

    @Test("after separate purges only what the mirror lacks is named")
    func namesOnlyMissing() throws {
        #expect(try Self.select(Self.purgedPrimary + [Self.new], Self.purgedMirror) == .only([Self.hash(23)], held: 2))
    }

    @Test("a snapshot of the same origin but other content is still copied")
    func unpurgedMirrorCopyIsMissing() throws {
        // The mirror's 31 is the unpurged copy of 1: same origin as 21.
        let mirror = [Listed(id: 31, content: 7, original: 1), Listed(id: 42, content: 2, original: 32)]
        #expect(try Self.select(Self.purgedPrimary, mirror) == .only([Self.hash(21)], held: 1))
    }

    @Test("the matching origin has to be on the snapshot with the same content")
    func originOfAnotherSnapshot() throws {
        // 31 has the origin and 41 the content: `copy` would add 21 again.
        let mirror = [Listed(id: 31, content: 7, original: 1), Listed(id: 41, content: 1, original: 31)]
        #expect(
            try Self.select([Self.purgedPrimary[0], Self.new], mirror) == .only([Self.hash(23)], held: 1)
        )
    }

    @Test("with nothing missing, copy is given one snapshot it will skip")
    func namesOneRecognised() throws {
        let mirror = Self.purgedMirror + [Listed(id: 43, content: 3, original: 23)]
        #expect(try Self.select(Self.purgedPrimary + [Self.new], mirror) == .only([Self.hash(23)], held: 3))
        #expect(try Self.select(Self.purgedPrimary, Self.purgedMirror) == .nothingToName)
    }

    @Test("duplicates an earlier copy already made are not a reason to name anything")
    func existingDuplicates() throws {
        let mirror = Self.purgedMirror + [Listed(id: 51, content: 1, original: 1), Listed(id: 52, content: 2, original: 2)]
        #expect(try Self.select(Self.purgedPrimary + [Self.new], mirror) == .asRequested)
    }

    @Test("a bounded copy never grows, and keeps an id the listing no longer has")
    func bounded() throws {
        let primary = Self.purgedPrimary + [Self.new, Listed(id: 24, content: 4)]
        #expect(
            try Self.select(primary, Self.purgedMirror, requested: [21, 22, 23]) == .only([Self.hash(23)], held: 2)
        )
        #expect(
            try Self.select(primary, Self.purgedMirror, requested: [21, 99]) == .only([Self.hash(99)], held: 1)
        )
        #expect(try Self.select(primary, Self.purgedMirror, requested: [23]) == .asRequested)
    }

    @Test("RESTIC_HOST still limits what is copied once ids are named")
    func hostFilter() throws {
        let other = Listed(id: 25, content: 5, host: "two")
        let primary = Self.purgedPrimary + [Self.new, other]
        #expect(try Self.select(primary, Self.purgedMirror, host: "one") == .only([Self.hash(23)], held: 2))
        #expect(try Self.select(primary, Self.purgedMirror) == .only([Self.hash(23), Self.hash(25)], held: 2))
        #expect(try Self.select(primary, Self.purgedMirror, host: "two") == .asRequested)
    }

    @Test("RESTIC_HOST limits requested ids too, because the copy then runs without it (#242)")
    func hostFilterOnRequestedIDs() throws {
        let other = Listed(id: 25, content: 5, host: "two")
        let primary = Self.purgedPrimary + [Self.new, other]
        // Nothing to duplicate, yet not everything requested may go.
        #expect(try Self.select(primary, [], requested: [23, 25], host: "one") == .only([Self.hash(23)], held: 0))
        #expect(try Self.select(primary, [], requested: [23, 25]) == .asRequested)
        #expect(try Self.select(primary, [], requested: [23], host: "one") == .asRequested)
        #expect(
            try Self.select(primary, Self.purgedMirror, requested: [21, 23, 25], host: "one")
                == .only([Self.hash(23)], held: 1)
        )
        // An id the listing no longer has is still named.
        #expect(try Self.select(primary, [], requested: [25, 99], host: "one") == .only([Self.hash(99)], held: 0))
        // The mirror has all it may take: one that restic will skip.
        let copied = [Listed(id: 43, content: 3, original: 23)]
        #expect(try Self.select(primary, copied, requested: [23, 25], host: "one") == .only([Self.hash(23)], held: 1))
        // Never a copy without ids, which would take everything.
        #expect(try Self.select(primary, [], requested: [23, 25], host: "nobody") == .noneFromHost)
        #expect(try Self.select(primary, Self.purgedMirror, requested: [21, 25], host: "one") == .nothingToName)
    }

    // MARK: - In a backup run

    private static func listing(
        _ text: String, exitCode: Int32 = 0, outputComplete: Bool = true
    ) -> FakeProcessRunner.Expectation {
        .init(argvPrefix: [], stdoutLines: [text], exitCode: exitCode, outputComplete: outputComplete)
    }

    private static func backup(_ env: T.Env) -> [FakeProcessRunner.Expectation] {
        T.resticCall(T.backupArgv(env.primary.repoURL), dest: T.primaryId, stdoutLines: T.backupStream())
    }

    /// A copy of ``new``, after which the mirror lists it.
    private static func copying(_ argv: [String], _ env: T.Env) -> FakeProcessRunner.Expectation {
        let (fake, mirror) = (env.fake, env.secondaries[0].repoURL)
        let after = listing(json(purgedMirror + [Listed(id: 43, content: 3, original: 23)]))
        return .init(argvPrefix: [T.resticPath] + argv, onRun: { fake.copyListings[mirror] = after })
    }

    private static func forget(_ destination: Destination) -> [FakeProcessRunner.Expectation] {
        T.resticCall(T.forgetArgv(destination.repoURL), dest: destination.id)
    }

    @Test("the first run after a purge names the new snapshot, then applies retention")
    func runNamesMissing() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let copyArgv = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(23)])
        env.fake.script = Self.backup(env)
            + [Self.copying(copyArgv, env)]
            + Self.forget(mirror) + Self.forget(env.primary)

        guard case .completed(let status, _, let children) = await env.engine.runSet(env.set, trigger: .scheduled) else {
            Issue.record("the run did not complete")
            return
        }
        #expect(status == .success)
        #expect(children.map(\.kind) == [.backup, .copy, .prune, .prune])
        #expect(env.fake.script.isEmpty)
        #expect(env.repoStatus(mirror)?.lastSyncedAt != nil)
        // The record and the log show the command that really ran.
        let runId = try #require(env.entries(kind: .copy).first?.runId)
        #expect(try env.runStore.metadata(runId: runId).argvRedacted == [T.resticPath] + copyArgv)
        let log = env.log(runId: runId)
        #expect(log.contains("2 are already on the mirror"))
        #expect(log.contains("$ " + ([T.resticPath] + copyArgv).joined(separator: " ")))
    }

    @Test("a plain copy with no matching host cannot mark a mirror synced or prune it (#253)")
    func plainCopyHostMismatch() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["RESTIC_HOST": "two"], for: mirror.id)
        env.fake.copyListings = [env.primary.repoURL: Self.listing(Self.json([Self.new]))]
        env.fake.script = Self.backup(env) + Self.forget(env.primary)

        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.entries(kind: .copy).map(\.status) == [.failed])
        #expect(env.entries(kind: .copy).first?.errorSummary?.contains("RESTIC_HOST") == true)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        #expect(env.resticArgvs.filter { $0.contains("forget") } == [[T.resticPath] + T.forgetArgv(env.primary.repoURL)])
    }

    @Test("a copy that names nothing keeps RESTIC_HOST")
    func plainCopyKeepsHostFilter() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["RESTIC_HOST": "one"], for: mirror.id)
        env.fake.script = Self.backup(env)
            + T.resticCall(T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL), dest: mirror.id)
            + Self.forget(mirror) + Self.forget(env.primary)
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(env.fake.invocations.first { $0.argv.contains("copy") }?.env?["RESTIC_HOST"] == "one")
        #expect(env.fake.copyListingCalls.count == 2)
    }

    @Test(
        "every primary snapshot has to be on the mirror after a copy that named some",
        arguments: [
            (after: listing(json([purgedMirror[0], Listed(id: 43, content: 3, original: 23)])), says: "1 of the primary's"),
            // Before 0.20 restic ignores a named snapshot it cannot find.
            (after: listing(json(purgedMirror)), says: "1 of the primary's"),
            (after: listing("[]", exitCode: 1), says: "could not be checked"),
        ]
    )
    func heldSnapshotLeavesDuringCopy(after: FakeProcessRunner.Expectation, says: String) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        let fake = env.fake
        fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        // Another machine's cleanup, while the copy runs.
        let copyArgv = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(23)])
        fake.script = Self.backup(env)
            + [.init(argvPrefix: [T.resticPath] + copyArgv, onRun: { fake.copyListings[mirror.repoURL] = after })]

        guard case .completed(let status, _, let children) = await env.engine.runSet(env.set, trigger: .scheduled) else {
            Issue.record("the run did not complete")
            return
        }
        #expect(status == .warning)
        #expect(children.map(\.kind) == [.backup, .copy])
        #expect(fake.script.isEmpty)
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        #expect(env.entries(kind: .copy).first?.errorSummary?.contains(says) == true)
    }

    /// Without a second reading nothing says what the copy left out. A failed
    /// one is no different from any failed copy.
    @Test("a copy that named some and could not be confirmed holds the primary's retention unless it failed", arguments: [
        (exitCode: Int32(0), outputComplete: false, status: RunStatus.warning),
        (exitCode: 1, outputComplete: true, status: .failed),
    ])
    func unconfirmedCopy(exitCode: Int32, outputComplete: Bool, status: RunStatus) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let copyArgv = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(23)])
        env.fake.script = Self.backup(env)
            + [.init(argvPrefix: [T.resticPath] + copyArgv, exitCode: exitCode, outputComplete: outputComplete)]
            + (status == .failed ? Self.forget(env.primary) : [])
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(env.entries(kind: .copy).first?.status == status)
        #expect(env.resticArgvs.contains { $0.contains("forget") } == (status == .failed))
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
    }

    /// After the ids to copy were chosen, other machines add snapshots to the
    /// primary. They are copied too, unless they keep coming.
    @Test("snapshots that reach the primary during the copy are copied in the same run", arguments: [1, 2, 3])
    func primaryGainsDuringCopy(arrivals: Int) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (fake, mirror, primary) = (env.fake, env.secondaries[0], env.primary)
        let fresh = [Self.new] + (1...arrivals).map { Listed(id: 23 + $0, content: 3 + $0, host: "two") }
        func listings(primary newest: Int, mirror copied: Int) -> [String: FakeProcessRunner.Expectation] {
            let copies = fresh.prefix(copied).map { Listed(id: $0.id + 20, content: $0.content, original: $0.id, host: $0.host) }
            return [
                primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + fresh.prefix(newest))),
                mirror.repoURL: Self.listing(Self.json(Self.purgedMirror + copies)),
            ]
        }
        fake.copyListings = listings(primary: 1, mirror: 0)
        let limit = BackupEngine.maximumCopyRounds
        let rounds = min(arrivals + 1, limit)
        let caughtUp = arrivals < limit
        fake.script = Self.backup(env)
            + (1...rounds).map { round in
                let after = listings(primary: min(round, arrivals) + 1, mirror: round)
                return .init(
                    argvPrefix: [T.resticPath] + T.copyArgv(
                        to: mirror.repoURL, from: primary.repoURL, snapshotIDs: [Self.hash(fresh[round - 1].id)]
                    ),
                    onRun: { fake.copyListings = after }
                )
            }
            + (caughtUp ? Self.forget(mirror) + Self.forget(primary) : [])

        guard case .completed(let status, _, let children) = await env.engine.runSet(env.set, trigger: .scheduled) else {
            Issue.record("the run did not complete")
            return
        }
        // Nothing went wrong, so nothing asks for attention.
        #expect(status == .success)
        #expect(children.map(\.kind) == [.backup] + Array(repeating: .copy, count: rounds) + (caughtUp ? [.prune, .prune] : []))
        #expect(fake.script.isEmpty)
        #expect((env.repoStatus(mirror)?.lastSyncedAt != nil) == caughtUp)
    }

    @Test("a second round that fails still holds the primary's retention")
    func secondRoundFails() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (fake, mirror, primary) = (env.fake, env.secondaries[0], env.primary)
        let late = Listed(id: 24, content: 4, host: "two")
        fake.copyListings = [
            primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let after = [
            primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new, late])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror + [Listed(id: 43, content: 3, original: 23)])),
        ]
        func argv(_ id: Int) -> [String] {
            [T.resticPath] + T.copyArgv(to: mirror.repoURL, from: primary.repoURL, snapshotIDs: [Self.hash(id)])
        }
        fake.script = Self.backup(env)
            + [.init(argvPrefix: argv(23), onRun: { fake.copyListings = after }), .init(argvPrefix: argv(24), exitCode: 1)]
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(fake.script.isEmpty)
        #expect(!env.resticArgvs.contains { $0.contains("forget") })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
    }

    @Test("one mirror left behind holds the primary's retention, however well the next one does")
    func anotherMirrorCatchesUp() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true, true])
        defer { env.cleanUp() }
        let (fake, primary) = (env.fake, env.primary)
        let (behind, complete) = (env.secondaries[0], env.secondaries[1])
        fake.copyListings = [
            primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            behind.repoURL: Self.listing(Self.json(Self.purgedMirror)),
            complete.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let after = Self.listing(Self.json(Self.purgedMirror + [Listed(id: 43, content: 3, original: 23)]))
        func argv(_ mirror: Destination) -> [String] {
            [T.resticPath] + T.copyArgv(to: mirror.repoURL, from: primary.repoURL, snapshotIDs: [Self.hash(23)])
        }
        fake.script = Self.backup(env)
            + [.init(argvPrefix: argv(behind))]
            + [.init(argvPrefix: argv(complete), onRun: { fake.copyListings[complete.repoURL] = after })]
            + Self.forget(complete)
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(fake.script.isEmpty)
        #expect(env.repoStatus(behind)?.lastSyncedAt == nil)
        #expect(env.repoStatus(complete)?.lastSyncedAt != nil)
        #expect(!env.resticArgvs.contains { $0.contains("forget") && $0.contains(primary.repoURL) })
    }

    /// The first round saw it arrive. Without a trace of it in the second,
    /// that round must not pass for complete, also when nothing is left that
    /// a plain copy would duplicate.
    @Test("a snapshot seen in one round and gone in the next still holds back all retention", arguments: [true, false])
    func arrivalVanishesBeforeNextRound(plainNext: Bool) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (fake, mirror, primary) = (env.fake, env.secondaries[0], env.primary)
        let copied = Listed(id: 43, content: 3, original: 23)
        fake.copyListings = [
            primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let gone = Self.listing(Self.json(plainNext ? [Self.new] : Self.purgedPrimary + [Self.new]))
        let arrived = [
            primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new, Listed(id: 24, content: 4)])),
            // Read last by the first round's check, so the next round starts after it.
            mirror.repoURL: FakeProcessRunner.Expectation(
                argvPrefix: [], stdoutLines: [Self.json(Self.purgedMirror + [copied])],
                onRun: { fake.copyListings[primary.repoURL] = gone }
            ),
        ]
        func argv(_ ids: [Int]) -> [String] {
            [T.resticPath] + T.copyArgv(to: mirror.repoURL, from: primary.repoURL, snapshotIDs: ids.map(Self.hash))
        }
        fake.script = Self.backup(env)
            + [.init(argvPrefix: argv([23]), onRun: { fake.copyListings = arrived })]
            + [.init(argvPrefix: argv(plainNext ? [] : [23]))]
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(fake.script.isEmpty)
        #expect(Set(env.entries(kind: .copy).map(\.status)) == [.success, .warning])
        #expect(!env.resticArgvs.contains { $0.contains("forget") })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
    }

    /// Before 0.20 this can also mean that restic could not read it.
    @Test("a snapshot that the mirror lacks and the primary no longer lists holds back all retention")
    func primaryLosesDuringCopy() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (fake, mirror) = (env.fake, env.secondaries[0])
        fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + [Self.new])),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let after = [
            env.primary.repoURL: Self.listing(Self.json([Self.purgedPrimary[0]])),
            mirror.repoURL: Self.listing(Self.json([Self.purgedMirror[0]])),
        ]
        let copyArgv = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(23)])
        fake.script = Self.backup(env)
            + [.init(argvPrefix: [T.resticPath] + copyArgv, onRun: { fake.copyListings = after })]
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(fake.script.isEmpty)
        #expect(env.entries(kind: .copy).map(\.status) == [.warning])
        #expect(!env.resticArgvs.contains { $0.contains("forget") })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
    }

    @Test("the comparison sees every machine's snapshots and applies the mirror's RESTIC_HOST itself")
    func runHonoursHostFilter() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["RESTIC_HOST": "two"], for: env.primary.id)
        env.secrets.store(secretEnv: ["RESTIC_HOST": "one"], for: mirror.id)
        env.fake.copyListings = [
            env.primary.repoURL: Self.listing(
                Self.json(Self.purgedPrimary + [Self.new, Listed(id: 25, content: 5, host: "two")])
            ),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        env.fake.script = Self.backup(env)
            + [Self.copying(T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(23)]), env)]
            + Self.forget(mirror) + Self.forget(env.primary)
        _ = await env.engine.runSet(env.set, trigger: .scheduled)

        #expect(env.fake.script.isEmpty)
        #expect(env.fake.copyListingCalls.count == 4)
        #expect(env.fake.copyListingCalls.allSatisfy { $0.env?["RESTIC_HOST"] == nil })
        // Restic 0.20 refuses the variable together with ids.
        let copy = try #require(env.fake.invocations.first { $0.argv.contains("copy") })
        #expect(copy.env?["RESTIC_HOST"] == nil)
        #expect(env.fake.invocations.first { $0.argv.contains("forget") }?.env?["RESTIC_HOST"] == "one")
    }

    @Test(
        "if either repository cannot be read in full, the copy fails and that mirror keeps every snapshot",
        arguments: [true, false],
        [
            listing("[]", exitCode: 1), listing("[]", exitCode: 11), listing("not json"), listing(""),
            listing("[]", outputComplete: false), listing(#"[{"id":"abc"}]"#),
            .init(argvPrefix: [], failure: .timeout),
        ]
    )
    func unreadableListing(primaryFails: Bool, answer: FakeProcessRunner.Expectation) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.copyListings = [(primaryFails ? env.primary : mirror).repoURL: answer]
        env.fake.script = Self.backup(env) + Self.forget(env.primary)

        guard case .completed(let status, _, let children) = await env.engine.runSet(env.set, trigger: .scheduled) else {
            Issue.record("the run did not complete")
            return
        }
        #expect(status == .failed)
        #expect(children.map(\.kind) == [.backup, .copy, .prune])
        #expect(env.fake.script.isEmpty)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
        #expect(!env.resticArgvs.contains { $0.contains("forget") && $0.contains(mirror.repoURL) })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        let entry = try #require(env.entries(kind: .copy).first)
        #expect(entry.status == .failed)
        #expect(entry.errorSummary?.contains(primaryFails ? "\"Primary\"" : "\"Mirror 1\"") == true)
    }

    @Test("one unreadable mirror does not stop the other")
    func otherMirrorProceeds() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true, true])
        defer { env.cleanUp() }
        let healthy = env.secondaries[1]
        env.fake.copyListings = [env.secondaries[0].repoURL: Self.listing("[]", exitCode: 1)]
        env.fake.script = Self.backup(env)
            + T.resticCall(T.copyArgv(to: healthy.repoURL, from: env.primary.repoURL), dest: healthy.id)
            + Self.forget(healthy) + Self.forget(env.primary)
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(env.entries(kind: .copy).map(\.status) == [.failed, .success])
    }

    @Test("a mirror that holds everything under other origins is left alone, retention included")
    func nothingToName() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary)),
            env.secondaries[0].repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        env.fake.script = Self.backup(env) + Self.forget(env.primary)
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(env.entries(kind: .copy).first?.errorSummary?.contains("already holds every snapshot") == true)
    }

    @Test("more missing snapshots than one command can name are copied over several runs")
    func tooManyToName() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let limit = ResticCommand.maximumSnapshotIDs
        let many = (0...limit).map { Listed(id: 1_000 + $0, content: 3, host: "h\($0)") }
        let mirror = env.secondaries[0]
        let fake = env.fake
        fake.copyListings = [
            env.primary.repoURL: Self.listing(Self.json(Self.purgedPrimary + many)),
            mirror.repoURL: Self.listing(Self.json(Self.purgedMirror)),
        ]
        let copied = Self.listing(Self.json(Self.purgedMirror + many.prefix(limit)))
        let copyArgv = T.copyArgv(
            to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: many.prefix(limit).map { Self.hash($0.id) }
        )
        fake.script = Self.backup(env)
            + [.init(argvPrefix: [T.resticPath] + copyArgv, onRun: { fake.copyListings[mirror.repoURL] = copied })]
        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(fake.script.isEmpty)
        // What was not copied yet must stay on the primary.
        #expect(!env.resticArgvs.contains { $0.contains("forget") })
        #expect(env.resticArgvs.first { $0.contains("copy") } == [T.resticPath] + copyArgv)
        #expect(env.entries(kind: .copy).first?.status == .warning)
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
    }
}
