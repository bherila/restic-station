import Foundation
import Testing
@testable import ResticStationCore

/// #242: `snapshots --json` prints `[]` for an empty repository, but also when
/// `RESTIC_HOST` matches nothing, and before 0.20 when no snapshot is readable.
/// Only the first has nothing left to purge.
@Suite("Purge: snapshots that restic does not list (#242)")
struct HiddenSnapshotPurgeTests {
    private typealias T = BackupEngineTests

    private static func makeEnv() -> T.Env {
        T.makeEnv(
            script: [],
            retention: nil,
            purgeExcludes: ["build/**"],
            reachableSecondaries: [true],
            purgeSourcePaths: [T.setId: ["/Users/user/example/src"]],
            purgeHostnames: [T.setId: ["example-mac.local"]]
        )
    }

    /// Identity and an empty listing, as every purge plan reads them.
    private static func emptyPlan(_ destination: Destination) -> [FakeProcessRunner.Expectation] {
        T.repositoryConfigCall(destination.repoURL, dest: destination.id)
            + T.resticCall(["-r", destination.repoURL, "snapshots", "--json"], dest: destination.id, stdoutLines: ["[]"])
    }

    /// The second reading, without `RESTIC_HOST`: identity, snapshot files by
    /// name, and the snapshots restic can read.
    private static func evidence(
        _ destination: Destination, files: [String], readable: String, exitCode: Int32 = 0
    ) -> [FakeProcessRunner.Expectation] {
        T.repositoryConfigCall(destination.repoURL, dest: destination.id)
            + T.resticCall(
                ["-r", destination.repoURL, "list", "snapshots"],
                dest: destination.id, stdoutLines: files, exitCode: exitCode
            )
            + (exitCode == 0 && files != ["not an id"] ? T.resticCall(
                ["-r", destination.repoURL, "snapshots", "--json"], dest: destination.id, stdoutLines: [readable]
            ) : [])
    }

    private static func fixture() throws -> (json: String, ids: [String]) {
        let json = try FixtureLoader.string("snapshots.json")
        return (json, try parseSnapshots(Data(json.utf8)).map(\.id))
    }

    private static func applied(_ env: T.Env, _ destination: Destination) -> [String]? {
        env.stateStore.readScheduleState()?.sets[T.setId]?.appliedPurgeExcludes[destination.id]
    }

    /// A run in which only the mirror still has a purge to do, up to and
    /// including the listing of its snapshot files.
    private static func mirrorRun(
        _ env: T.Env, stored: [FakeProcessRunner.Expectation]
    ) throws -> [FakeProcessRunner.Expectation] {
        try env.stateStore.updateScheduleState(setId: T.setId) {
            $0.appliedPurgeExcludes[env.primary.id] = env.set.purgeExcludes
        }
        let mirror = env.secondaries[0]
        return T.resticCall(
            T.backupArgv(env.primary.repoURL, excludes: env.set.purgeExcludes),
            dest: env.primary.id, stdoutLines: T.backupStream()
        ) + emptyPlan(mirror) + emptyPlan(mirror) + stored
    }

    private static func copy(_ env: T.Env) -> [FakeProcessRunner.Expectation] {
        let mirror = env.secondaries[0]
        return T.resticCall(
            T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL), dest: mirror.id, from: env.primary.id
        )
    }

    @Test("a run leaves the purge due and still copies: a new machine's mirror holds only others' snapshots")
    func runLeavesPurgePending() async throws {
        let (json, ids) = try Self.fixture()
        let env = Self.makeEnv()
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.script = try Self.mirrorRun(env, stored: Self.evidence(mirror, files: ids, readable: json)) + Self.copy(env)
        env.secrets.store(secretEnv: ["RESTIC_HOST": "one"], for: mirror.id)

        guard case .completed(let status, _, let children) = await env.engine.runSet(env.set, trigger: .scheduled) else {
            Issue.record("the run did not complete")
            return
        }
        #expect(status == .success)
        #expect(children.map(\.kind) == [.backup, .copy])
        #expect(env.fake.script.isEmpty)
        #expect(Self.applied(env, mirror) == nil)
        // The purge's own two listings keep the variable, the check drops it.
        let listings = env.fake.invocations.filter { $0.argv.contains(mirror.repoURL) && $0.argv.contains("snapshots") }
        #expect(listings.map { $0.env?["RESTIC_HOST"] } == ["one", "one", nil, nil])
    }

    @Test("an empty repository has nothing to purge, and that is recorded")
    func emptyRepositoryIsRecorded() async throws {
        let env = Self.makeEnv()
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.script = try Self.mirrorRun(env, stored: Self.evidence(mirror, files: [], readable: "[]")) + Self.copy(env)

        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(Self.applied(env, mirror) == env.set.purgeExcludes)
    }

    @Test("unreadable snapshots, or no usable answer, record nothing and copy nothing", arguments: [
        (files: [String(repeating: "a", count: 64)], exitCode: Int32(0)),
        (files: ["not an id"], exitCode: Int32(0)),
        (files: [], exitCode: Int32(1)),
    ])
    func unreadableRepositoryFails(files: [String], exitCode: Int32) async throws {
        let env = Self.makeEnv()
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.script = try Self.mirrorRun(
            env, stored: Self.evidence(mirror, files: files, readable: "[]", exitCode: exitCode)
        )

        _ = await env.engine.runSet(env.set, trigger: .scheduled)
        #expect(env.fake.script.isEmpty)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
        #expect(Self.applied(env, mirror) == nil)
    }

    @Test("purge apply refuses, says why, and changes nothing")
    func applyRefuses() async throws {
        let env = Self.makeEnv()
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        let (primaryJSON, ids) = try Self.fixture()
        let plans = try [(env.primary, primaryJSON), (mirror, "[]")].map { destination, json in
            PurgePlan(
                destinationId: destination.id,
                snapshots: try parseSnapshots(Data(json.utf8)),
                sourcePaths: ["/Users/user/example/src"],
                hostnames: ["example-mac.local"],
                patterns: env.set.purgeExcludes
            )
        }
        let token = try #require(try env.engine.issuePurgeToken(
            set: env.set,
            destinations: [env.primary, mirror],
            plans: plans,
            executable: try env.requireResticExecutable()
        ))
        env.fake.script = T.purgeLaunchValidationCalls(
            env.primary.repoURL, dest: env.primary.id, snapshotsJSON: primaryJSON
        ) + Self.emptyPlan(mirror) + Self.evidence(mirror, files: ids, readable: primaryJSON)

        do {
            _ = try await env.engine.runPurge(
                set: env.set, destinations: [env.primary, mirror], token: token.value
            )
            Issue.record("a purge that cannot see the mirror's snapshots must refuse")
        } catch PurgeApplyError.infrastructureFailure(let reason, let operationMayHaveRun) {
            #expect(reason.contains("holds \(ids.count) snapshot(s)") && reason.contains("RESTIC_HOST"))
            #expect(!operationMayHaveRun)
        }
        #expect(env.fake.script.isEmpty)
        #expect(!env.resticArgvs.contains { $0.contains("rewrite") })
        #expect(Self.applied(env, env.primary) == nil && Self.applied(env, mirror) == nil)
        #expect(throws: Never.self) { _ = try env.engine.purgeTokenDestinationIDs(token.value) }
    }
}
