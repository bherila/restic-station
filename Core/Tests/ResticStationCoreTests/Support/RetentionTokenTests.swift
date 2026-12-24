import Foundation
import Testing
@testable import ResticStationCore

/// The token half of manual retention (#82): what is stored, who may use it,
/// and that it is spent at most once.
@Suite("Retention tokens")
struct RetentionTokenTests {
    private static let machine = "example-machine"
    private static let t0 = Date(timeIntervalSince1970: 1_784_000_000)

    private struct Fixture {
        let root: URL
        let paths: AppPaths
        let clock = TestClock(RetentionTokenTests.t0)
        let store: PreviewTokenStore
        let set: BackupSet
        let config: AppConfig

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("restic-station-retention-token-\(UUID().uuidString)", isDirectory: true)
            paths = AppPaths(root: root)
            store = PreviewTokenStore(paths: paths, now: clock.now)
            set = BackupSet(
                id: UUID(), name: "Docs", sources: ["/Users/example/Docs"],
                schedule: .daily(hour: 2, minute: 0), retention: RetentionPolicy(keepLast: 1),
                destinations: [
                    Destination(id: UUID(), label: "Primary", repoURL: "/repo", isPrimary: true),
                    Destination(id: UUID(), label: "Mirror", repoURL: "/mirror", isPrimary: false),
                ]
            )
            config = AppConfig(sets: [set])
        }

        func issue(_ authorization: RetentionAuthorization? = nil) throws -> PreviewToken {
            try store.issueRetention(
                machineId: RetentionTokenTests.machine, set: set, config: config,
                authorization: authorization ?? RetentionTokenTests.authorization(set)
            )
        }

        func read(_ value: String, by store: PreviewTokenStore? = nil) throws -> PreviewToken {
            try (store ?? self.store).retentionToken(value, machineId: RetentionTokenTests.machine, setId: set.id)
        }

        func editIndex(_ edit: (String) -> String) throws {
            let text = try String(contentsOf: paths.previewTokensFile, encoding: .utf8)
            let edited = edit(text)
            #expect(edited != text, "the edit must change something")
            try Data(edited.utf8).write(to: paths.previewTokensFile)
            #expect(chmod(paths.previewTokensFile.path, 0o600) == 0)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    private static func id(_ character: Character) -> String { String(repeating: character, count: 64) }

    private static func destination(
        _ destinationId: UUID,
        primary: Bool,
        repository: Character,
        keep: [String] = [id("1")],
        remove: [String] = [id("2")]
    ) -> RetentionAuthorizedDestination {
        RetentionAuthorizedDestination(
            destinationId: destinationId, isPrimary: primary, repositoryId: id(repository),
            effectiveDestinationFingerprint: "fingerprint", keepIDs: keep, removeIDs: remove
        )
    }

    private static func authorization(
        _ set: BackupSet,
        version: Int = RetentionAuthorization.currentVersion,
        policy: RetentionPolicy = RetentionPolicy(keepLast: 1),
        path: String = "/usr/bin/restic",
        identity: String = "restic-under-test",
        destinations: [RetentionAuthorizedDestination]? = nil
    ) -> RetentionAuthorization {
        RetentionAuthorization(
            version: version, policy: policy, resticExecutablePath: path, resticExecutableIdentity: identity,
            environmentFingerprint: "environment",
            destinations: destinations ?? [
                destination(set.destinations[1].id, primary: false, repository: "b"),
                destination(set.destinations[0].id, primary: true, repository: "a"),
            ]
        )
    }

    // MARK: - Issue and use

    @Test("a token is random, survives the index unchanged, lasts 15 minutes and is spent once")
    func lifecycle() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        #expect(token.value.count == 43)
        #expect(token.expiresAt == Self.t0.addingTimeInterval(15 * 60))
        #expect(try fixture.issue().value != token.value)

        let stored = try fixture.read(token.value)
        #expect(stored == token)
        fixture.clock.advance(15 * 60 - 1)
        #expect(try fixture.read(token.value) == token)

        try fixture.store.consumeRetention(token.value, expected: stored)
        #expect(throws: PreviewTokenError.alreadyUsed) { try fixture.read(token.value) }
        #expect(throws: PreviewTokenError.alreadyUsed) {
            try fixture.store.consumeRetention(token.value, expected: stored)
        }
    }

    @Test("a token expires exactly at its deadline, for reading and for spending")
    func expiryBoundary() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        fixture.clock.advance(15 * 60)
        #expect(throws: PreviewTokenError.expired) { try fixture.read(token.value) }
        #expect(throws: PreviewTokenError.expired) {
            try fixture.store.consumeRetention(token.value, expected: token)
        }
    }

    @Test("a clock that moved back does not lengthen a token's life")
    func clockMovedBack() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        fixture.clock.advance(-60)
        #expect(throws: PreviewTokenError.expired) { try fixture.read(token.value) }
        #expect(throws: PreviewTokenError.expired) {
            try fixture.store.consumeRetention(token.value, expected: token)
        }
    }

    @Test("two stores racing for one token: exactly one spends it")
    func race() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for _ in 0..<20 {
            let token = try fixture.issue()
            let paths = fixture.paths
            let now = fixture.clock.now
            let wins = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let store = PreviewTokenStore(paths: paths, now: now)
                        // `.unavailable` is another racer holding the store
                        // lock; only a definite answer ends the attempt.
                        while true {
                            do {
                                try store.consumeRetention(token.value, expected: token)
                                return true
                            } catch PreviewTokenError.unavailable {
                                await Task.yield()
                            } catch {
                                return false
                            }
                        }
                    }
                }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
            #expect(wins == 1)
        }
    }

    @Test("spending requires the token that was reviewed, not merely one with its value")
    func consumeComparesTheWholeToken() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        // The index entry is replaced between the read and the spend by one
        // that removes a different snapshot.
        try fixture.editIndex { $0.replacingOccurrences(of: Self.id("2"), with: Self.id("3")) }
        #expect(throws: PreviewTokenError.unknown) {
            try fixture.store.consumeRetention(token.value, expected: token)
        }
    }

    @Test("an invalidated token never works again")
    func invalidate() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        try fixture.store.invalidateRetention(token.value)
        #expect(throws: PreviewTokenError.alreadyUsed) { try fixture.read(token.value) }
        #expect(throws: PreviewTokenError.alreadyUsed) {
            try fixture.store.consumeRetention(token.value, expected: token)
        }
    }

    @Test("another machine, another set, a truncated and a made-up token are all unknown")
    func wrongScope() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        #expect(throws: PreviewTokenError.unknown) {
            try fixture.store.retentionToken(token.value, machineId: "other", setId: fixture.set.id)
        }
        #expect(throws: PreviewTokenError.unknown) {
            try fixture.store.retentionToken(token.value, machineId: Self.machine, setId: UUID())
        }
        for value in [String(token.value.dropLast()), "", String(repeating: "A", count: 43)] {
            #expect(throws: PreviewTokenError.unknown) { try fixture.read(value) }
        }
        #expect(try fixture.read(token.value) == token, "none of that spends the real one")
    }

    // MARK: - Only retention, and only what this build understands

    @Test("no other operation accepts a retention token, with or without the field an older helper drops")
    func otherOperationsRefuse() throws {
        for droppedByOlderHelper in [false, true] {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let token = try fixture.issue()
            if droppedByOlderHelper {
                // What a decode and encode by a build without the field does.
                let url = fixture.paths.previewTokensFile
                var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                var tokens = try #require(root["tokens"] as? [String: Any])
                var entry = try #require(tokens[token.value] as? [String: Any])
                #expect(entry.removeValue(forKey: "retention") != nil)
                tokens[token.value] = entry
                root["tokens"] = tokens
                try JSONSerialization.data(withJSONObject: root).write(to: url)
                #expect(chmod(url.path, 0o600) == 0)
                #expect(throws: PreviewTokenError.unknown) { try fixture.read(token.value) }
            }
            let store = fixture.store
            let destinationId = fixture.set.destinations[0].id
            #expect(throws: PreviewTokenError.unknown) { try store.token(token.value) }
            #expect(throws: PreviewTokenError.unknown) { try store.consume(token.value) }
            #expect(throws: PreviewTokenError.unknown) {
                try store.consumeMaintenancePrune(
                    token.value, machineId: Self.machine, setId: fixture.set.id,
                    destinationId: destinationId, effectiveDestinationFingerprint: token.configFingerprint
                )
            }
            try store.invalidateRetention(token.value)
            #expect(throws: PreviewTokenError.unknown) { try store.restore(token.value, matching: token) }
            #expect(throws: PreviewTokenError.unknown) {
                try store.restoreMaintenancePrune(
                    token.value, machineId: Self.machine, setId: fixture.set.id,
                    destinationId: destinationId, effectiveDestinationFingerprint: token.configFingerprint
                )
            }
        }
    }

    @Test("retention accepts no other operation's token")
    func retentionRefusesOthers() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let purge = try fixture.store.issue(
            machineId: Self.machine, setId: fixture.set.id,
            destinations: [PreviewTokenDestination(
                destinationId: fixture.set.destinations[0].id, snapshotIDs: [Self.id("2")]
            )],
            config: fixture.config, patterns: ["*.tmp"], executableIdentity: "restic-under-test"
        )
        let reclaim = try fixture.store.issueMaintenancePrune(
            machineId: Self.machine, setId: fixture.set.id,
            destinationId: fixture.set.destinations[0].id, effectiveDestinationFingerprint: "x"
        )
        for value in [purge.value, reclaim] {
            #expect(throws: PreviewTokenError.unknown) { try fixture.read(value) }
            #expect(throws: PreviewTokenError.unknown) { try fixture.store.invalidateRetention(value) }
        }
        // And neither was spent by the attempt.
        #expect(try fixture.store.token(purge.value) == purge)
    }

    @Test("a malformed authorization is never issued, and never honoured from the index")
    func malformedAuthorization() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let primary = fixture.set.destinations[0].id
        let mirror = fixture.set.destinations[1].id
        func plan(
            keep: [String] = [Self.id("1")], remove: [String] = [Self.id("2")], repository: Character = "a"
        ) -> [RetentionAuthorizedDestination] {
            [Self.destination(primary, primary: true, repository: repository, keep: keep, remove: remove)]
        }
        let limit = ResticCommand.maximumForgetSnapshotIDs
        let tooMany = (0...limit).map { number -> String in
            let hex = String(number, radix: 16)
            return "f" + String(repeating: "0", count: 63 - hex.count) + hex
        }
        #expect(Self.authorization(fixture.set, destinations: plan()).isWellFormed)
        #expect(Self.authorization(fixture.set, destinations: plan(remove: Array(tooMany.dropLast()))).isWellFormed)
        let malformed: [(String, RetentionAuthorization)] = [
            ("a newer version", Self.authorization(fixture.set, version: 2)),
            ("no keep rule", Self.authorization(fixture.set, policy: RetentionPolicy())),
            ("a relative restic path", Self.authorization(fixture.set, path: "restic")),
            ("no restic identity", Self.authorization(fixture.set, identity: "")),
            ("no destination", Self.authorization(fixture.set, destinations: [])),
            ("nothing kept", Self.authorization(fixture.set, destinations: plan(keep: []))),
            ("nothing removed", Self.authorization(fixture.set, destinations: plan(remove: []))),
            ("a short id", Self.authorization(fixture.set, destinations: plan(remove: ["22222222"]))),
            ("a short id to keep", Self.authorization(fixture.set, destinations: plan(keep: ["11111111"]))),
            ("a repeated id", Self.authorization(fixture.set, destinations: plan(remove: [Self.id("2"), Self.id("2")]))),
            ("an id kept and removed", Self.authorization(fixture.set, destinations: plan(remove: [Self.id("1")]))),
            ("too many ids", Self.authorization(fixture.set, destinations: plan(remove: tooMany))),
            ("no primary", Self.authorization(fixture.set, destinations: [
                Self.destination(mirror, primary: false, repository: "b"),
            ])),
            ("the primary before a mirror", Self.authorization(fixture.set, destinations: [
                Self.destination(primary, primary: true, repository: "a"),
                Self.destination(mirror, primary: false, repository: "b"),
            ])),
            ("one repository twice", Self.authorization(fixture.set, destinations: [
                Self.destination(mirror, primary: false, repository: "a"),
                Self.destination(primary, primary: true, repository: "a"),
            ])),
        ]
        for (what, authorization) in malformed {
            #expect(!authorization.isWellFormed, "\(what)")
            #expect(throws: PreviewTokenError.unknown, "\(what)") { try fixture.issue(authorization) }
        }

        let token = try fixture.issue()
        try fixture.editIndex { $0.replacingOccurrences(of: Self.id("2"), with: "22222222") }
        #expect(throws: PreviewTokenError.unknown) { try fixture.read(token.value) }

        // The deletions without the marker that makes them retention's.
        let unmarked = try fixture.issue()
        let marker = try #require(RetentionAuthorization.marker.first)
        try fixture.editIndex { $0.replacingOccurrences(of: marker, with: "*.tmp") }
        #expect(throws: PreviewTokenError.unknown) { try fixture.read(unmarked.value) }
    }

    @Test("the configuration fingerprint covers the config and the set as resolved here")
    func configFingerprint() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let base = try PreviewTokenStore.retentionFingerprint(fixture.config, set: fixture.set)
        #expect(try PreviewTokenStore.retentionFingerprint(fixture.config, set: fixture.set) == base)
        #expect(base != (try PreviewTokenStore.configFingerprint(fixture.config)))

        // A mirror switched off on this machine is gone from the resolved
        // set while the config the engine holds still has it.
        var withoutMirror = fixture.set
        withoutMirror.destinations.removeLast()
        #expect(try PreviewTokenStore.retentionFingerprint(fixture.config, set: withoutMirror) != base)
        var otherConfig = fixture.config
        otherConfig.sets[0].name = "Renamed"
        #expect(try PreviewTokenStore.retentionFingerprint(otherConfig, set: fixture.set) != base)
    }

    @Test("HOME and USER are bound, and unset differs from empty")
    func environmentFingerprint() {
        func fingerprint(_ environment: [String: String]) -> String {
            ResticRunner.addressingEnvironmentFingerprint(of: environment)
        }
        let base = fingerprint(["HOME": "/home/example", "USER": "example"])
        #expect(fingerprint(["HOME": "/home/example", "USER": "example", "TMPDIR": "/x"]) == base)
        #expect(fingerprint(["HOME": "/home/other", "USER": "example"]) != base)
        #expect(fingerprint(["HOME": "/home/example", "USER": "other"]) != base)
        #expect(fingerprint(["HOME": "/home/example"]) != fingerprint(["HOME": "/home/example", "USER": ""]))
    }

    @Test("a later version's plan is refused, and does not make other operations' tokens unusable")
    func laterVersionInTheIndex() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        // A field this build requires is renamed as well.
        try fixture.editIndex { text in
            let key = "\"resticExecutablePath\""
            #expect(text.contains(key))
            let later = text.replacingOccurrences(of: key, with: "\"renamedLater\"")
            return later.replacingOccurrences(
                of: "\"version\"\\s*:\\s*1", with: "\"version\" : 2", options: .regularExpression
            )
        }
        #expect(throws: PreviewTokenError.unknown) { try fixture.read(token.value) }
        // The index still works: a new token can be issued and read.
        let next = try fixture.issue()
        #expect(try fixture.read(next.value) == next)
        #expect(throws: PreviewTokenError.unknown) { try fixture.read(token.value) }
    }

    // MARK: - The index itself

    @Test("a damaged or shared index is a permanent fault that names the file and quotes nothing from it")
    func unusableIndex() throws {
        for shared in [false, true] {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let token = try fixture.issue()
            if shared {
                #expect(chmod(fixture.paths.previewTokensFile.path, 0o644) == 0)
            } else {
                try fixture.editIndex { String($0.dropLast(20)) }
            }
            do {
                _ = try fixture.read(token.value)
                Issue.record("an unusable index must not answer")
            } catch PreviewTokenError.storeUnusable(let reason) {
                #expect(reason.contains(fixture.paths.previewTokensFile.path))
                #expect(!reason.contains(token.value))
            }
        }
    }

    @Test("a token whose use could not be made durable is not reported as spent")
    func consumeFailsWhenTheIndexCannotBeSynced() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let token = try fixture.issue()
        DurableFile.$sync.withValue({ _ in errno = EIO; return -1 }) {
            do {
                try fixture.store.consumeRetention(token.value, expected: token)
                Issue.record("a use that is not on disk could be repeated after a power cut")
            } catch PreviewTokenError.storeUnusable {
                // Expected.
            } catch {
                Issue.record("unexpected \(error)")
            }
        }
    }
}
