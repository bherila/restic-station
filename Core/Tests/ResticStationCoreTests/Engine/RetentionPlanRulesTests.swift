import Foundation
import Testing
@testable import ResticStationCore

@Suite("Retention plan rules")
struct RetentionPlanRulesTests {

    // MARK: - Reading the dry run

    @Test("a real dry run decodes, with every id complete")
    func decodesFixture() throws {
        let stdout = try #require(String(data: FixtureLoader.data("forget.json"), encoding: .utf8))
        let groups = try RetentionPlanGroup.decodeAll(stdout: stdout)
        #expect(groups.count == 1)
        #expect(groups[0].keep.map(\.id) == ["f391ba97c0968db507509e12d467de87753929ae749cbc2b1cfd81743eb19f52"])
        #expect(groups[0].remove.map { String($0.id.prefix(8)) } == ["e9ffc5cb"])
    }

    @Test("null is an empty list, no output is no groups, and anything else that is missing refuses")
    func strictness() throws {
        let id = String(repeating: "a", count: 64)
        let snapshot = #"{"id":"\#(id)","tree":"\#(id)","time":"2026-01-01T00:00:00Z","paths":["/x"]}"#
        let ok = try RetentionPlanGroup.decodeAll(stdout: #"[{"keep":[\#(snapshot)],"remove":null}]"#)
        #expect(ok.first?.remove.isEmpty == true)
        #expect(try RetentionPlanGroup.decodeAll(stdout: "\n").isEmpty)

        let shortID = snapshot.replacingOccurrences(of: #""id":"\#(id)""#, with: #""id":"aaaaaaaa""#)
        for bad in [
            #"[{"keep":[\#(snapshot)]}]"#, // no "remove" at all
            #"[{"remove":[\#(snapshot)]}]"#, // no "keep" at all
            #"[{"keep":[\#(shortID)],"remove":null}]"#,
            #"[{"keep":[\#(snapshot)],"remove":[{"id":"\#(id)"}]}]"#, // a snapshot without its fields
            #"[{"keep":[\#(snapshot)],"remove":null}"#, // cut short
            #"{"message_type":"exit_error","code":1,"message":"x"}"#,
            "[{\"keep\":[],\"remove\":null}]\nmore",
        ] {
            #expect(throws: (any Error).self, "\(bad)") { try RetentionPlanGroup.decodeAll(stdout: bad) }
        }
    }

    // MARK: - A plan must cover the repository

    private static func id(_ number: Int) -> String {
        let hex = String(number, radix: 16)
        return String(repeating: "0", count: 64 - hex.count) + hex
    }

    private static func record(_ number: Int, time: String? = nil) -> SnapshotRecord {
        SnapshotRecord(id: id(number), content: SnapshotRecord.Content(
            tree: id(number), time: time ?? "2026-01-01T00:00:00.\(100 + number)Z", hostname: "h", username: "u",
            uid: 0, gid: 0, paths: ["/x"], excludes: [], tags: []
        ))
    }

    private static func group(keep: [Int], remove: [Int]) -> RetentionPlanGroup {
        RetentionPlanGroup(keep: keep.map { record($0) }, remove: remove.map { record($0) })
    }

    private static func make(
        _ groups: [RetentionPlanGroup], listed: [Int]
    ) -> Result<RetentionRepositoryPlan, RetentionRepositoryPlan.Problem> {
        RetentionRepositoryPlan.make(repositoryId: id(0xfff), groups: groups, listedIDs: Set(listed.map(id)))
    }

    private static func authorized(
        keep: [Int], remove: [Int], repository: Int = 0xfff
    ) -> RetentionAuthorizedDestination {
        RetentionAuthorizedDestination(
            destinationId: UUID(), isPrimary: true, repositoryId: id(repository),
            effectiveDestinationFingerprint: "x", keepIDs: keep.map(id).sorted(), removeIDs: remove.map(id).sorted()
        )
    }

    @Test("a plan exists only when the dry run names exactly the repository's snapshots")
    func completeness() throws {
        let groups = [Self.group(keep: [3], remove: [1, 2]), Self.group(keep: [5], remove: [4])]
        let plan = try Self.make(groups, listed: [1, 2, 3, 4, 5]).get()
        #expect(plan.keepIDs == [3, 5].map(Self.id))
        #expect(plan.removeIDs == [1, 2, 4].map(Self.id))
        #expect(plan.evidence.snapshots.count == 5)

        #expect(Self.make(groups, listed: [1, 2, 3, 4, 5, 6]) == .failure(.notCovered(count: 1, total: 6)))
        #expect(Self.make([], listed: [1]) == .failure(.notCovered(count: 1, total: 1)))
        #expect(Self.make(groups, listed: [1, 2, 3, 4]) == .failure(.vanished))
        #expect(Self.make([Self.group(keep: [1], remove: [1])], listed: [1]) == .failure(.ambiguous))
        #expect(Self.make([Self.group(keep: [], remove: [1])], listed: [1]) == .failure(.groupKeepsNothing))
        // One group that keeps something does not excuse another.
        #expect(Self.make([Self.group(keep: [2], remove: []), Self.group(keep: [], remove: [1])], listed: [1, 2])
            == .failure(.groupKeepsNothing))
        #expect(try Self.make([], listed: []).get().removeIDs.isEmpty)
    }

    @Test("a plan that removes more than fits in one command is refused")
    func tooManyRemovals() throws {
        let limit = ResticCommand.maximumForgetSnapshotIDs
        let all = Array(1...(limit + 2))
        let atLimit = Self.group(keep: [1], remove: Array(all[1...limit]))
        #expect(try Self.make([atLimit], listed: Array(all[0...limit])).get().removeIDs.count == limit)
        let over = Self.group(keep: [1], remove: Array(all[1...]))
        #expect(Self.make([over], listed: all) == .failure(.tooManyRemovals(limit + 1)))
    }

    // MARK: - Comparing with the authorized plan

    @Test("a repository matches only with the same id, the same snapshots and the same selection")
    func mismatches() throws {
        let fresh = try Self.make([Self.group(keep: [3], remove: [1, 2])], listed: [1, 2, 3]).get()
        func compare(_ authorized: RetentionAuthorizedDestination) -> RetentionPlanMismatch? {
            RetentionPlanMismatch.between(authorized: authorized, fresh: fresh)
        }
        #expect(compare(Self.authorized(keep: [3], remove: [1, 2])) == nil)
        #expect(compare(Self.authorized(keep: [3], remove: [1, 2], repository: 7)) == .differentRepository)
        // Added since, removed since, and the same number of different ones.
        #expect(compare(Self.authorized(keep: [3], remove: [1])) == .snapshotsChanged)
        #expect(compare(Self.authorized(keep: [3], remove: [1, 2, 4])) == .snapshotsChanged)
        #expect(compare(Self.authorized(keep: [3], remove: [1, 4])) == .snapshotsChanged)
        // The same snapshots, but another one is to go, or fewer, or more.
        #expect(compare(Self.authorized(keep: [1], remove: [2, 3])) == .selectionChanged)
        #expect(compare(Self.authorized(keep: [2, 3], remove: [1])) == .selectionChanged)
        #expect(compare(Self.authorized(keep: [], remove: [1, 2, 3])) == .selectionChanged)
    }

    @Test("of two snapshots with one time either may be the one removed, but not both, neither or another's")
    func equalTimes() throws {
        let twin = "2026-01-01T00:00:00.5Z"
        func fresh(keep: [SnapshotRecord], remove: [SnapshotRecord]) throws -> RetentionRepositoryPlan {
            try RetentionRepositoryPlan.make(
                repositoryId: Self.id(0xfff), groups: [RetentionPlanGroup(keep: keep, remove: remove)],
                listedIDs: Set((keep + remove).map(\.id))
            ).get()
        }
        let (one, two, other) = (Self.record(1, time: twin), Self.record(2, time: twin), Self.record(3))
        let removesOne = try fresh(keep: [two, other], remove: [one])
        func compare(keep: [Int], remove: [Int]) -> RetentionPlanMismatch? {
            RetentionPlanMismatch.between(authorized: Self.authorized(keep: keep, remove: remove), fresh: removesOne)
        }
        #expect(compare(keep: [2, 3], remove: [1]) == nil)
        #expect(compare(keep: [1, 3], remove: [2]) == nil, "the other twin was reviewed and is what goes")
        #expect(compare(keep: [3], remove: [1, 2]) == .selectionChanged)
        #expect(compare(keep: [1, 2], remove: [3]) == .selectionChanged)

        // A nanosecond apart is not a twin.
        let near = [Self.record(1, time: "2026-01-01T00:00:00.000000001Z"),
                    Self.record(2, time: "2026-01-01T00:00:00.000000002Z")]
        #expect(RetentionPlanMismatch.between(
            authorized: Self.authorized(keep: [1], remove: [2]), fresh: try fresh(keep: [near[1]], remove: [near[0]])
        ) == .selectionChanged)
    }

    @Test("twins in different groups do not stand in for one another")
    func equalTimesAcrossGroups() throws {
        let twin = "2026-01-01T00:00:00.5Z"
        let fresh = try RetentionRepositoryPlan.make(
            repositoryId: Self.id(0xfff),
            groups: [
                RetentionPlanGroup(keep: [Self.record(3)], remove: [Self.record(1, time: twin)]),
                RetentionPlanGroup(keep: [Self.record(2, time: twin), Self.record(4)], remove: []),
            ],
            listedIDs: Set([1, 2, 3, 4].map(Self.id))
        ).get()
        #expect(RetentionPlanMismatch.between(
            authorized: Self.authorized(keep: [1, 3, 4], remove: [2]), fresh: fresh
        ) == .selectionChanged)
    }

    // MARK: - Outcomes

    @Test("the outcome comes from what is live afterwards, not from the exit code alone")
    func outcomes() {
        let plan = Self.authorized(keep: [3], remove: [1, 2])
        func settle(_ exitCode: Int32?, live: [Int]?) -> RetentionOutcome {
            RetentionOutcome.settle(
                exitCode: exitCode, authorized: plan, live: live.map { Set($0.map(Self.id)) }
            ).outcome
        }
        #expect(settle(0, live: [3]) == .applied)
        #expect(settle(0, live: [3, 9]) == .applied, "another machine's new snapshot is not our business")
        for exitCode: Int32? in [1, 3, nil] {
            #expect(settle(exitCode, live: [3]) == .removedNotPruned)
        }
        for exitCode: Int32? in [0, 1, 3, 11, nil] {
            #expect(settle(exitCode, live: [2, 3]) == .partiallyRemoved)
            #expect(settle(exitCode, live: [1, 2, 3]) == .nothingRemoved)
            #expect(settle(exitCode, live: nil) == .unknown)
            // A kept snapshot is gone: something else changed the repository,
            // or this is not the same one.
            #expect(settle(exitCode, live: []) == .unknown)
        }
        #expect(RetentionOutcome.settle(exitCode: 3, authorized: plan, live: [Self.id(2), Self.id(3)]).removed == 1)
    }
}
