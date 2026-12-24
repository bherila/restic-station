import Foundation
import Testing
@testable import ResticStationCore

/// `retention plan` and `retention apply` in the engine (#82), through the
/// internal functions the containment does not guard. That the public ones
/// refuse is ``ManualRetentionContainmentTests``.
///
/// The rule behind almost every test: a refusal is only a refusal if **no
/// deleting command was launched on any repository**, so that is what
/// ``Harness/expectNothingRemoved`` checks, against what the repositories
/// still hold.
@Suite("Manual retention")
struct ManualRetentionTests {

    // MARK: - Harness

    final class Harness: @unchecked Sendable {
        static let secret = "CANARY-SECRET-VALUE"
        let root: URL
        let paths: AppPaths
        let binary: URL
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let fake = FakeRetentionRestic()
        let secrets = FakeSecretStore(defaultPassword: "CANARY-PASSWORD")
        let runStore: RunStore
        let stateStore: StateStore
        var set: BackupSet
        let logWriterFactory: (@Sendable (URL) throws -> LogWriter)?

        /// The primary holds snapshots 1 to 5, and so does every mirror.
        /// Keep-last 2, so 1, 2 and 3 are to go everywhere.
        init(
            mirrors: Int = 2,
            keepLast: Int = 2,
            logWriterFactory: (@Sendable (URL) throws -> LogWriter)? = nil
        ) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rs-retention-\(UUID().uuidString)", isDirectory: true)
            paths = AppPaths(root: root.appendingPathComponent("data", isDirectory: true))
            try paths.ensureDirectories()
            binary = root.appendingPathComponent("restic")
            try Data("restic one".utf8).write(to: binary)
            var destinations: [Destination] = []
            // The primary is in the middle, so that execution order cannot
            // come out right by accident.
            for index in 0...mirrors {
                let isPrimary = index == min(1, mirrors)
                let url = root.appendingPathComponent("repo-\(index)", isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                destinations.append(Destination(
                    id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index)")!,
                    label: isPrimary ? "Main" : "Mirror \(index)", repoURL: url.path, isPrimary: isPrimary
                ))
                fake[url.path] = FakeRetentionRestic.Repository(
                    id: FakeRetentionRestic.hash("repository \(index)"),
                    snapshots: (1...5).map { FakeRetentionRestic.snapshot($0, in: url.path) }
                )
            }
            set = BackupSet(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!, name: "Data", sources: ["/data"],
                schedule: .daily(hour: 2, minute: 30), retention: RetentionPolicy(keepLast: keepLast),
                destinations: destinations
            )
            runStore = RunStore(paths: paths, now: clock.now)
            stateStore = StateStore(paths: paths)
            self.logWriterFactory = logWriterFactory
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var primary: Destination { self.set.destinations.first { $0.isPrimary }! }
        var mirrors: [Destination] { self.set.destinations.filter { !$0.isPrimary } }
        var store: PreviewTokenStore { PreviewTokenStore(paths: paths, now: clock.now) }

        /// A new engine, as a new helper process would build.
        func engine(machineId: String = "machine-one", config: AppConfig? = nil) -> BackupEngine {
            let restic = ResticRunner(resticPath: binary.path, paths: paths, secrets: secrets, runner: fake)
            return BackupEngine(
                config: config ?? AppConfig(resticPath: binary.path, sets: [set]), paths: paths, restic: restic,
                secrets: secrets, runStore: runStore, stateStore: stateStore,
                reachability: Reachability(restic: restic), now: clock.now, machineId: machineId,
                logWriterFactory: logWriterFactory
            )
        }

        func plan() async throws -> RetentionPlan {
            try await engine().planRetentionUnchecked(set, issuingToken: true)
        }

        func token() async throws -> String { try #require(try await plan().token).value }

        func apply(_ token: String) async throws -> RetentionApplyReport {
            try await engine().applyRetentionUnchecked(set, token: token)
        }

        /// The error of an apply that must not succeed.
        func refusal(_ token: String, sourceLocation: SourceLocation = #_sourceLocation) async -> RetentionError? {
            do {
                let report = try await apply(token)
                Issue.record("expected a refusal, got \(report)", sourceLocation: sourceLocation)
                return nil
            } catch {
                return error as? RetentionError
            }
        }

        /// The numbers of the snapshots a repository still holds.
        func held(_ destination: Destination) -> [Int] {
            let ids = fake[destination.repoURL].ids
            return (0...59).filter {
                ids.contains(FakeRetentionRestic.snapshot($0, in: destination.repoURL).id)
            }
        }

        func add(_ number: Int, to destination: Destination, time: String? = nil) {
            fake[destination.repoURL].snapshots.append(
                FakeRetentionRestic.snapshot(number, in: destination.repoURL, time: time)
            )
        }

        func remove(_ number: Int, from destination: Destination) {
            let id = FakeRetentionRestic.snapshot(number, in: destination.repoURL).id
            fake[destination.repoURL].snapshots.removeAll { $0.id == id }
        }

        func id(_ number: Int, _ destination: Destination) -> String {
            FakeRetentionRestic.snapshot(number, in: destination.repoURL).id
        }

        func expectNothingRemoved(_ note: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(fake.destructive.isEmpty, "\(note)", sourceLocation: sourceLocation)
            #expect(
                (try? runStore.recentRuns(limit: 100))?.isEmpty ?? true, "no run record: \(note)",
                sourceLocation: sourceLocation
            )
        }

        /// Whether the token can still be used, without using it.
        func isSpent(_ token: String) -> Bool {
            do {
                _ = try store.retentionToken(token, machineId: "machine-one", setId: set.id)
                return false
            } catch {
                return (error as? PreviewTokenError) == .alreadyUsed
            }
        }
    }

    // MARK: - The plan

    @Test("a plan lists every repository in execution order, changes none and records no run")
    func planIsReadOnly() async throws {
        let harness = try Harness()
        let plan = try await harness.plan()
        #expect(plan.destinations.map(\.destination.id) == (harness.mirrors + [harness.primary]).map(\.id))
        #expect(plan.destinations.allSatisfy { $0.keepCount == 2 && $0.removeCount == 3 })
        #expect(plan.removeCount == 9 && plan.excluded.isEmpty)
        #expect(plan.token?.expiresAt == harness.clock.now().addingTimeInterval(900))
        harness.expectNothingRemoved()
        #expect(harness.set.destinations.allSatisfy { harness.held($0) == [1, 2, 3, 4, 5] })
        #expect(!String(describing: plan).contains(plan.token!.value), "describing a plan must not print the token")
        #expect(!String(reflecting: plan.token!).contains(plan.token!.value))
    }

    @Test("a plan that removes nothing has no token, and neither has one that may not issue it")
    func planWithoutToken() async throws {
        let harness = try Harness(keepLast: 5)
        #expect(try await harness.plan().token == nil)
        let removing = try Harness()
        let contained = try await removing.engine().planRetentionUnchecked(removing.set, issuingToken: false)
        #expect(contained.removeCount == 9 && contained.token == nil)
        #expect(!FileManager.default.fileExists(atPath: removing.paths.previewTokensFile.path))
    }

    @Test("a mirror that cannot be judged is left out with its reason, and the others are still planned")
    func planExclusions() async throws {
        typealias Reason = RetentionPlan.Exclusion.Reason
        let cases: [(Reason, (Harness, Destination) -> Void)] = [
            (.offline, { try? FileManager.default.removeItem(atPath: $1.repoURL) ; _ = $0 }),
            (.behindPrimary, { $0.remove(4, from: $1) }),
            (.behindPrimary, { $0.remove(1, from: $1) }),
            (.sameRepository, { $0.fake[$1.repoURL].id = $0.fake[$0.primary.repoURL].id }),
            // The other mirror's repository, not the primary's.
            (.sameRepository, { $0.fake[$1.repoURL].id = $0.fake[$0.mirrors[0].repoURL].id }),
            (.unreadable, { $0.fake[$1.repoURL].damaged = [$0.id(2, $1)] }),
            (.unreadable, { $0.fake[$1.repoURL].locked = true }),
            (.secretUnavailable, { $0.secrets.failPassword(for: $1.id, with: .itemNotFound) }),
        ]
        for (reason, change) in cases {
            let harness = try Harness()
            let mirror = harness.mirrors[1]
            change(harness, mirror)
            let plan = try await harness.plan()
            #expect(plan.excluded.map(\.reason) == [reason])
            #expect(plan.excluded.first?.destination.id == mirror.id)
            #expect(plan.excluded.first?.message.isEmpty == false)
            #expect(plan.destinations.map(\.destination.id) == [harness.mirrors[0].id, harness.primary.id])

            // Excluded means untouched, also by the apply.
            let before = harness.fake[mirror.repoURL].ids
            #expect(try await harness.apply(try #require(plan.token).value).isComplete)
            #expect(harness.fake[mirror.repoURL].ids == before)
            #expect(!harness.fake.destructive.contains { $0.repo == mirror.repoURL })
            #expect(harness.held(harness.primary) == [4, 5])
        }
    }

    @Test("a primary that cannot be judged refuses the whole plan")
    func planNeedsThePrimary() async throws {
        let cases: [(Harness) -> Void] = [
            { try? FileManager.default.removeItem(atPath: $0.primary.repoURL) },
            { $0.fake[$0.primary.repoURL].snapshots = [] },
            { $0.fake[$0.primary.repoURL].damaged = [$0.id(2, $0.primary)] },
            { $0.fake[$0.primary.repoURL].locked = true },
            { $0.secrets.failPassword(for: $0.primary.id, with: .itemNotFound) },
            { $0.set.retention = nil },
            { $0.set.retention = RetentionPolicy() },
            { try? FileManager.default.removeItem(at: $0.binary) },
        ]
        for (index, change) in cases.enumerated() {
            let harness = try Harness()
            change(harness)
            await #expect(throws: RetentionError.self, "case \(index)") { try await harness.plan() }
            harness.expectNothingRemoved("case \(index)")
        }
    }

    @Test("a RESTIC_HOST that hides other machines' snapshots refuses, and says so")
    func hostFilterRefuses() async throws {
        let harness = try Harness(mirrors: 0)
        harness.fake[harness.primary.repoURL].snapshots.append(
            FakeRetentionRestic.snapshot(1, in: harness.primary.repoURL, host: "two")
        )
        try await harness.secrets.setSecretEnv(["RESTIC_HOST": "one"], destId: harness.primary.id)
        do {
            _ = try await harness.plan()
            Issue.record("expected a refusal")
        } catch let error as RetentionError {
            guard case .refused(_, let reason) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(reason.contains("RESTIC_HOST"))
        }
    }

    @Test("the policy applies to every machine's snapshots, and RESTIC_HOST never reaches the deletion")
    func everyMachine() async throws {
        let harness = try Harness(mirrors: 0, keepLast: 1)
        let repo = harness.primary.repoURL
        harness.fake[repo].snapshots = [
            FakeRetentionRestic.snapshot(1, in: repo, host: "two"), FakeRetentionRestic.snapshot(2, in: repo, host: "two"),
        ]
        // Hides nothing here, so the plan is complete. restic 0.20 would
        // refuse ids together with it.
        try await harness.secrets.setSecretEnv(["RESTIC_HOST": "two"], destId: harness.primary.id)
        #expect(try await harness.apply(try await harness.token()).isComplete)
        #expect(harness.fake[repo].snapshots.map(\.time) == [FakeRetentionRestic.snapshot(2, in: repo).time])
        #expect(harness.fake.destructive.allSatisfy { $0.env["RESTIC_HOST"] == nil })
    }

    // MARK: - The apply

    @Test("apply removes exactly the reviewed ids, mirrors first and the primary last, once")
    func applyRemovesTheReviewedIDs() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        let report = try await harness.apply(token)

        #expect(report.isComplete && report.stoppedAt == nil)
        #expect(report.destinations.map(\.outcome) == [.applied, .applied, .applied])
        #expect(report.destinations.map(\.removedCount) == [3, 3, 3])
        #expect(harness.set.destinations.allSatisfy { harness.held($0) == [4, 5] })
        let order = harness.mirrors + [harness.primary]
        #expect(harness.fake.destructive.map(\.argv) == order.map { destination in
            [harness.binary.path, "-r", destination.repoURL, "forget", "--json", "--prune"]
                + [1, 2, 3].map { harness.id($0, destination) }.sorted()
        }, "ids and no policy")

        let runs = try harness.runStore.recentRuns(limit: 10).reversed()
        #expect(runs.map(\.destId) == order.map(\.id))
        #expect(runs.allSatisfy { $0.kind == .prune && $0.trigger == .manual && $0.status == .success })
        #expect(runs.allSatisfy { $0.groupId == report.groupId })
        #expect(report.destinations.map(\.runId) == runs.map(\.runId))
        #expect(harness.stateStore.readCurrentRun(setId: harness.set.id) == nil)

        // A replay, also against repositories put back as they were.
        harness.fake.clearCalls()
        for destination in harness.set.destinations {
            harness.fake[destination.repoURL].snapshots = (1...5).map {
                FakeRetentionRestic.snapshot($0, in: destination.repoURL)
            }
        }
        #expect(await harness.refusal(token) == .previewAlreadyUsed)
        #expect(harness.fake.destructive.isEmpty)
    }

    @Test("a repository with nothing to remove is checked but not touched")
    func unchangedDestination() async throws {
        let harness = try Harness(mirrors: 1)
        let mirror = harness.mirrors[0]
        // The mirror holds more than its primary, whose own cleanup is done.
        [1, 2, 3].forEach { harness.remove($0, from: harness.primary) }
        let token = try await harness.token()
        let report = try await harness.apply(token)
        #expect(report.isComplete)
        #expect(report.destinations.map(\.outcome) == [.applied, .unchanged])
        #expect(harness.fake.destructive.map(\.repo) == [mirror.repoURL])
        #expect(report.destinations.last?.runId == nil)

        // It is still part of what was reviewed.
        let second = try Harness(mirrors: 1)
        [1, 2, 3].forEach { second.remove($0, from: second.primary) }
        let other = try await second.token()
        second.remove(4, from: second.primary)
        guard case .previewStale(second.primary.id, _) = await second.refusal(other) else {
            Issue.record("a change there must refuse")
            return
        }
        second.expectNothingRemoved()
    }

    @Test("of two snapshots with one time, the reviewed one goes whichever restic names now")
    func equalTimes() async throws {
        let harness = try Harness(mirrors: 0, keepLast: 1)
        let repo = harness.primary.repoURL
        let twin = "2026-01-01T00:09:00.5Z"
        harness.fake[repo].snapshots = [
            FakeRetentionRestic.snapshot(1, in: repo, time: twin), FakeRetentionRestic.snapshot(2, in: repo, time: twin),
        ]
        harness.fake[repo].shufflesTies = true
        let plan = try await harness.plan()
        let reviewed = try #require(plan.destinations[0].groups[0].remove.first?.id)
        #expect(try await harness.apply(try #require(plan.token).value).isComplete)
        #expect(harness.fake.destructive.map { $0.command.suffix(1) } == [[reviewed]])
        #expect(harness.fake[repo].ids.count == 1 && !harness.fake[repo].ids.contains(reviewed))
    }

    // MARK: - Every binding

    /// Everything that can differ between plan and apply. Each must refuse
    /// the whole request, with no deletion anywhere and the token gone.
    static let changes: [(name: String, change: @Sendable (Harness) async throws -> Void)] = [
        ("a snapshot arrived on the primary", { $0.add(6, to: $0.primary) }),
        ("a snapshot arrived on the last mirror", { $0.add(6, to: $0.mirrors[1]) }),
        ("a snapshot to remove is gone", { $0.remove(1, from: $0.mirrors[0]) }),
        ("a snapshot to keep is gone", { $0.remove(5, from: $0.mirrors[0]) }),
        ("one snapshot was exchanged for another", { $0.remove(3, from: $0.primary); $0.add(6, to: $0.primary) }),
        ("another repository is at the primary's path", { $0.fake[$0.primary.repoURL].id = FakeRetentionRestic.hash("x") }),
        ("another repository is at a mirror's path", { $0.fake[$0.mirrors[1].repoURL].id = FakeRetentionRestic.hash("x") }),
        ("the policy changed", { $0.set.retention = RetentionPolicy(keepLast: 3) }),
        ("the policy gained a rule", { $0.set.retention = RetentionPolicy(keepLast: 2, keepDaily: 1) }),
        ("the set was renamed", { $0.set.name = "Other" }),
        ("a mirror was switched off here", { harness in
            let id = harness.mirrors[0].id
            harness.set.destinations.removeAll { $0.id == id }
        }),
        ("a mirror was added", { harness in
            harness.set.destinations.append(Destination(id: UUID(), label: "New", repoURL: "/nowhere", isPrimary: false))
        }),
        ("the environment of a destination changed", { harness in
            harness.set.destinations[0].nonSecretEnv["AWS_PROFILE"] = "other"
        }),
        ("a credential changed", {
            try await $0.secrets.setSecretEnv(["AWS_SECRET_ACCESS_KEY": Harness.secret], destId: $0.mirrors[1].id)
        }),
        ("the primary's credential changed", {
            try await $0.secrets.setSecretEnv(["AWS_SECRET_ACCESS_KEY": Harness.secret], destId: $0.primary.id)
        }),
        ("restic was replaced", { try Data("restic two".utf8).write(to: $0.binary) }),
    ]

    @Test("any change after the plan refuses everything and spends the token", arguments: changes.indices)
    func anyChangeRefuses(index: Int) async throws {
        let (name, change) = Self.changes[index]
        let harness = try Harness()
        let original = harness.set
        let token = try await harness.token()
        harness.fake.clearCalls()
        try await change(harness)
        let before = harness.set.destinations.map { harness.fake.has($0.repoURL) ? harness.fake[$0.repoURL].ids : [] }

        guard case .previewStale(_, let reason) = await harness.refusal(token) else {
            Issue.record("\(name): expected preview_stale")
            return
        }
        #expect(!reason.contains(Harness.secret))
        harness.expectNothingRemoved(name)
        #expect(harness.set.destinations.map { harness.fake.has($0.repoURL) ? harness.fake[$0.repoURL].ids : [] } == before)
        harness.set = original
        #expect(harness.isSpent(token), "\(name): the token must not work again")
    }

    @Test("restic at another path is another restic, even with the same bytes")
    func movedRestic() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        let copy = harness.root.appendingPathComponent("restic-copy")
        try FileManager.default.copyItem(at: harness.binary, to: copy)
        let restic = ResticRunner(
            resticPath: copy.path, paths: harness.paths, secrets: harness.secrets, runner: harness.fake
        )
        let engine = BackupEngine(
            config: AppConfig(resticPath: harness.binary.path, sets: [harness.set]), paths: harness.paths,
            restic: restic, secrets: harness.secrets, runStore: harness.runStore, stateStore: harness.stateStore,
            reachability: Reachability(restic: restic), now: harness.clock.now, machineId: "machine-one"
        )
        await #expect(throws: RetentionError.previewStale(
            destinationId: nil, reason: "restic was replaced after the plan was made"
        )) { try await engine.applyRetentionUnchecked(harness.set, token: token) }
        harness.expectNothingRemoved()
    }

    /// Each value alone. A change that a second check would also catch must
    /// still be caught, and named, by its own.
    @Test("the restic path, its hash, the user's home and the policy are each bound by themselves")
    func processBindings() async throws {
        func string(_ key: String, _ value: String) -> String { "\"\(key)\" : \"\(value)\"" }
        for (key, reason) in [
            ("resticExecutablePath", "restic was replaced after the plan was made"),
            ("resticExecutableIdentity", "restic was replaced after the plan was made"),
            ("environmentFingerprint", "the plan was made for another user or home directory"),
        ] {
            let harness = try Harness()
            let token = try await harness.token()
            let index = harness.paths.previewTokensFile
            var text = try String(contentsOf: index, encoding: .utf8)
            let start = try #require(text.range(of: "\"\(key)\" : \""), "\(key)")
            let end = try #require(text[start.upperBound...].firstIndex(of: "\""))
            text.replaceSubrange(start.upperBound..<end, with: "/other")
            try Data(text.utf8).write(to: index)
            harness.fake.clearCalls()
            #expect(await harness.refusal(token) == .previewStale(destinationId: nil, reason: reason), "\(key)")
            #expect(harness.fake.calls.isEmpty, "\(key): refused before any repository is read")
            #expect(harness.isSpent(token), "\(key)")
        }

        let harness = try Harness()
        let token = try await harness.token()
        let index = harness.paths.previewTokensFile
        let text = try String(contentsOf: index, encoding: .utf8)
        let edited = text.replacingOccurrences(of: "\"keepLast\" : 2", with: "\"keepLast\" : 3")
        #expect(edited != text)
        try Data(edited.utf8).write(to: index)
        #expect(await harness.refusal(token) == .previewStale(
            destinationId: nil, reason: "the retention policy changed after the plan was made"
        ))
        harness.expectNothingRemoved()
    }

    @Test("a mirror whose snapshots no longer hold the primary's content is refused at apply, though its ids match")
    func mirrorContentChanged() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        let repo = harness.mirrors[1].repoURL
        harness.fake[repo].snapshots = harness.fake[repo].snapshots.map {
            .init(id: $0.id, tree: FakeRetentionRestic.hash("other"), time: $0.time, host: $0.host)
        }
        guard case .previewStale(harness.mirrors[1].id, _) = await harness.refusal(token) else {
            Issue.record("expected preview_stale")
            return
        }
        harness.expectNothingRemoved()
        #expect(harness.isSpent(token))
    }

    /// `preview_stale` promises a spent token. Without that it must not be
    /// the answer, or putting the repository back would revive a plan that
    /// was reported dead.
    @Test("a mismatch that cannot be recorded is the token store's failure, not preview_stale", arguments: [true, false])
    func mismatchThatCannotBeRecorded(busy: Bool) async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.add(6, to: harness.primary)
        let index = harness.paths.previewTokensFile
        let lock = FileLock(path: harness.paths.previewTokensLockFile, trustedRoot: harness.paths.root)
        // Only once the token has been read.
        let done = Box(0)
        harness.fake.before { _, _ in
            guard done.value == 0 else { return }
            done.value = 1
            if busy {
                guard case .acquired = lock.acquire() else {
                    Issue.record("the token store was already locked")
                    return
                }
            } else {
                #expect(chmod(index.path, 0o644) == 0)
            }
        }
        let refusal = await harness.refusal(token)
        if busy {
            #expect(refusal == .busy)
            lock.release()
        } else {
            guard case .tokenStoreUnusable = refusal else {
                Issue.record("expected tokenStoreUnusable, got \(String(describing: refusal))")
                return
            }
            #expect(chmod(index.path, 0o600) == 0)
        }
        harness.expectNothingRemoved()
        #expect(!harness.isSpent(token))

        // The next attempt finds the mismatch again, and records it.
        guard case .previewStale(harness.primary.id, _) = await harness.refusal(token) else {
            Issue.record("expected preview_stale")
            return
        }
        #expect(harness.isSpent(token))
        harness.expectNothingRemoved()
    }

    @Test("a token of another machine, set, operation or nobody is refused, and stays as it was")
    func foreignTokens() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        await #expect(throws: RetentionError.previewRequired) {
            try await harness.engine(machineId: "machine-two").applyRetentionUnchecked(harness.set, token: token)
        }
        let same = harness.set
        var other = same
        other = BackupSet(
            id: UUID(), name: same.name, sources: same.sources, schedule: same.schedule, retention: same.retention,
            destinations: same.destinations
        )
        await #expect(throws: RetentionError.previewRequired) {
            try await harness.engine().applyRetentionUnchecked(other, token: token)
        }
        for forged in ["", String(token.dropLast()), token + "A", String(repeating: "A", count: 43)] {
            #expect(await harness.refusal(forged) == .previewRequired)
        }
        let purge = try harness.store.issue(
            machineId: "machine-one", setId: same.id, destinations: [], config: AppConfig(sets: [same]),
            patterns: ["*.tmp"], executableIdentity: "x"
        )
        #expect(await harness.refusal(purge.value) == .previewRequired)
        harness.expectNothingRemoved()
        #expect(!harness.isSpent(token))
    }

    @Test("an expired token refuses at the exact end of its life")
    func expiry() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.clock.advance(900)
        #expect(await harness.refusal(token) == .previewExpired)
        harness.expectNothingRemoved()
        let second = try Harness()
        let other = try await second.token()
        second.clock.advance(899)
        #expect(try await second.apply(other).isComplete)
    }

    @Test("a token that expires while the repositories are being read is not used")
    func expiresDuringTheCheck() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.fake.before { [clock = harness.clock] call, _ in
            if call.isDryRun { clock.advance(400) }
        }
        #expect(await harness.refusal(token) == .previewExpired)
        harness.expectNothingRemoved()
    }

    // MARK: - Problems that are not a mismatch

    @Test("a repository that cannot be read now refuses everything and leaves the token usable")
    func unreadableKeepsTheToken() async throws {
        let cases: [(name: String, breakIt: (Harness) -> Void, repair: (Harness) -> Void)] = [
            ("the last mirror is offline",
             { try? FileManager.default.moveItem(atPath: $0.mirrors[1].repoURL, toPath: $0.mirrors[1].repoURL + ".away") },
             { try? FileManager.default.moveItem(atPath: $0.mirrors[1].repoURL + ".away", toPath: $0.mirrors[1].repoURL) }),
            ("a mirror is locked by another restic",
             { $0.fake[$0.mirrors[1].repoURL].locked = true }, { $0.fake[$0.mirrors[1].repoURL].locked = false }),
            ("the primary's listing fails",
             { harness in harness.fake.fail(1) { $0.repo == harness.primary.repoURL && $0.command.first == "list" } },
             { $0.fake.clearFailures() }),
            ("a mirror's identity cannot be read",
             { harness in harness.fake.fail(1) { $0.repo == harness.mirrors[1].repoURL && $0.command.first == "cat" } },
             { $0.fake.clearFailures() }),
            ("a mirror's dry run fails",
             { harness in harness.fake.fail(1) { $0.repo == harness.mirrors[1].repoURL && $0.isDryRun } },
             { $0.fake.clearFailures() }),
            // restic before 0.20 leaves it out and exits 0.
            ("a snapshot can no longer be read",
             { $0.fake[$0.mirrors[1].repoURL].damaged = [$0.id(5, $0.mirrors[1])] },
             { $0.fake[$0.mirrors[1].repoURL].damaged = [] }),
            ("a secret cannot be read",
             { $0.secrets.failPassword(for: $0.mirrors[1].id, with: .backendFailed("no")) },
             { $0.secrets.clearFailures() }),
        ]
        for (name, breakIt, repair) in cases {
            let harness = try Harness()
            let token = try await harness.token()
            breakIt(harness)
            switch await harness.refusal(token) {
            case .query, .refused: break
            case let other: Issue.record("\(name): \(String(describing: other))")
            }
            harness.expectNothingRemoved(name)
            #expect(!harness.isSpent(token), "\(name)")
            repair(harness)
            #expect(try await harness.apply(token).isComplete, "\(name): the same plan works once that is repaired")
        }
    }

    @Test("a held lock, a held destructive gate or unresolved audit evidence refuses before the token is used")
    func gates() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.fake.clearCalls()
        for url in [harness.paths.setLockFile(setId: harness.set.id), harness.paths.destructiveAuditLockFile] {
            let lock = FileLock(path: url, trustedRoot: harness.paths.root)
            #expect(lock.acquire() == .acquired)
            #expect(await harness.refusal(token) == .busy)
            lock.release()
        }
        #expect(harness.fake.calls.isEmpty && !harness.isSpent(token))

        // What a helper killed during a deletion leaves behind.
        let run = try harness.runStore.begin(
            kind: .prune, setId: harness.set.id, destId: harness.primary.id, trigger: .manual, groupId: nil
        )
        try harness.runStore.markDestructiveLaunchAuthorized(run)
        try harness.runStore.finish(
            run, status: .failed, auditFailureReason: .repositoryOutcomeUnknown
        )
        guard case .auditBlocked(_, run.runId) = await harness.refusal(token) else {
            Issue.record("unresolved audit evidence must refuse")
            return
        }
        #expect(harness.fake.calls.isEmpty && !harness.isSpent(token))
    }

    @Test("a set lock that cannot be used, or a set without a policy, refuses before anything runs")
    func unusableLockOrNoPolicy() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.fake.clearCalls()
        for policy in [nil, RetentionPolicy()] {
            var set = harness.set
            set.retention = policy
            await #expect(throws: RetentionError.noRetentionPolicy) {
                try await harness.engine().applyRetentionUnchecked(set, token: token)
            }
        }
        let lockFile = harness.paths.setLockFile(setId: harness.set.id)
        try? FileManager.default.removeItem(at: lockFile)
        try FileManager.default.createDirectory(at: lockFile, withIntermediateDirectories: true)
        guard case .lockUnusable = await harness.refusal(token) else {
            Issue.record("expected lockUnusable")
            return
        }
        #expect(harness.fake.calls.isEmpty && !harness.isSpent(token))
    }

    @Test("a plan is refused while another operation holds the set")
    func planNeedsTheLock() async throws {
        let harness = try Harness()
        let lock = FileLock(path: harness.paths.setLockFile(setId: harness.set.id), trustedRoot: harness.paths.root)
        #expect(lock.acquire() == .acquired)
        await #expect(throws: RetentionError.busy) { try await harness.plan() }
        lock.release()
    }

    @Test("a damaged token store refuses with the file's name")
    func damagedStore() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        try Data("{".utf8).write(to: harness.paths.previewTokensFile)
        #expect(chmod(harness.paths.previewTokensFile.path, 0o600) == 0)
        guard case .tokenStoreUnusable(let reason) = await harness.refusal(token) else {
            Issue.record("expected tokenStoreUnusable")
            return
        }
        #expect(reason.contains("preview-tokens.json"))
        harness.expectNothingRemoved()
    }

    @Test("the token is spent before the first deletion, so a crash there cannot lead to a second one")
    func spentBeforeTheDeletion() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        let spent = Box<[Bool]>([])
        harness.fake.before { [unowned harness] call, _ in
            if call.isDestructive { spent.value.append(harness.isSpent(token)) }
        }
        _ = try await harness.apply(token)
        #expect(spent.value == [true, true, true])
    }

    @Test("two helpers with one token: one works, the other is refused")
    func twoProcesses() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        // The second starts while the first is reading, deleting or done.
        let answers = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    ((try? await harness.engine().applyRetentionUnchecked(harness.set, token: token))?.isComplete) == true
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(answers.filter(\.self).count == 1)
        #expect(harness.fake.destructive.count == 3)
    }

    // MARK: - Changes after the token is spent

    @Test("a repository changed by another machine just before its deletion is left alone, and so is the rest")
    func changedJustBeforeTheLaunch() async throws {
        let harness = try Harness()
        let (first, second) = (harness.mirrors[0], harness.mirrors[1])
        let token = try await harness.token()
        // Another machine backs up to the second mirror while the first is
        // being cleaned.
        harness.fake.before { [unowned harness] call, _ in
            if call.isDestructive, call.repo == first.repoURL { harness.add(6, to: second) }
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.applied, .nothingRemoved, .notAttempted])
        #expect(report.stoppedAt?.failure == .planChanged)
        #expect(report.stoppedAt?.destinationId == second.id)
        #expect(harness.held(second) == [1, 2, 3, 4, 5, 6] && harness.held(harness.primary) == [1, 2, 3, 4, 5])
        let failure = try #require(CLIFailure.classifyRetention(report, set: harness.set))
        #expect(failure.code == .retentionPartiallyApplied)
        #expect(failure.details.completedDestinationIds == [first.id])
        #expect(failure.details.unattemptedDestinationIds == [harness.primary.id])
        #expect(try harness.runStore.unresolvedAuditFailures().isEmpty, "nothing uncertain was left behind")
    }

    @Test("a mirror is not touched once its primary has changed")
    func primaryChangedJustBeforeAMirror() async throws {
        for number in [1, 2] {
            let harness = try Harness()
            let token = try await harness.token()
            let primary = harness.primary
            // The primary is listed once by the check. The next listing is
            // the one before the first launch.
            let listings = Box(0)
            harness.fake.before { [unowned harness] call, _ in
                guard call.repo == primary.repoURL, call.command.first == "list" else { return }
                listings.value += 1
                if listings.value == number + 1 { harness.remove(5, from: primary) }
            }
            let report = try await harness.apply(token)
            #expect(report.destinations.map(\.outcome)
                == (number == 1 ? [.nothingRemoved, .notAttempted, .notAttempted]
                    : [.applied, .nothingRemoved, .notAttempted]))
            #expect(report.stoppedAt?.failure == .planChanged)
            #expect(harness.fake.destructive.count == number - 1)
            #expect(CLIFailure.classifyRetention(report, set: harness.set)?.code
                == (number == 1 ? .previewStale : .retentionPartiallyApplied))
        }
    }

    @Test("a repository exchanged just before its deletion is left alone")
    func exchangedJustBeforeTheLaunch() async throws {
        let harness = try Harness(mirrors: 0)
        let token = try await harness.token()
        let reads = Box(0)
        harness.fake.before { call, fake in
            guard call.command.first == "cat" else { return }
            reads.value += 1
            if reads.value == 2 { fake[call.repo].id = FakeRetentionRestic.hash("another") }
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.nothingRemoved])
        #expect(harness.fake.destructive.isEmpty)
    }

    @Test("restic replaced just before a deletion does not run")
    func resticReplacedJustBeforeTheLaunch() async throws {
        let harness = try Harness(mirrors: 1)
        let token = try await harness.token()
        harness.fake.before { [binary = harness.binary, primary = harness.primary] call, _ in
            // Also what the mirror's own result can no longer be read with.
            if call.repo != primary.repoURL, call.isDestructive { try? Data("evil".utf8).write(to: binary) }
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.last?.outcome == .notAttempted)
        #expect(harness.held(harness.primary) == [1, 2, 3, 4, 5])
        #expect(!report.isComplete)
    }

    @Test("a snapshot another machine adds after the last read survives, because ids are deleted and no policy runs")
    func addedAfterTheLastRead() async throws {
        let harness = try Harness(mirrors: 0)
        let token = try await harness.token()
        harness.fake.before { [unowned harness] call, _ in
            if call.isDestructive { harness.add(6, to: harness.primary) }
        }
        #expect(try await harness.apply(token).isComplete)
        #expect(harness.held(harness.primary) == [4, 5, 6])
    }

    // MARK: - Partial failure

    static let faults: [(fault: FakeRetentionRestic.Fault, outcome: RetentionOutcome, removed: Int?, audit: Bool)] = [
        (.pruneFails, .removedNotPruned, 3, false),
        (.refuses, .nothingRemoved, 0, false),
        (.doesNotLaunch, .nothingRemoved, 0, false),
        (.claimsSuccess, .nothingRemoved, 0, false),
        (.timesOutAfterRemoving, .removedNotPruned, 3, true),
        (.timesOutBeforeRemoving, .nothingRemoved, 0, true),
    ]

    @Test("a deletion that does not finish is reported as what it did, and stops the rest", arguments: faults.indices)
    func partialFailure(index: Int) async throws {
        let (fault, outcome, removed, audit) = Self.faults[index]
        let harness = try Harness()
        let (first, second) = (harness.mirrors[0], harness.mirrors[1])
        let token = try await harness.token()
        harness.fake.fault(second.repoURL, fault)
        let report = try await harness.apply(token)

        #expect(report.destinations.map(\.outcome) == [.applied, outcome, .notAttempted])
        #expect(report.destinations[1].removedCount == removed)
        #expect(harness.held(harness.primary) == [1, 2, 3, 4, 5], "the primary goes last, so it still has everything")
        #expect(harness.fake.destructive.map(\.repo) == [first.repoURL, second.repoURL])
        let run = try harness.runStore.recentRuns(limit: 1)[0]
        #expect(run.destId == second.id && run.status == .failed && run.runId == report.destinations[1].runId)
        #expect(try harness.runStore.unresolvedAuditFailures().isEmpty == !audit)
        let failure = try #require(CLIFailure.classifyRetention(report, set: harness.set))
        #expect(failure.code == (audit ? .operationCompletedAuditFailed : .retentionPartiallyApplied))
        #expect(failure.details.completedDestinationIds == [first.id])
        #expect(failure.details.unattemptedDestinationIds == [harness.primary.id])
        #expect(failure.details.destinationId == second.id && failure.details.runId == run.runId)
        #expect(harness.isSpent(token))
    }

    @Test("exit 3 is a failed run that removed some snapshots, not an incomplete read")
    func partlyRemoved() async throws {
        let harness = try Harness(mirrors: 1)
        let mirror = harness.mirrors[0]
        let token = try await harness.token()
        harness.fake.fault(mirror.repoURL, .cannotRemove([harness.id(2, mirror)]))
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.partiallyRemoved, .notAttempted])
        #expect(report.destinations[0].removedCount == 2)
        let run = try harness.runStore.recentRuns(limit: 1)[0]
        #expect(run.status == .failed)
        #expect(run.errorSummary?.contains("2 of the 3") == true)
        #expect(harness.held(harness.primary) == [1, 2, 3, 4, 5])
    }

    @Test("a failure with nothing removed anywhere is not reported as partial")
    func nothingRemovedAnywhere() async throws {
        let harness = try Harness()
        let token = try await harness.token()
        harness.fake.fault(harness.mirrors[0].repoURL, .refuses)
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.nothingRemoved, .notAttempted, .notAttempted])
        let failure = try #require(CLIFailure.classifyRetention(report, set: harness.set))
        #expect(failure.code == .resticFailed)
        #expect(failure.details.completedDestinationIds == nil)
        #expect(!failure.code.retryable)
    }

    @Test("when the repository cannot be listed afterwards, the outcome is unknown and counts as a change")
    func unknownOutcome() async throws {
        let harness = try Harness(mirrors: 1)
        let mirror = harness.mirrors[0]
        let token = try await harness.token()
        harness.fake.before { call, fake in
            guard call.isDestructive else { return }
            fake.fail(1) { $0.command.first == "list" }
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.unknown, .notAttempted])
        #expect(report.destinations[0].removedCount == nil)
        #expect(CLIFailure.classifyRetention(report, set: harness.set)?.code == .retentionPartiallyApplied)
        #expect(try harness.runStore.recentRuns(limit: 1)[0].status == .failed)
        #expect(harness.held(mirror) == [4, 5])
    }

    @Test("a kept snapshot that vanished during the deletion is unknown, not success")
    func keptSnapshotVanished() async throws {
        let harness = try Harness(mirrors: 0)
        let token = try await harness.token()
        harness.fake.before { [unowned harness] call, _ in
            if call.isDestructive { harness.remove(5, from: harness.primary) }
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.unknown])
        #expect(!report.isComplete)
    }

    @Test("a stale repository lock is cleared once, after another look at the repository")
    func lockedThenRetried() async throws {
        let harness = try Harness(mirrors: 0)
        let token = try await harness.token()
        harness.fake.fault(harness.primary.repoURL, .locked)
        #expect(try await harness.apply(token).isComplete)
        #expect(harness.fake.destructive.count == 2)

        // The same, but the repository changed while it was locked.
        let second = try Harness(mirrors: 0)
        let other = try await second.token()
        second.fake.fault(second.primary.repoURL, .locked)
        second.fake.before { [unowned second] call, _ in
            if call.command.first == "unlock" { second.add(6, to: second.primary) }
        }
        let report = try await second.apply(other)
        #expect(report.destinations.map(\.outcome) == [.nothingRemoved])
        #expect(report.stoppedAt?.failure == .planChanged)
        #expect(second.held(second.primary) == [1, 2, 3, 4, 5, 6])
        #expect(second.fake.destructive.count == 1)
    }

    @Test("a run log that cannot be opened stops the deletion before it starts")
    func unusableRunLog() async throws {
        let harness = try Harness(mirrors: 1, logWriterFactory: { url in
            throw LogWriterError.openFailed(errno: EACCES, path: url.path)
        })
        let token = try await harness.token()
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.nothingRemoved, .notAttempted])
        #expect(report.stoppedAt?.failure == .historyUnusable)
        #expect(harness.fake.destructive.isEmpty)
        #expect(CLIFailure.classifyRetention(report, set: harness.set)?.code == .internalError)
    }

    @Test("a run record that cannot be finished is an audit failure, whatever restic did", arguments: [true, false])
    func unfinishableRecord(losesMetadata: Bool) async throws {
        let harness = try Harness(mirrors: 1)
        let token = try await harness.token()
        harness.fake.before { [paths = harness.paths] call, _ in
            guard call.isDestructive else { return }
            guard !losesMetadata else {
                let runs = try? FileManager.default.contentsOfDirectory(at: paths.runsDir, includingPropertiesForKeys: nil)
                for run in runs ?? [] {
                    try? FileManager.default.removeItem(at: run.appendingPathComponent("metadata.json"))
                }
                return
            }
            try? FileManager.default.removeItem(at: paths.runsIndexLockFile)
            try? FileManager.default.createDirectory(at: paths.runsIndexLockFile, withIntermediateDirectories: true)
        }
        let report = try await harness.apply(token)
        #expect(report.destinations.map(\.outcome) == [.applied, .notAttempted])
        #expect(report.stoppedAt?.failure == .auditIncomplete)
        #expect(!report.isComplete)
        let failure = try #require(CLIFailure.classifyRetention(report, set: harness.set))
        #expect(failure.code == .operationCompletedAuditFailed)
        #expect(failure.details.destinationId == harness.mirrors[0].id)
        #expect(failure.details.completedDestinationIds == [], "the one that stopped the request did not finish")
        #expect(failure.details.unattemptedDestinationIds == [harness.primary.id])
    }

    @Test("after an uncertain deletion a new plan can be made but not applied")
    func uncertaintyBlocksTheNext() async throws {
        let harness = try Harness(mirrors: 0)
        harness.fake.fault(harness.primary.repoURL, .timesOutBeforeRemoving)
        _ = try await harness.apply(try await harness.token())
        let next = try await harness.token()
        guard case .auditBlocked = await harness.refusal(next) else {
            Issue.record("expected the audit gate to refuse")
            return
        }
        #expect(harness.fake.destructive.count == 1)
    }

    // MARK: - Secrets

    @Test("no token, password or credential reaches argv, records, logs, state or errors")
    func nothingLeaks() async throws {
        let harness = try Harness()
        for destination in harness.set.destinations {
            try await harness.secrets.setSecretEnv(["AWS_SECRET_ACCESS_KEY": Harness.secret], destId: destination.id)
        }
        let token = try await harness.token()
        harness.fake.fault(harness.mirrors[1].repoURL, .pruneFails)
        let report = try await harness.apply(token)
        let failure = try #require(CLIFailure.classifyRetention(report, set: harness.set))
        let replay = try #require(await harness.refusal(token))
        var texts = harness.fake.calls.map { (source: "argv", text: $0.argv.joined(separator: " ")) }
        texts += [
            ("report", "\(report)"), ("failure message", failure.message), ("failure", "\(failure)"),
            ("replay", "\(replay)"),
            ("replay message", CLIFailure.classifyRetention(replay, set: harness.set).message),
        ]
        let files = FileManager.default.enumerator(at: harness.paths.root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            // The one file that holds the token. By name, because on macOS the
            // enumerator answers /private/var for a root given as /var.
            guard url.lastPathComponent != harness.paths.previewTokensFile.lastPathComponent,
                  let data = try? Data(contentsOf: url) else { continue }
            texts.append((url.lastPathComponent, String(decoding: data, as: UTF8.self)))
        }
        for (name, canary) in [
            ("token", token), ("secret", Harness.secret), ("password", "CANARY-PASSWORD"),
        ] {
            let leaks = texts.filter { $0.text.contains(canary) }.map(\.source)
            #expect(leaks.isEmpty, "the \(name) is in: \(leaks.joined(separator: ", "))")
        }
        let index = try String(contentsOf: harness.paths.previewTokensFile, encoding: .utf8)
        #expect(!index.contains(Harness.secret) && !index.contains("CANARY-PASSWORD"))
    }
}

private extension FakeRetentionRestic {
    func has(_ repo: String) -> Bool { !repo.hasPrefix("/nowhere") }
}
