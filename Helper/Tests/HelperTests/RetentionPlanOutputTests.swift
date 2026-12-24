import Foundation
import Testing

@testable import ResticStationCore
@testable import restic_station_helper

@Suite("retention plan and apply output")
struct RetentionPlanOutputTests {
    private static let main = Destination(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, label: "Main", repoURL: "/repo", isPrimary: true
    )
    private static let usb = Destination(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, label: "USB", repoURL: "/usb", isPrimary: false
    )
    private static let value = String(repeating: "A", count: 43)

    private static func plan(token: Bool, removes: Bool = true) throws -> RetentionPlan {
        let id = String(repeating: "a", count: 64)
        let snapshot = try makeResticJSONDecoder().decode(Snapshot.self, from: Data(#"""
        {"id":"\#(id)","short_id":"aaaaaaaa","time":"2026-01-01T00:00:00Z","tree":"\#(id)",
         "paths":["/private/source"],"hostname":"one","username":"u"}
        """#.utf8))
        return RetentionPlan(
            setId: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!, policy: RetentionPolicy(keepLast: 1),
            destinations: [RetentionPlan.Entry(destination: main, groups: [RetentionPreview.Group(
                host: "one", tags: [], paths: ["/private/source"],
                keep: [RetentionPreview.Kept(snapshot: snapshot, reasons: ["last snapshot"])],
                remove: removes ? [snapshot] : []
            )])],
            excluded: [RetentionPlan.Exclusion(destination: usb, reason: .offline, message: "The disk is away.")],
            token: token ? RetentionPlan.Token(value: value, expiresAt: Date(timeIntervalSince1970: 1_800_000_000)) : nil
        )
    }

    @Test("without a token, both outputs say so and say why")
    func containedOutput() throws {
        let plan = try Self.plan(token: false)
        let lines = RetentionPlanCommand.humanLines(plan, setName: "Data", includePaths: false)
        #expect(lines.contains { $0.contains(ManualRetentionApplyAvailability.reason) })
        #expect(!lines.contains { $0.contains("apply with") })
        #expect(lines.contains { $0.contains("\"USB\"") && $0.contains("offline") && $0.contains("The disk is away.") })
        #expect(lines.contains { $0.contains("every machine's snapshots") })
        #expect(!lines.contains { $0.contains("/private/source") })

        let object = try Self.json(RetentionPlanCommand.Report(plan, includePaths: false))
        #expect(object["previewToken"] is NSNull && object["expiresAt"] is NSNull)
        #expect(object["removeCount"] as? Int == 1)
        let excluded = try #require((object["excluded"] as? [[String: Any]])?.first)
        #expect(excluded["reason"] as? String == "offline")

        let nothing = RetentionPlanCommand.humanLines(
            try Self.plan(token: false, removes: false), setName: "Data", includePaths: false
        )
        #expect(nothing.last == "  nothing to remove")
    }

    @Test("a token is printed once, never inside the command that uses it")
    func tokenOutput() throws {
        let plan = try Self.plan(token: true)
        let lines = RetentionPlanCommand.humanLines(plan, setName: "Data", includePaths: true)
        #expect(lines.filter { $0.contains(Self.value) }.count == 1)
        #expect(lines.last?.contains("--preview-token-stdin") == true)
        #expect(lines.last?.contains(Self.value) == false)
        let object = try Self.json(RetentionPlanCommand.Report(plan, includePaths: true))
        #expect(object["previewToken"] as? String == Self.value)
    }

    @Test("an apply report has the published keys, with nulls spelled out")
    func applyReport() throws {
        let report = RetentionApplyReport(groupId: "run-1", destinations: [RetentionApplyReport.Entry(
            destinationId: Self.main.id, isPrimary: true, outcome: .unchanged, plannedRemoveCount: 0,
            removedCount: 0, runId: nil, failure: nil, message: nil
        )])
        let object = try Self.json(RetentionApplyCommand.Report(report, setId: UUID()))
        #expect(Set(object.keys) == ["setId", "groupId", "destinations"])
        let entry = try #require((object["destinations"] as? [[String: Any]])?.first)
        #expect(Set(entry.keys) == [
            "destinationId", "role", "outcome", "plannedRemoveCount", "removedCount", "runId",
        ])
        #expect(entry["outcome"] as? String == "unchanged" && entry["runId"] is NSNull)
    }

    private static func json(_ value: some Encodable) throws -> [String: Any] {
        let data = try ConfigStore.makeEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
