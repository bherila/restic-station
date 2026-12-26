import Foundation
import Testing
@testable import ResticStationCore

/// #111: a mirror is pruned only on live evidence that it is caught up to its
/// primary. Every refusal here asserts the *absence* of any destructive argv
/// and of any prune record, whatever its status.
@Suite("Mirror evidence: live proof that a mirror is caught up (#111)")
struct MirrorEvidenceTests {

    private typealias T = BackupEngineTests

    private static let mirrorRepositoryId = String(repeating: "b", count: 64)

    private func seedMirrorWarning(_ env: T.Env) throws {
        let id = env.secondaries[0].id
        try env.paths.ensureDirectories()
        try env.stateStore.recordSecretAttention(SecretAttentionRecord(
            destId: id, setId: env.set.id, attention: .secretStoreUnusable,
            detail: "Invalid stored environment", detectedAt: T.t0.addingTimeInterval(-3600)
        ))
        try #require(env.stateStore.readSecretAttention(destId: id) != nil)
    }

    @Test("a retry keeps mirror attention when the password or stored environment cannot be verified",
          arguments: [true, false])
    func retryCredentialFailure(transient: Bool) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        try seedMirrorWarning(env)
        let warning = env.stateStore.readSecretAttention(destId: mirror.id)
        if transient {
            env.secrets.failPassword(for: mirror.id, with: .backendFailed("temporarily locked"))
        } else {
            // Capture succeeds. An unreadable subsequent environment must
            // prevent even the first inventory and keep the warning visible.
            env.secrets.failSecretEnv(for: mirror.id, afterReads: 1, with: .storeUnusable("Invalid stored environment"))
        }
        let retry = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        guard case .failed = retry else { Issue.record("expected credential refusal"); return }
        let current = env.stateStore.readSecretAttention(destId: mirror.id)
        #expect(current?.attention == .secretStoreUnusable)
        if transient { #expect(current == warning) }
        #expect(env.resticArgvs.isEmpty)
        #expect(env.indexEntries.isEmpty)
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        #expect(env.stateStore.readScheduleState() == nil)
        Self.expectNothingPruned(env)
    }

    @Test("a copy-only retry names missing snapshots and proves the result before marking it current",
          arguments: [true, false])
    func retryProof(caughtUp: Bool) async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        try seedMirrorWarning(env)
        try env.stateStore.updateRepoStatus(destId: mirror.id) { $0.missedCopyReason = "previous skip" }
        let before = try Self.proof(primary: env.primary, mirror: mirror,
                                    primaryListing: Self.two, mirrorListing: Self.mirrorOfOne)
        let after = try Self.proof(primary: env.primary, mirror: mirror,
                                   primaryListing: Self.two, mirrorListing: caughtUp ? Self.mirrorOfTwo : Self.mirrorOfOne)
        let copy = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(2)])
        env.fake.script = before + before + T.resticCall(copy, dest: mirror.id, from: env.primary.id) + after

        let result = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect((result == .copied) == caughtUp)
        #expect(env.stateStore.readSecretAttention(destId: mirror.id) == nil)
        #expect(env.resticArgvs.filter { $0.contains("copy") } == [[T.resticPath] + copy])
        #expect(env.indexEntries.map(\.kind) == [.copy])
        #expect(env.indexEntries.first?.status == (caughtUp ? .success : .warning))
        #expect(env.repoStatus(mirror)?.lastSyncedAt == (caughtUp ? T.t0 : nil))
        #expect(env.repoStatus(mirror)?.missedCopyReason == (caughtUp ? nil : "previous skip"))
        #expect(env.stateStore.readScheduleState()?.sets[T.setId]?.lastBackupStart == nil)
        Self.expectNothingPruned(env)
    }

    @Test("a retry cannot copy into a replaced repository or advance its sync time")
    func retryChangedRepository() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        let before = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfOne)
        let changed = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.two,
                                     mirrorListing: Self.mirrorOfOne, mirrorRepositoryId: Self.hash(99))
        env.fake.script = before + changed
        let result = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        guard case .failed = result else { Issue.record("expected a refusal"); return }
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
        #expect(env.entries(kind: .copy).first?.status == .failed)
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        Self.expectNothingPruned(env)
    }

    @Test("a verified current mirror needs neither another copy nor retention")
    func retryCurrent() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        try seedMirrorWarning(env)
        env.fake.script = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.one,
                                         mirrorListing: Self.mirrorOfOne)
        let result = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(result == .current)
        #expect(env.stateStore.readSecretAttention(destId: mirror.id) == nil)
        #expect(env.stateStore.readScheduleState() == nil)
        #expect(env.indexEntries.isEmpty)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
        #expect(env.repoStatus(mirror)?.lastSyncedAt == T.t0)
        Self.expectNothingPruned(env)
    }

    @Test("a retry rejects a primary target, stale configuration, pending purge or busy set before any copy")
    func retryGuards() async throws {
        let env = T.makeEnv(script: [], purgeExcludes: ["cache"], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        let primary = await env.engine.retryMirror(set: set, destinationId: env.primary.id) { set }
        let changed = await env.engine.retryMirror(set: set, destinationId: mirror.id) { nil }
        let pending = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(primary == .failed("Choose an enabled mirror of this set."))
        #expect(changed == .failed("The backup set changed. Reload the configuration before retrying."))
        #expect(pending == .failed("A purge is pending. Run a normal backup first."))
        try env.paths.ensureDirectories()
        let lock = FileLock(path: env.paths.setLockFile(setId: set.id))
        try #require(lock.acquire() == .acquired)
        defer { lock.release() }
        let busy = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(busy == .busy)
        #expect(env.indexEntries.isEmpty)
        #expect(env.resticArgvs.isEmpty)
        Self.expectNothingPruned(env)
    }

    @Test("a second timeout preserves the skipped reason and the previous successful sync")
    func retryTimeout() async throws {
        let url = "s3:https://storage.example.test/backup"
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true], firstMirrorURL: url)
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        let previous = T.t0.addingTimeInterval(-86400)
        try env.stateStore.updateRepoStatus(destId: mirror.id) { $0.lastSyncedAt = previous }
        let timeout = FakeProcessRunner.Expectation(argvPrefix: [T.resticPath, "-r", url, "cat", "config"], failure: .timeout)
        env.fake.script = T.resticCall(T.backupArgv(env.primary.repoURL), dest: T.primaryId,
                                      stdoutLines: T.backupStream()) + [timeout, timeout]
        _ = await env.engine.runSet(set, trigger: .scheduled)
        let retry = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(retry == .failed("Mirror copy skipped: connection timed out"))
        #expect(env.fake.script.isEmpty)
        #expect(env.entries(kind: .backup).map(\.status) == [.success])
        #expect(env.entries(kind: .copy).map(\.status) == [.skipped, .skipped])
        for entry in env.entries(kind: .copy) {
            #expect(ConsoleProblem.category(status: entry.status, summary: entry.errorSummary) == .destinationOffline)
        }
        try env.stateStore.updateRepoStatus(destId: mirror.id) { $0.record(probe: .reachable, at: T.t0) }
        #expect(env.repoStatus(mirror)?.lastError == nil)
        #expect(env.repoStatus(mirror)?.missedCopyReason == "Mirror copy skipped: connection timed out")
        #expect(env.repoStatus(mirror)?.lastSyncedAt == previous)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
    }

    @Test("a fatal probe never projects process diagnostics into skipped-copy history")
    func retryProbeDiagnostics() async throws {
        let url = "s3:https://storage.example.test/backup"
        let env = T.makeEnv(script: [], reachableSecondaries: [true], firstMirrorURL: url)
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        env.fake.script = T.resticCall(["-r", url, "cat", "config"], dest: mirror.id,
                                       stderr: "Fatal: synthetic diagnostic", exitCode: 1)
        let retry = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        let safe = "Mirror copy skipped: repository probe failed"
        #expect(retry == .failed(safe))
        #expect(env.repoStatus(mirror)?.missedCopyReason == safe)
        #expect(env.entries(kind: .copy).first?.errorSummary == safe)
    }

    @Test("a host filter matching no snapshots cannot claim a successful retry")
    func retryHostFilter() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["RESTIC_HOST": "another-machine"], for: mirror.id)
        env.fake.script = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.one,
                                         mirrorListing: Self.mirrorOfOne)
        let retry = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(retry == .failed("No primary snapshots are eligible. Check the repository and RESTIC_HOST."))
        #expect(env.repoStatus(mirror)?.lastSyncedAt == nil)
        #expect(!env.resticArgvs.contains { $0.contains("copy") })
    }

    @Test("the retry child and its evidence retain both environments across a transient edit")
    func retryCapturedEnvironments() async throws {
        // Change the store just after the initial inventories. The child
        // prepares its environment before the launch checks. Restore the
        // original values during those checks, before a fresh comparison.
        let store = Box<FakeSecretStore?>(nil)
        let spawns = Box(0)
        let env = T.makeEnv(script: [], reachableSecondaries: [true], onSpawn: { _ in
            spawns.value += 1
            if spawns.value == 6 || spawns.value == 7 {
                let value = spawns.value == 6 ? "transient" : "original"
                store.value?.store(secretEnv: ["SOURCE_SETTING": value], for: T.primaryId)
                store.value?.store(secretEnv: ["TARGET_SETTING": value], for: T.secondaryAId)
            }
        })
        defer { env.cleanUp() }
        store.value = env.secrets
        let set = env.set
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["SOURCE_SETTING": "original"], for: env.primary.id)
        env.secrets.store(secretEnv: ["TARGET_SETTING": "original"], for: mirror.id)
        let before = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.two,
                                    mirrorListing: Self.mirrorOfOne)
        let after = try Self.proof(primary: env.primary, mirror: mirror, primaryListing: Self.two,
                                   mirrorListing: Self.mirrorOfTwo)
        let copy = T.copyArgv(to: mirror.repoURL, from: env.primary.repoURL, snapshotIDs: [Self.hash(2)])
        env.fake.script = before + before + T.resticCall(copy, dest: mirror.id, from: env.primary.id) + after
        let result = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(result == .copied)
        let child = try #require(env.fake.invocations.first { $0.argv.contains("copy") })
        #expect(child.env?["SOURCE_SETTING"] == "original")
        #expect(child.env?["TARGET_SETTING"] == "original")
        let launchProof = env.fake.invocations.dropFirst(6).prefix(6)
        #expect(launchProof.allSatisfy {
            $0.env?["SOURCE_SETTING"] == "original" && $0.env?["TARGET_SETTING"] == "original"
        })
        #expect(env.fake.invocations.allSatisfy {
            $0.env?["SOURCE_SETTING"] != "transient" && $0.env?["TARGET_SETTING"] != "transient"
        })
    }

    @Test("a retry refuses a credential collision instead of changing accounts on copy")
    func retryConflictingEnvironments() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let set = env.set
        let mirror = env.secondaries[0]
        env.secrets.store(secretEnv: ["AWS_PROFILE": "first"], for: env.primary.id)
        env.secrets.store(secretEnv: ["AWS_PROFILE": "second"], for: mirror.id)
        let result = await env.engine.retryMirror(set: set, destinationId: mirror.id) { set }
        #expect(result == .failed("The primary and mirror require conflicting environment settings."))
        #expect(env.resticArgvs.isEmpty)
    }

    // MARK: - Fixtures

    /// One `restic snapshots --json` element. `content` picks the tree, so
    /// equal numbers mean equal content whatever the id says.
    private static func snapshot(
        id: Int,
        content: Int,
        time: String? = nil,
        original: Int? = nil,
        tags: [String]? = nil
    ) -> String {
        var fields = [
            "\"time\":\"\(time ?? "2026-07-12T02:3\(content).000000001Z")\"",
            "\"tree\":\"\(hash(content))\"",
            "\"paths\":[\"/Users/test/proj\"]",
            "\"hostname\":\"example-machine\"",
            "\"username\":\"test\"",
            "\"id\":\"\(hash(id))\"",
            "\"short_id\":\"\(hash(id).prefix(8))\"",
        ]
        if let original { fields.append("\"original\":\"\(hash(original))\"") }
        if let tags { fields.append("\"tags\":[" + tags.map { "\"\($0)\"" }.joined(separator: ",") + "]") }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func hash(_ number: Int) -> String {
        let hex = String(number, radix: 16)
        return String(repeating: "0", count: 64 - hex.count) + hex
    }

    private static func listing(_ snapshots: [String]) -> String {
        "[" + snapshots.joined(separator: ",") + "]"
    }

    private static func ids(_ listing: String) throws -> [String] {
        try JSONDecoder().decode([SnapshotRecord].self, from: Data(listing.utf8)).map(\.id)
    }

    /// The three reads of one repository, in order. `stored` overrides the
    /// names in its storage, for a listing that disagrees with them.
    private static func reads(
        _ destination: Destination,
        repositoryId: String,
        listing: String,
        stored: [String]? = nil
    ) throws -> [FakeProcessRunner.Expectation] {
        T.repositoryConfigCall(destination.repoURL, dest: destination.id, repositoryId: repositoryId)
            + T.resticCall(
                ["-r", destination.repoURL, "list", "snapshots"],
                dest: destination.id,
                stdoutLines: try stored ?? ids(listing)
            )
            + T.resticCall(
                ["-r", destination.repoURL, "snapshots", "--json"], dest: destination.id, stdoutLines: [listing]
            )
    }

    /// The six reads of one proof, primary first.
    private static func proof(
        primary: Destination,
        mirror: Destination,
        primaryListing: String,
        mirrorListing: String,
        primaryStored: [String]? = nil,
        mirrorStored: [String]? = nil,
        mirrorRepositoryId: String = mirrorRepositoryId
    ) throws -> [FakeProcessRunner.Expectation] {
        try reads(primary, repositoryId: T.repositoryId, listing: primaryListing, stored: primaryStored)
            + reads(mirror, repositoryId: mirrorRepositoryId, listing: mirrorListing, stored: mirrorStored)
    }

    private static let one = listing([snapshot(id: 1, content: 1)])
    private static let two = listing([snapshot(id: 1, content: 1), snapshot(id: 2, content: 2)])
    private static let mirrorOfOne = listing([snapshot(id: 11, content: 1, original: 1)])
    private static let mirrorOfTwo = listing([
        snapshot(id: 11, content: 1, original: 1), snapshot(id: 12, content: 2, original: 2),
    ])

    private static func isDestructive(_ argv: [String]) -> Bool {
        if argv.contains("--dry-run") { return false }
        return argv.contains { $0 == "forget" || $0 == "rewrite" || $0.contains("prune") }
    }

    private static func expectNothingPruned(_ env: T.Env, _ where_: SourceLocation = #_sourceLocation) {
        let destructive = env.fake.invocations.map(\.argv).filter(isDestructive)
        #expect(destructive.isEmpty, "no destructive command may be launched", sourceLocation: where_)
        #expect(env.entries(kind: .prune).isEmpty, "no prune record of any status", sourceLocation: where_)
        #expect(env.stateStore.readCurrentRun(setId: T.setId) == nil, sourceLocation: where_)
    }

    // MARK: - The rule

    private static func refusal(
        primary: [String],
        mirror: [String],
        mirrorId: String = mirrorRepositoryId
    ) throws -> MirrorRefusal? {
        func evidence(_ id: String, _ snapshots: [String]) throws -> RepositoryEvidence {
            RepositoryEvidence(
                repositoryId: id,
                snapshots: try JSONDecoder().decode([SnapshotRecord].self, from: Data(listing(snapshots).utf8))
            )
        }
        return RepositoryEvidence.refusal(
            primary: try evidence(T.repositoryId, primary), mirror: try evidence(mirrorId, mirror)
        )
    }

    @Test("a mirror holding every primary snapshot is caught up, extras and duplicates included")
    func supersetIsCurrent() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 2, content: 2)],
            mirror: [
                Self.snapshot(id: 9, content: 9),
                Self.snapshot(id: 12, content: 2, original: 2),
                Self.snapshot(id: 13, content: 2, original: 2),
            ]
        ) == nil)
    }

    @Test("a mirror lacking one primary snapshot is behind, however many it holds")
    func missingSnapshotIsBehind() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1), Self.snapshot(id: 2, content: 2)],
            mirror: [
                Self.snapshot(id: 11, content: 1, original: 1),
                Self.snapshot(id: 18, content: 8), Self.snapshot(id: 19, content: 9),
            ]
        ) == .behind(missing: 1, total: 2))
    }

    /// Real restic, after `rewrite --forget` on the primary only: both
    /// snapshots carry `original` = the first id, and the contents differ.
    @Test("sharing an `original` with a rewritten primary snapshot is not being caught up")
    func sharedOriginalWithDifferentContentIsBehind() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 5, content: 2, time: "2026-07-12T02:30:00Z", original: 1)],
            mirror: [Self.snapshot(id: 11, content: 1, time: "2026-07-12T02:30:00Z", original: 1)]
        ) == .behind(missing: 1, total: 1))
    }

    /// Real restic, after the same purge on each repository separately: the
    /// content agrees and the two `original`s have nothing in common.
    @Test("separately purged repositories agree by content, not by `original`")
    func separatelyRewrittenIsCurrent() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 5, content: 2, original: 1)],
            mirror: [Self.snapshot(id: 15, content: 2, original: 11)]
        ) == nil)
    }

    @Test("a tag or a nanosecond of difference is a different snapshot, as `restic copy` judges it")
    func metadataMustAgree() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1, tags: ["keep"])],
            mirror: [Self.snapshot(id: 11, content: 1, original: 1)]
        ) == .behind(missing: 1, total: 1))
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1, time: "2026-07-12T02:30:00.000000001Z")],
            mirror: [Self.snapshot(id: 11, content: 1, time: "2026-07-12T02:30:00.000000002Z")]
        ) == .behind(missing: 1, total: 1))
    }

    @Test("every other field `restic copy` compares must agree too", arguments: [
        ("\"hostname\":\"example-machine\"", "\"hostname\":\"other-machine\""),
        ("\"username\":\"test\"", "\"username\":\"other\""),
        ("\"username\":\"test\"", "\"username\":\"test\",\"uid\":501"),
        ("\"username\":\"test\"", "\"username\":\"test\",\"gid\":20"),
        ("\"paths\":[\"/Users/test/proj\"]", "\"paths\":[\"/Users/test/other\"]"),
        ("\"username\":\"test\"", "\"username\":\"test\",\"excludes\":[\"*.tmp\"]"),
    ])
    func everyFieldMustAgree(field: String, changed: String) throws {
        let same = Self.snapshot(id: 11, content: 1, original: 1)
        let different = same.replacingOccurrences(of: field, with: changed)
        #expect(different != same)
        #expect(try Self.refusal(primary: [Self.snapshot(id: 1, content: 1)], mirror: [same]) == nil)
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1)], mirror: [different]
        ) == .behind(missing: 1, total: 1))
    }

    @Test("tag order does not matter, because `restic copy` would not copy the snapshot again")
    func tagOrderIsIgnored() throws {
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1, tags: ["a", "b"])],
            mirror: [Self.snapshot(id: 11, content: 1, tags: ["b", "a"])]
        ) == nil)
    }

    @Test("an empty primary, or one repository under two paths, proves nothing")
    func vacuousComparisonsRefuse() throws {
        #expect(try Self.refusal(primary: [], mirror: []) == .primaryHasNoSnapshots)
        #expect(try Self.refusal(
            primary: [], mirror: [Self.snapshot(id: 11, content: 1)]
        ) == .primaryHasNoSnapshots)
        #expect(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1)],
            mirror: [Self.snapshot(id: 1, content: 1)],
            mirrorId: T.repositoryId
        ) == .sameRepository)
    }

    @Test("a snapshot without a complete id or tree fails the whole listing", arguments: ["id", "tree"])
    func malformedSnapshotFailsTheListing(field: String) throws {
        let good = Self.snapshot(id: 1, content: 2)
        let value = field == "id" ? Self.hash(1) : Self.hash(2)
        for bad in [
            good.replacingOccurrences(of: "\"\(field)\":\"\(value)\"", with: "\"\(field)\":\"abc123\""),
            good.replacingOccurrences(of: "\"\(field)\":\"\(value)\",", with: ""),
        ] {
            #expect(bad != good)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode([SnapshotRecord].self, from: Data(Self.listing([bad]).utf8))
            }
        }
    }

    // MARK: - Reclaim: the acceptance cases

    /// The issue's sequence. Both synced at t=100; the clock went back; a new
    /// primary backup landed at t=50 with the mirror offline. The recorded
    /// times still call the mirror the newer of the two.
    @Test("a rolled-back clock refuses, for the preview and for the apply", arguments: [true, false])
    func rolledBackClockRefuses(dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        _ = try env.stateStore.updateRepoStatus(destId: mirror.id) {
            $0.lastSyncedAt = T.t0.addingTimeInterval(100)
        }
        try env.stateStore.updateRepoStatus(destId: env.primary.id) {
            $0.lastSyncedAt = T.t0.addingTimeInterval(50)
        }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfOne
        )
        let fingerprint = mirror.pruneConfirmationFingerprint(secretEnv: [:])
        let token = try PreviewTokenStore(paths: env.paths).issueMaintenancePrune(
            machineId: env.machineId, setId: env.set.id, destinationId: mirror.id,
            effectiveDestinationFingerprint: fingerprint
        )

        let result = await env.engine.runPruneRepository(
            set: env.set,
            destination: mirror,
            authorization: dryRun ? nil : MaintenancePruneAuthorization(
                token: token, machineId: env.machineId, effectiveDestinationFingerprint: fingerprint
            ),
            dryRun: dryRun
        )

        #expect(result == .skipped(.staleMirror(.behind(missing: 1, total: 2))))
        #expect(env.fake.script.isEmpty, "both repositories were read")
        #expect(!env.resticArgvs.contains { $0.contains("prune") }, "not even the dry-run prune")
        Self.expectNothingPruned(env)
        #expect(try PreviewTokenStore(paths: env.paths).token(token).value == token, "the binding is not spent")
    }

    /// The other direction: a copied or lost state directory must not block a
    /// mirror that is caught up, and must not be what admits it either.
    @Test("a caught-up mirror is reclaimed whatever the recorded sync times say", arguments: [true, false])
    func timestampsDoNotDecide(dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        _ = try env.stateStore.updateRepoStatus(destId: env.primary.id) { $0.lastSyncedAt = T.t0 }
        let prune = ["-r", mirror.repoURL, "prune"] + (dryRun ? ["--dry-run"] : [])
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + T.resticCall(prune, dest: mirror.id)

        let result = await env.engine.runPruneRepository(set: env.set, destination: mirror, dryRun: dryRun)

        #expect(result == .completed(.success))
        #expect(env.resticArgvs.last == [T.resticPath] + prune)
        #expect(env.entries(kind: .prune).count == (dryRun ? 0 : 1))
    }

    @Test("the evidence is read while the set lock is held")
    func evidenceIsReadUnderTheLock() async throws {
        let paths = Box<AppPaths?>(nil)
        let observed = Box<[LockAcquireResult]>([])
        let env = T.makeEnv(
            script: [], retention: nil, reachableSecondaries: [true],
            onSpawn: { _ in
                guard let paths = paths.value else { return }
                let probe = FileLock(path: paths.setLockFile(setId: T.setId))
                observed.value.append(probe.acquire())
                probe.release()
            }
        )
        paths.value = env.paths
        defer { env.cleanUp() }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.two, mirrorListing: Self.mirrorOfOne
        )

        _ = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        #expect(observed.value.count == 6)
        #expect(observed.value.allSatisfy { $0 == .busy })
    }

    @Test("the mirror check follows the configured role, not the caller's copy of the destination")
    func callerCannotClaimAMirrorIsPrimary() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        var claimed = env.secondaries[0]
        claimed.isPrimary = true
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: claimed, primaryListing: Self.two, mirrorListing: Self.mirrorOfOne
        )

        let result = await env.engine.runPruneRepository(set: env.set, destination: claimed)

        #expect(result == .skipped(.staleMirror(.behind(missing: 1, total: 2))))
        Self.expectNothingPruned(env)
    }

    // MARK: - Reclaim: evidence that cannot be had

    @Test("an empty primary refuses", arguments: [true, false])
    func emptyPrimaryRefuses(dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0], primaryListing: "[]", mirrorListing: Self.mirrorOfOne
        )

        let result = await env.engine.runPruneRepository(
            set: env.set, destination: env.secondaries[0], dryRun: dryRun
        )

        #expect(result == .skipped(.staleMirror(.primaryHasNoSnapshots)))
        Self.expectNothingPruned(env)
    }

    @Test("a mirror that is the primary's own repository refuses")
    func sameRepositoryRefuses() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.one, mirrorListing: Self.one, mirrorRepositoryId: T.repositoryId
        )

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        #expect(result == .skipped(.staleMirror(.sameRepository)))
        Self.expectNothingPruned(env)
    }

    /// restic 0.19.1 exits 0 here, with the snapshot missing from its JSON
    /// and one "Ignoring …" line on stderr. In the primary's case the mirror
    /// lacks exactly that snapshot, and the JSON alone would prove it current.
    @Test("a snapshot restic could not read refuses instead of vanishing", arguments: [true, false])
    func unreadableSnapshotRefuses(inPrimary: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.one, mirrorListing: Self.mirrorOfOne,
            primaryStored: inPrimary ? Self.ids(Self.two) : nil,
            mirrorStored: inPrimary ? nil : Self.ids(Self.mirrorOfTwo)
        )

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        guard case .skipped(.mirrorUnverified(.unreadableOutput(let destinationId, let reason))) = result else {
            Issue.record("expected an unreadable repository, got \(result)")
            return
        }
        #expect(destinationId == (inPrimary ? T.primaryId : env.secondaries[0].id))
        #expect(reason.contains("1 of the repository's 2 snapshots"))
        Self.expectNothingPruned(env)
    }

    @Test("a snapshot that appears between the two lists refuses", arguments: [true, false])
    func changingRepositoryRefuses(inPrimary: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo,
            primaryStored: inPrimary ? Self.ids(Self.one) : nil,
            mirrorStored: inPrimary ? nil : Self.ids(Self.mirrorOfOne)
        )

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        guard case .skipped(.mirrorUnverified(.unreadableOutput(_, let reason))) = result else {
            Issue.record("expected a changed repository, got \(result)")
            return
        }
        #expect(reason.contains("changed while"))
        Self.expectNothingPruned(env)
    }

    /// Which of the six reads breaks, and how. Each must refuse and name the
    /// repository that broke.
    @Test("any read that fails or cannot be parsed refuses", arguments: 0..<6, ["garbage", "fails", "cut", "blank"])
    func unusableReadRefuses(step: Int, fault: String) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        var script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        )
        let original = script[step]
        script[step] = FakeProcessRunner.Expectation(
            argvPrefix: original.argvPrefix,
            stdoutLines: fault == "garbage" ? ["{\"id\":\"abc\"}"] : fault == "blank" ? [] : original.stdoutLines,
            exitCode: fault == "fails" ? 1 : 0,
            outputComplete: fault != "cut"
        )
        env.fake.script = script

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        guard case .skipped(.mirrorUnverified(let error)) = result else {
            Issue.record("step \(step), \(fault): expected .mirrorUnverified, got \(result)")
            return
        }
        #expect(error.destinationId == (step < 3 ? T.primaryId : env.secondaries[0].id))
        Self.expectNothingPruned(env)
    }

    @Test("a warning on stderr is neither evidence nor an obstacle")
    func stderrNoiseIsIgnored() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ).map {
            FakeProcessRunner.Expectation(
                argvPrefix: $0.argvPrefix, stdoutLines: $0.stdoutLines, stderr: "[warning] {host key} added\n"
            )
        } + T.resticCall(["-r", mirror.repoURL, "prune"], dest: mirror.id)

        #expect(await env.engine.runPruneRepository(set: env.set, destination: mirror) == .completed(.success))
    }

    @Test("an unreachable primary refuses, and says it is the primary that is offline", arguments: [true, false])
    func offlinePrimaryRefuses(dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, primaryReachable: false, reachableSecondaries: [true])
        defer { env.cleanUp() }

        let result = await env.engine.runPruneRepository(
            set: env.set, destination: env.secondaries[0], dryRun: dryRun
        )

        guard case .skipped(.mirrorUnverified(.offline(let destinationId, _))) = result else {
            Issue.record("expected the primary to be reported offline, got \(result)")
            return
        }
        #expect(destinationId == T.primaryId)
        #expect(env.fake.invocations.isEmpty)
        Self.expectNothingPruned(env)
    }

    @Test("an unplugged mirror still reads as offline, not as unverified")
    func offlineMirrorKeepsItsAnswer() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [false])
        defer { env.cleanUp() }

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        guard case .failed(.offline) = result else {
            Issue.record("expected .failed(.offline), got \(result)")
            return
        }
        #expect(env.fake.invocations.isEmpty)
    }

    @Test("the primary's secret problem keeps its own classification, and names the primary")
    func primarySecretRefusals() async throws {
        let cases: [(SecretStoreError, DestinationAttention?)] = [
            (.itemNotFound, .secretNotConfigured),
            (.storeUnusable("mode is 0644"), .secretStoreUnusable),
            (.backendFailed("locked"), nil),
        ]
        for (failure, expected) in cases {
            let env = T.makeEnv(
                secretsUnavailableFor: [T.primaryId], secretFailure: failure, script: [], retention: nil,
                reachableSecondaries: [true]
            )
            defer { env.cleanUp() }
            // Answered before the lock: a running backup must not hide it.
            try FileManager.default.createDirectory(at: env.paths.locksDir, withIntermediateDirectories: true)
            let held = FileLock(path: env.paths.setLockFile(setId: T.setId))
            #expect(held.acquire() == .acquired)
            defer { held.release() }

            let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

            switch (result, expected) {
            case (.skipped(.mirrorUnverified(.attention(let attention, let destinationId, _))), .some(let expected)):
                #expect(attention == expected)
                #expect(destinationId == T.primaryId)
            case (.skipped(.mirrorUnverified(.secretUnavailable(let destinationId, _))), .none):
                #expect(destinationId == T.primaryId)
            default:
                Issue.record("\(failure): unexpected \(result)")
            }
            #expect(env.stateStore.readSecretAttention(destId: T.primaryId)?.attention == expected)
            #expect(env.fake.invocations.isEmpty)
            Self.expectNothingPruned(env)
        }
    }

    @Test("reclaiming the primary itself reads nothing extra")
    func primaryNeedsNoEvidence() async throws {
        let env = T.makeEnv(script: [], retention: nil)
        defer { env.cleanUp() }
        env.fake.script = T.resticCall(["-r", env.primary.repoURL, "prune"], dest: T.primaryId)

        #expect(await env.engine.runPruneRepository(set: env.set, destination: env.primary) == .completed(.success))
        #expect(env.resticArgvs.count == 1)
    }

    @Test("a restic replaced while the evidence is being read never gets to answer or to prune")
    func evidenceIsPinnedToTheAuthorizedExecutable() async throws {
        let binary = FileManager.default.temporaryDirectory
            .appendingPathComponent("restic-station-mirror-evidence-\(UUID().uuidString)")
        try Data("authorized restic".utf8).write(to: binary)
        defer { try? FileManager.default.removeItem(at: binary) }
        let env = T.makeEnv(
            script: [], retention: nil, reachableSecondaries: [true],
            onSpawn: { argv in
                if argv.contains("list") { try? Data("replaced restic".utf8).write(to: binary) }
            },
            resticPath: binary.path
        )
        defer { env.cleanUp() }
        let executable = try env.requireResticExecutable()
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: env.secondaries[0],
            primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ).map {
            FakeProcessRunner.Expectation(
                argvPrefix: [binary.path] + $0.argvPrefix.dropFirst(), stdoutLines: $0.stdoutLines
            )
        }

        let result = await env.engine.runPruneRepository(
            set: env.set, destination: env.secondaries[0],
            resticExecutablePath: executable.path, resticExecutableIdentity: executable.identity
        )

        guard case .skipped(.mirrorUnverified(.resticDidNotRun)) = result else {
            Issue.record("expected the replaced executable to be refused, got \(result)")
            return
        }
        #expect(env.resticArgvs.count == 2, "nothing is launched after the swap")
        Self.expectNothingPruned(env)
    }

    @Test("the evidence is read with the authorized executable, not the configured one")
    func evidenceUsesTheAuthorizedPath() async throws {
        let binary = FileManager.default.temporaryDirectory
            .appendingPathComponent("restic-station-mirror-evidence-\(UUID().uuidString)")
        try Data("authorized restic".utf8).write(to: binary)
        defer { try? FileManager.default.removeItem(at: binary) }
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        env.fake.script = try (Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + T.resticCall(["-r", mirror.repoURL, "prune"], dest: mirror.id)).map {
            FakeProcessRunner.Expectation(
                argvPrefix: [binary.path] + $0.argvPrefix.dropFirst(), stdoutLines: $0.stdoutLines
            )
        }

        let result = await env.engine.runPruneRepository(
            set: env.set, destination: mirror, resticExecutablePath: binary.path
        )

        #expect(result == .completed(.success))
        #expect(env.fake.script.isEmpty)
    }

    /// Two S3 repositories use the same variable names. Reading one side with
    /// the other's credentials would at best fail and at worst read another
    /// account's repository.
    @Test("each repository is read with its own credentials, the mirror's as the caller supplied them")
    func credentialsStayWithTheirRepository() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let key = "AWS_SECRET_ACCESS_KEY"
        env.secrets.store(secretEnv: [key: "primary"], for: T.primaryId)
        env.secrets.store(secretEnv: [key: "mirror-now-in-the-store"], for: env.secondaries[0].id)
        var set = env.set
        set.destinations[0].nonSecretEnv = ["AWS_DEFAULT_REGION": "primary", "RESTIC_HOST": "one-machine"]
        set.destinations[1].nonSecretEnv = ["AWS_DEFAULT_REGION": "mirror", "RESTIC_HOST": "one-machine"]
        let mirror = set.destinations[1]
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + T.resticCall(["-r", mirror.repoURL, "prune"], dest: mirror.id)

        let result = await env.engine.runPruneRepository(
            set: set, destination: mirror, destinationSecretEnv: [key: "mirror-authorized"]
        )

        #expect(result == .completed(.success))
        let environments = env.fake.invocations.map { $0.env ?? [:] }
        #expect(environments.map { $0[key] }
            == Array(repeating: "primary", count: 3) + Array(repeating: "mirror-authorized", count: 4))
        #expect(environments.map { $0["AWS_DEFAULT_REGION"] }
            == Array(repeating: "primary", count: 3) + Array(repeating: "mirror", count: 4))
        // restic would list only that machine's snapshots.
        #expect(environments.prefix(6).allSatisfy { $0["RESTIC_HOST"] == nil })
    }

    @Test("a repository id that is not a complete hash refuses", arguments: [true, false])
    func incompleteRepositoryIdRefuses(inPrimary: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        env.fake.script = try Self.reads(
            env.primary, repositoryId: inPrimary ? "abc" : T.repositoryId, listing: Self.two
        ) + Self.reads(
            env.secondaries[0], repositoryId: inPrimary ? Self.mirrorRepositoryId : "abc", listing: Self.mirrorOfTwo
        )

        let result = await env.engine.runPruneRepository(set: env.set, destination: env.secondaries[0])

        guard case .skipped(.mirrorUnverified(.unreadableOutput(let destinationId, _))) = result else {
            Issue.record("expected an unreadable id, got \(result)")
            return
        }
        #expect(destinationId == (inPrimary ? T.primaryId : env.secondaries[0].id))
        Self.expectNothingPruned(env)
    }

    // MARK: - Reclaim: remote maintenance

    /// A mirror pruned over ssh, at `remoteRepoPath` when that is set.
    private static func remoteMirror(_ env: T.Env, remoteRepoPath: String? = nil) -> (set: BackupSet, mirror: Destination) {
        var mirror = env.secondaries[0]
        mirror.repoURL = "sftp:backup@example:/srv/repo"
        mirror.remoteMaintenance = RemoteMaintenance(
            enabled: true, remoteRepoPath: remoteRepoPath, remoteResticPath: "/opt/restic"
        )
        var set = env.set
        set.destinations[1] = mirror
        return (set, mirror)
    }

    private static let remoteVersion = FakeProcessRunner.Expectation(
        argvPrefix: RemoteResticCommand.version(sshTarget: "backup@example", resticPath: "/opt/restic").argv,
        stdoutLines: ["{\"version\":\"0.19.1\"}"]
    )

    private static func remoteIdentity(
        _ path: String = "/srv/repo",
        stdoutLines: [String] = ["{\"version\":2,\"id\":\"\(mirrorRepositoryId)\",\"chunker_polynomial\":\"3e\"}"],
        exitCode: Int32 = 0,
        failure: ProcessRunnerError? = nil,
        outputComplete: Bool = true
    ) -> FakeProcessRunner.Expectation {
        .init(
            argvPrefix: RemoteResticCommand.catConfig(
                sshTarget: "backup@example", resticPath: "/opt/restic", repoPath: path
            ).passwordStdinArgv,
            stdoutLines: stdoutLines, exitCode: exitCode, failure: failure, outputComplete: outputComplete
        )
    }

    private static func remoteList(
        _ path: String = "/srv/repo",
        stdoutLines: [String],
        exitCode: Int32 = 0,
        failure: ProcessRunnerError? = nil,
        outputComplete: Bool = true
    ) -> FakeProcessRunner.Expectation {
        .init(
            argvPrefix: RemoteResticCommand.listSnapshotIDs(
                sshTarget: "backup@example", resticPath: "/opt/restic", repoPath: path
            ).passwordStdinArgv,
            stdoutLines: stdoutLines, exitCode: exitCode, failure: failure, outputComplete: outputComplete
        )
    }

    private static func remotePrune(dryRun: Bool) -> FakeProcessRunner.Expectation {
        .init(argvPrefix: RemoteResticCommand(
            sshTarget: "backup@example", resticPath: "/opt/restic", repoPath: "/srv/repo", dryRun: dryRun
        ).passwordStdinArgv)
    }

    @Test("remote maintenance on a mirror passes the same check before ssh is started", arguments: [true, false])
    func remoteMirrorIsChecked(dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (set, mirror) = Self.remoteMirror(env)
        func ssh() -> [(argv: [String], env: [String: String]?, stdin: Data?)] {
            env.fake.invocations.filter { $0.argv.first == "/usr/bin/ssh" }
        }

        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfOne
        )
        #expect(await env.engine.runPruneRepository(set: set, destination: mirror, dryRun: dryRun)
            == .skipped(.staleMirror(.behind(missing: 1, total: 2))))
        #expect(ssh().isEmpty)
        Self.expectNothingPruned(env)

        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + [
            Self.remoteVersion, Self.remoteIdentity(),
            // Storage lists files in no particular order.
            Self.remoteList(stdoutLines: try Self.ids(Self.mirrorOfTwo).reversed()),
            Self.remotePrune(dryRun: dryRun),
        ]
        #expect(await env.engine.runPruneRepository(set: set, destination: mirror, dryRun: dryRun)
            == .completed(.success))
        #expect(env.fake.script.isEmpty)
        #expect(ssh().map(\.stdin) == [nil] + Array(repeating: Data("repo-password\n".utf8), count: 3))
        #expect(!env.fake.invocations.contains { $0.argv.contains { $0.contains("repo-password") } })
        // Both reads hold the set lock, so they must be bounded; a prune
        // must not be.
        #expect(env.fake.timeouts.suffix(3) == [30, 30, nil])
        #expect(!env.resticArgvs.contains { $0.contains("prune") }, "no local fallback")
    }

    /// What `remoteRepoPath`, a setting of its own, can lead to instead of
    /// the mirror. A copy of the mirror's files keeps the repository's id, so
    /// an old one differs only in its snapshots.
    enum WrongRemote: CaseIterable, Sendable {
        case unrelatedRepository, staleCopy, newerCopy, divergedCopy, emptiedCopy
    }

    @Test("remote maintenance that reaches another repository, or a copy with other snapshots, refuses",
          arguments: WrongRemote.allCases, [true, false])
    func remoteRepositoryMustBeTheOneCompared(remote: WrongRemote, dryRun: Bool) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let path = "/srv/old-copy"
        let (set, mirror) = Self.remoteMirror(env, remoteRepoPath: path)
        let held = try Self.ids(Self.mirrorOfTwo)
        let answers: [FakeProcessRunner.Expectation] = switch remote {
        case .unrelatedRepository:
            [Self.remoteIdentity(path, stdoutLines: [
                "{\"version\":2,\"id\":\"\(String(repeating: "c", count: 64))\"}",
            ])]
        case .staleCopy: [Self.remoteIdentity(path), Self.remoteList(path, stdoutLines: [held[0]])]
        case .newerCopy: [Self.remoteIdentity(path), Self.remoteList(path, stdoutLines: held + [Self.hash(13)])]
        case .divergedCopy: [Self.remoteIdentity(path), Self.remoteList(path, stdoutLines: [held[0], Self.hash(13)])]
        case .emptiedCopy: [Self.remoteIdentity(path), Self.remoteList(path, stdoutLines: [])]
        }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + [Self.remoteVersion] + answers
        let fingerprint = mirror.pruneConfirmationFingerprint(secretEnv: [:])
        let token = try PreviewTokenStore(paths: env.paths).issueMaintenancePrune(
            machineId: env.machineId, setId: set.id, destinationId: mirror.id,
            effectiveDestinationFingerprint: fingerprint
        )

        let result = await env.engine.runPruneRepository(
            set: set, destination: mirror,
            authorization: dryRun ? nil : MaintenancePruneAuthorization(
                token: token, machineId: env.machineId, effectiveDestinationFingerprint: fingerprint
            ),
            dryRun: dryRun
        )

        let refusal: MirrorRefusal = remote == .unrelatedRepository ? .remoteRepositoryDiffers : .remoteSnapshotsDiffer
        #expect(result == .skipped(.staleMirror(refusal)))
        let message = refusal.message(mirrorLabel: mirror.label)
        #expect(message.contains("SSH target"))
        #expect(CLIFailure.bounded(message) == message, "the advice must survive the message limit")
        #expect(env.fake.script.isEmpty)
        #expect(!env.fake.invocations.contains { $0.argv.contains("'prune'") }, "not even the dry-run prune")
        Self.expectNothingPruned(env)
        #expect(try PreviewTokenStore(paths: env.paths).token(token).value == token, "the binding is not spent")
    }

    /// Each fault in each of the two remote reads.
    @Test("a remote repository that cannot be read refuses", arguments: [true, false], [
        "wrong password", "no repository", "ssh failed", "locked", "garbage", "short id", "cut", "timeout",
    ])
    func unreadableRemoteRepositoryRefuses(inList: Bool, fault: String) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (set, mirror) = Self.remoteMirror(env)
        let held = try Self.ids(Self.mirrorOfTwo)
        func read(
            _ lines: [String]? = nil, exitCode: Int32 = 0, failure: ProcessRunnerError? = nil, complete: Bool = true
        ) -> [FakeProcessRunner.Expectation] {
            guard inList else {
                let identity = lines.map {
                    Self.remoteIdentity(stdoutLines: $0, exitCode: exitCode, failure: failure, outputComplete: complete)
                } ?? Self.remoteIdentity(exitCode: exitCode, failure: failure, outputComplete: complete)
                return [identity]
            }
            return [Self.remoteIdentity(), Self.remoteList(
                stdoutLines: lines ?? held, exitCode: exitCode, failure: failure, outputComplete: complete
            )]
        }
        let (answers, code): ([FakeProcessRunner.Expectation], CLIErrorCode) = switch fault {
        case "wrong password": (read([], exitCode: 12), .resticFailed)
        case "no repository": (read([], exitCode: 10), .resticFailed)
        case "ssh failed": (read([], exitCode: 255), .resticFailed)
        case "locked": (read([], exitCode: 11), .repositoryLocked)
        case "garbage": (read(["Welcome to example"]), .internalError)
        case "short id": (read(inList ? held + ["bbbb"] : ["{\"version\":2,\"id\":\"bbbb\"}"]), .internalError)
        // Everything arrived, but nothing says so.
        case "cut": (read(complete: false), .internalError)
        default: (read(failure: .timeout), .operationTimedOut)
        }
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + [Self.remoteVersion] + answers

        let result = await env.engine.runPruneRepository(set: set, destination: mirror)

        guard case .skipped(.mirrorUnverified(let error)) = result else {
            Issue.record("\(fault): expected .mirrorUnverified, got \(result)")
            return
        }
        #expect(error.destinationId == mirror.id)
        let failure = CLIFailure.classifyMirrorCheck(error, set: set, mirror: mirror)
        #expect(failure.code == code)
        #expect(!failure.message.contains("exit code 0"))
        if fault == "cut" { #expect(failure.message.contains("cut off before its end")) }
        #expect(env.fake.script.isEmpty)
        Self.expectNothingPruned(env)
    }

    enum IdentityRead: CaseIterable, Sendable { case primary, mirror, remote }

    @Test("a blank or unreadable repository configuration refuses with a plain reason",
          arguments: IdentityRead.allCases, [[], ["Welcome to example"], ["{\"version\":2}"]])
    func unreadableIdentityIsExplained(in read: IdentityRead, stdoutLines: [String]) async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (set, mirror) = Self.remoteMirror(env)
        func local(_ destination: Destination) -> [FakeProcessRunner.Expectation] {
            T.resticCall(
                ["-r", destination.repoURL, "cat", "config"], dest: destination.id, stdoutLines: stdoutLines
            )
        }
        env.fake.script = switch read {
        case .primary: local(env.primary)
        case .mirror: try Self.reads(env.primary, repositoryId: T.repositoryId, listing: Self.two) + local(mirror)
        case .remote: try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: Self.mirrorOfTwo
        ) + [Self.remoteVersion, Self.remoteIdentity(stdoutLines: stdoutLines)]
        }

        let result = await env.engine.runPruneRepository(set: set, destination: mirror)

        let reason = "the output of \"cat config\" is not a repository configuration"
        #expect(result == .skipped(.mirrorUnverified(.unreadableOutput(
            destinationId: read == .primary ? T.primaryId : mirror.id,
            reason: read == .remote ? "on the maintenance host, " + reason : reason
        ))))
        #expect(env.fake.script.isEmpty)
        Self.expectNothingPruned(env)
    }

    /// The local reads use the mirror's stored environment even though the
    /// remote prune does not, so its failure is answered like any other
    /// secret refusal: before the lock.
    @Test("a remote mirror's unreadable secret environment refuses before the lock")
    func remoteMirrorNeedsItsEnvironment() async throws {
        let env = T.makeEnv(script: [], retention: nil, reachableSecondaries: [true])
        defer { env.cleanUp() }
        let (set, mirror) = Self.remoteMirror(env)
        env.secrets.failSecretEnv(for: mirror.id, with: .storeUnusable("mode is 0644"))
        try FileManager.default.createDirectory(at: env.paths.locksDir, withIntermediateDirectories: true)
        let held = FileLock(path: env.paths.setLockFile(setId: T.setId))
        #expect(held.acquire() == .acquired)
        defer { held.release() }

        let result = await env.engine.runPruneRepository(set: set, destination: mirror)

        guard case .skipped(.secretRefused(let attention, _)) = result else {
            Issue.record("expected the mirror's secret refusal, got \(result)")
            return
        }
        #expect(attention == .secretStoreUnusable)
        #expect(env.fake.invocations.isEmpty)
        Self.expectNothingPruned(env)
    }

    // MARK: - After retention

    /// Mirrors go first, so a request that dies before the primary leaves
    /// the primary holding what the mirror already dropped. The next check
    /// must refuse, and say so without claiming a copy was missed.
    @Test("retention: a mirror pruned before its primary reads as behind until the primary follows")
    func interruptedRetentionLeavesTheMirrorBehind() async throws {
        let env = T.makeEnv(script: [], reachableSecondaries: [true])
        defer { env.cleanUp() }
        let mirror = env.secondaries[0]
        // The mirror's forget dropped content 1; the primary's never ran.
        let mirrorAfter = Self.listing([Self.snapshot(id: 12, content: 2, original: 2)])
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: Self.two, mirrorListing: mirrorAfter
        )
        let refused = await env.engine.runPruneRepository(set: env.set, destination: mirror)

        guard case .skipped(.staleMirror(let refusal)) = refused else {
            Issue.record("expected the mirror to read as behind, got \(refused)")
            return
        }
        #expect(refusal == .behind(missing: 1, total: 2))
        let message = refusal.message(mirrorLabel: mirror.label)
        #expect(message.contains("a cleanup may have finished on the mirror but not on the primary"))
        #expect(message.contains("The next backup run that copies to it normally clears this."))

        // The primary's own retention has now run as well.
        let primaryAfter = Self.listing([Self.snapshot(id: 2, content: 2)])
        env.fake.script = try Self.proof(
            primary: env.primary, mirror: mirror, primaryListing: primaryAfter, mirrorListing: mirrorAfter
        ) + T.resticCall(["-r", mirror.repoURL, "prune"], dest: mirror.id)
        #expect(await env.engine.runPruneRepository(set: env.set, destination: mirror) == .completed(.success))
    }

    /// Seen with restic 0.17, 0.19.1 and 0.20: after both repositories are
    /// purged separately, `copy` adds a second copy of each purged snapshot
    /// to the mirror, and `--keep-last 2` then keeps one snapshot twice.
    /// Successful runs do not clear that until the duplicates age out, so
    /// the refusal must not promise that one does.
    @Test("a mirror whose keep-last counted duplicates reads as behind, and is told it can take several runs")
    func duplicatesAfterAPurgeReadAsBehind() throws {
        let refusal = try #require(try Self.refusal(
            primary: [Self.snapshot(id: 1, content: 1, original: 21), Self.snapshot(id: 2, content: 2, original: 22)],
            mirror: [Self.snapshot(id: 11, content: 2, original: 32), Self.snapshot(id: 12, content: 2, original: 22)]
        ))

        #expect(refusal == .behind(missing: 1, total: 2))
        let message = refusal.message(mirrorLabel: "Shelf")
        #expect(message.contains("After a purge, with a \"keep last\" rule, it can take several runs."))
        #expect(CLIFailure.bounded(message) == message, "the advice must survive the message limit")
    }

    // MARK: - Published errors

    /// "Wrong password" beside only the mirror's name would have the user
    /// replace the mirror's correct one.
    @Test("an unverified mirror keeps the failure's code, and names the destination at fault", arguments: [true, false])
    func publishedFailure(primaryFailed: Bool) {
        func destination(_ id: UUID, _ label: String, isPrimary: Bool) -> Destination {
            Destination(id: id, label: label, repoURL: "/repos/\(label)", isPrimary: isPrimary)
        }
        let mirror = destination(T.secondaryAId, "Shelf", isPrimary: false)
        let set = BackupSet(
            id: T.setId, name: "Projects", sources: ["/src"], excludes: [], schedule: .hourly(minute: 0),
            retention: nil, checkPolicy: nil,
            destinations: [
                destination(T.primaryId, "Vault", isPrimary: true), mirror,
                destination(T.secondaryBId, "Attic", isPrimary: false),
            ]
        )
        let failed = primaryFailed ? T.primaryId : mirror.id
        let cases: [(RepositoryQueryError, CLIErrorCode)] = [
            (.offline(destinationId: failed, reason: "volume not mounted"), .repositoryOffline),
            (.attention(.secretNotConfigured, destinationId: failed, message: "no password"), .secretNotConfigured),
            (.secretUnavailable(destinationId: failed, message: "locked"), .secretUnavailable),
            (.probeFailed(destinationId: failed, .wrongPassword), .secretRejected),
            (.resticFailed(destinationId: failed, .wrongPassword), .secretRejected),
            (.resticFailed(destinationId: failed, .repoDoesNotExist), .repositoryNotInitialized),
            (.resticFailed(destinationId: failed, .repoLocked), .repositoryLocked),
            (.resticFailed(destinationId: failed, .fatal(stderrSummary: "boom")), .resticFailed),
            (.unreadableOutput(destinationId: failed, reason: "not JSON"), .internalError),
        ]
        for (error, code) in cases {
            let failure = CLIFailure.classifyMirrorCheck(error, set: set, mirror: mirror)
            #expect(failure.code == code)
            #expect(failure.details.destinationId == failed)
            #expect(failure.details.setId == T.setId)
            #expect(failure.message.hasPrefix("Could not confirm that mirror \"Shelf\" is caught up"))
            #expect(failure.message.contains(
                primaryFailed ? "The problem is with the primary, \"Vault\": " : "The problem is with \"Shelf\": "
            ))
            #expect(!failure.message.contains("dry run"))
        }
    }
}
