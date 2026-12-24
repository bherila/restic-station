import Foundation
import Testing
@testable import ResticStationCore

/// `retention plan` and `retention apply` in the engine (#82) against real
/// restic and throwaway local repositories: what ``ManualRetentionTests``
/// assumes about restic, checked. `scripts/integration-test.sh` cannot do
/// it while the helper's own `retention apply` is contained.
///
/// Not part of a normal `swift test`, because it needs a restic. Run it with
/// each supported one:
///
///   RESTIC_STATION_RESTIC_SMOKE=1 RESTIC_STATION_SMOKE_RESTIC=/path/to/restic \
///     swift test --package-path Core --filter ManualRetentionRealRestic
@Suite(
    "ManualRetentionRealRestic",
    .enabled(if: ProcessInfo.processInfo.environment["RESTIC_STATION_RESTIC_SMOKE"] == "1")
)
struct ManualRetentionRealResticTests {
    private static let resticPath =
        ProcessInfo.processInfo.environment["RESTIC_STATION_SMOKE_RESTIC"] ?? "/usr/local/bin/restic"

    private final class Harness {
        let root: URL
        let paths: AppPaths
        /// A script, so that the fingerprint taken before every launch does
        /// not hash the real binary with an unoptimised SHA-256 (17 s each).
        let wrapper: URL
        let runner = DefaultProcessRunner()
        var set: BackupSet
        var primary: Destination { self.set.destinations[1] }
        var mirror: Destination { self.set.destinations[0] }

        init() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rs-retention-real-\(UUID().uuidString)", isDirectory: true)
            self.root = root
            paths = AppPaths(root: root.appendingPathComponent("data", isDirectory: true))
            try paths.ensureDirectories()
            wrapper = root.appendingPathComponent("restic")
            try Data("#!/bin/sh\nexec '\(ManualRetentionRealResticTests.resticPath)' \"$@\"\n".utf8).write(to: wrapper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
            let source = root.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            func destination(_ name: String, isPrimary: Bool) -> Destination {
                Destination(id: UUID(), label: name, repoURL: root.appendingPathComponent(name).path, isPrimary: isPrimary)
            }
            set = BackupSet(
                id: UUID(), name: "Data", sources: [source.path], schedule: .daily(hour: 2, minute: 30),
                retention: RetentionPolicy(keepLast: 2),
                destinations: [destination("mirror", isPrimary: false), destination("main", isPrimary: true)]
            )
            try await restic(["-r", primary.repoURL, "init"])
            try await restic(["-r", mirror.repoURL, "init", "--from-repo", primary.repoURL, "--copy-chunker-params"])
            for number in 1...5 { try await backUp(number) }
            try await copy()
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// restic as another program on another machine would run it.
        @discardableResult
        func restic(_ arguments: [String], expecting exitCode: Int32 = 0) async throws -> String {
            let result = try await runner.run(
                [wrapper.path] + arguments,
                env: [
                    "HOME": root.path, "PATH": "/usr/bin:/bin", "RESTIC_CACHE_DIR": root.path + "/other-cache",
                    "RESTIC_PASSWORD": "synthetic", "RESTIC_FROM_PASSWORD": "synthetic",
                ],
                stdin: nil, currentDirectory: nil, onStdoutLine: nil, onStderrLine: nil, timeout: 120
            )
            #expect(result.exitCode == exitCode, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
            return String(decoding: result.stdout, as: UTF8.self)
        }

        func backUp(_ number: Int, host: String = "one") async throws {
            let file = set.sources[0] + "/file"
            try Data("content \(host) \(number)".utf8).write(to: URL(fileURLWithPath: file))
            try await restic([
                "-r", primary.repoURL, "backup", "--host", host, "--time", "2026-01-01 00:00:0\(number)", set.sources[0],
            ])
        }

        func copy() async throws {
            try await restic(["-r", mirror.repoURL, "copy", "--from-repo", primary.repoURL])
        }

        func ids(_ destination: Destination) async throws -> Set<String> {
            Set(try await restic(["-r", destination.repoURL, "list", "snapshots", "--no-lock"])
                .split(separator: "\n").map(String.init))
        }

        func engine() -> BackupEngine {
            let secrets = SyntheticPasswordStore()
            let restic = ResticRunner(resticPath: wrapper.path, paths: paths, secrets: secrets, runner: runner)
            return BackupEngine(
                config: AppConfig(resticPath: wrapper.path, sets: [set]), paths: paths, restic: restic,
                secrets: secrets, runStore: RunStore(paths: paths), stateStore: StateStore(paths: paths),
                reachability: Reachability(restic: restic), machineId: "machine-one"
            )
        }

        func plan() async throws -> RetentionPlan {
            try await engine().planRetentionUnchecked(set, issuingToken: true)
        }
    }

    private static func removals(_ plan: RetentionPlan, _ destination: Destination) -> Set<String> {
        Set(plan.destinations.first { $0.destination.id == destination.id }?.groups.flatMap { $0.remove.map(\.id) } ?? [])
    }

    @Test("a plan's exact ids leave both repositories, everything else stays, and the token works once")
    func planAndApply() async throws {
        let harness = try await Harness()
        // Two machines, so two groups in one repository.
        try await harness.backUp(6, host: "two")
        try await harness.copy()
        let before = [try await harness.ids(harness.mirror), try await harness.ids(harness.primary)]
        let plan = try await harness.plan()
        #expect(plan.excluded.isEmpty && plan.removeCount == 6)
        #expect([try await harness.ids(harness.mirror), try await harness.ids(harness.primary)] == before)

        let token = try #require(plan.token).value
        let report = try await harness.engine().applyRetentionUnchecked(harness.set, token: token)
        #expect(report.destinations.map(\.outcome) == [.applied, .applied])
        #expect(try await harness.ids(harness.mirror) == before[0].subtracting(Self.removals(plan, harness.mirror)))
        #expect(try await harness.ids(harness.primary) == before[1].subtracting(Self.removals(plan, harness.primary)))
        for destination in harness.set.destinations {
            try await harness.restic(["-r", destination.repoURL, "check", "--read-data"])
        }
        await #expect(throws: RetentionError.previewAlreadyUsed) {
            try await harness.engine().applyRetentionUnchecked(harness.set, token: token)
        }
        // And nothing is left to do.
        #expect(try await harness.plan().token == nil)
    }

    @Test("a backup after the plan refuses it, and no snapshot is lost")
    func staleAfterABackup() async throws {
        let harness = try await Harness()
        let token = try #require(try await harness.plan().token).value
        try await harness.backUp(6)
        let before = [try await harness.ids(harness.mirror), try await harness.ids(harness.primary)]
        await #expect(throws: RetentionError.self) {
            try await harness.engine().applyRetentionUnchecked(harness.set, token: token)
        }
        #expect([try await harness.ids(harness.mirror), try await harness.ids(harness.primary)] == before)
        // The mirror now lacks the new snapshot, so the next plan leaves it.
        #expect(try await harness.plan().excluded.map(\.reason) == [.behindPrimary])
    }

    @Test("a snapshot file restic cannot read refuses the plan and the apply")
    func damagedSnapshot() async throws {
        let harness = try await Harness()
        let token = try #require(try await harness.plan().token).value
        let id = try #require(try await harness.ids(harness.mirror).sorted().first)
        let file = URL(fileURLWithPath: harness.mirror.repoURL + "/snapshots/" + id)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data("damaged".utf8).write(to: file)
        await #expect(throws: RetentionError.self) {
            try await harness.engine().applyRetentionUnchecked(harness.set, token: token)
        }
        #expect(try await harness.ids(harness.primary).count == 5)
        #expect(try await harness.ids(harness.mirror).count == 5)
        #expect(try await harness.plan().excluded.map(\.reason) == [.unreadable])
    }
}

/// The one password of the throwaway repositories, printed by `echo`.
private struct SyntheticPasswordStore: SecretStore {
    let backend = SecretBackend.platformDefault
    let passwordCommandEnvironment: [String: String] = [:]
    func password(destId _: UUID) async throws -> String { "synthetic" }
    func setPassword(_: String, destId _: UUID) async throws {}
    func deletePassword(destId _: UUID) async throws {}
    func secretEnv(destId _: UUID) async throws -> [String: String] { [:] }
    func setSecretEnv(_: [String: String], destId _: UUID) async throws {}
    func deleteSecretEnv(destId _: UUID) async throws {}
    func passwordCommand(destId _: UUID) -> String { "/bin/echo synthetic" }
}
