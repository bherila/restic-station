import Foundation
@testable import ResticStationCore

/// A small stateful restic for the manual retention tests (#82): real
/// repositories change under it, so a test can check *what is left* instead
/// of only which commands ran.
///
/// Behaviour copied from restic 0.19.1 and 0.20 (`docs/restic-cli.md`
/// §forget by id): ids override the policy, a `list` answers during another
/// restic's lock only with `--no-lock`, and an unreadable snapshot is left
/// out of a dry run that still exits 0.
final class FakeRetentionRestic: ProcessRunning, @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        let id: String
        let tree: String
        let time: String
        let host: String
    }

    struct Repository: Sendable {
        var id: String
        var snapshots: [Snapshot]
        /// Files the policy dry run cannot read (0.19: omitted, exit 0),
        /// which it notices only with `--no-cache`.
        var damaged: Set<String> = []
        /// Another restic's lock. `unlock` removes it.
        var locked = false
        /// Newest-first ties are broken the other way round each dry run.
        var shufflesTies = false
        var dryRuns = 0

        var ids: Set<String> { Set(snapshots.map(\.id)) }
    }

    /// What a deleting `forget` does instead of succeeding.
    enum Fault: Sendable, Equatable {
        /// Exit 3: these ids stay, the rest go, no prune.
        case cannotRemove(Set<String>)
        /// Exit 1 with every id gone.
        case pruneFails
        /// Exit 1 with nothing removed.
        case refuses
        /// restic is killed after the ids are gone, leaving its lock.
        case timesOutAfterRemoving
        case timesOutBeforeRemoving
        case doesNotLaunch
        /// Exit 0 although nothing was removed.
        case claimsSuccess
        /// Exit 11.
        case locked
    }

    struct Call: Sendable {
        let argv: [String]
        let env: [String: String]
        var repo: String { argv.count > 2 ? argv[2] : "" }
        var command: [String] { Array(argv.dropFirst(3)) }
        var isDryRun: Bool { command.contains("--dry-run") }
        /// Anything that removes data.
        var isDestructive: Bool {
            guard let verb = command.first else { return false }
            return ["forget", "prune", "rewrite"].contains(verb) && !isDryRun
        }
    }

    private let lock = NSRecursiveLock()
    private var _repositories: [String: Repository] = [:]
    private var _calls: [Call] = []
    private var _faults: [String: [Fault]] = [:]
    private var _before: ((Call, FakeRetentionRestic) -> Void)?
    private var _failures: [(matches: (Call) -> Bool, exitCode: Int32)] = []

    private func locking<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    subscript(repo: String) -> Repository {
        get { locking { _repositories[repo]! } }
        set { locking { _repositories[repo] = newValue } }
    }

    var calls: [Call] { locking { _calls } }
    var destructive: [Call] { calls.filter(\.isDestructive) }

    /// Runs before each command, after it was recorded.
    func before(_ hook: ((Call, FakeRetentionRestic) -> Void)?) { locking { _before = hook } }
    /// Queued for the next deleting `forget` on `repo`, one each.
    func fault(_ repo: String, _ faults: Fault...) { locking { _faults[repo, default: []] += faults } }
    /// Every matching command exits with `exitCode`, until cleared.
    func fail(_ exitCode: Int32, _ matches: @escaping (Call) -> Bool) {
        locking { _failures.append((matches, exitCode)) }
    }
    func clearFailures() { locking { _failures = [] } }
    func clearCalls() { locking { _calls = [] } }

    static func hash(_ text: String) -> String { SHA256Digest.hex(Data(text.utf8)) }

    /// Snapshot `number` as stored in `repo`: the content is the same in
    /// every repository, the id is not.
    static func snapshot(_ number: Int, in repo: String, host: String = "one", time: String? = nil) -> Snapshot {
        Snapshot(
            id: hash("\(repo)#\(host)#\(number)"), tree: hash("tree \(host) \(number)"),
            time: time ?? String(format: "2026-01-01T00:%02d:00.123456789Z", number), host: host
        )
    }

    func run(
        _ argv: [String],
        env: [String: String]?,
        stdin _: Data?,
        currentDirectory _: String?,
        onStdoutLine: (@Sendable (String) -> Void)?,
        onStderrLine: (@Sendable (String) -> Void)?,
        timeout _: TimeInterval?
    ) async throws -> ProcessResult {
        let answer = try answer(Call(argv: argv, env: env ?? [:]))
        answer.out.split(separator: "\n").forEach { onStdoutLine?(String($0)) }
        answer.err.split(separator: "\n").forEach { onStderrLine?(String($0)) }
        return ProcessResult(exitCode: answer.exit, stdout: Data(answer.out.utf8), stderr: Data(answer.err.utf8))
    }

    private func answer(_ call: Call) throws -> (exit: Int32, out: String, err: String) {
        let hook = locking { () -> ((Call, FakeRetentionRestic) -> Void)? in
            _calls.append(call)
            return _before
        }
        hook?(call, self)
        return try locking {
            if let failure = _failures.first(where: { $0.matches(call) }) {
                return (failure.exitCode, "", "fake failure\n")
            }
            guard var repository = _repositories[call.repo] else { return (10, "", "no repository\n") }
            defer { _repositories[call.repo] = repository }
            switch call.command.first {
            case "cat":
                return (0, #"{"version":2,"id":"\#(repository.id)","chunker_polynomial":"3"}"# + "\n", "")
            case "list":
                if repository.locked, !call.command.contains("--no-lock") { return (11, "", "locked\n") }
                return (0, repository.snapshots.map { $0.id + "\n" }.joined(), "")
            case "unlock":
                repository.locked = false
                return (0, "", "")
            case "forget" where call.isDryRun:
                if repository.locked { return (11, "", "locked\n") }
                return (0, Self.dryRun(&repository, call), "")
            case "forget":
                return try forget(&repository, call)
            default:
                return (0, "", "")
            }
        }
    }

    private static func dryRun(_ repository: inout Repository, _ call: Call) -> String {
        repository.dryRuns += 1
        let keepLast = call.command.firstIndex(of: "--keep-last").map { Int(call.command[$0 + 1])! } ?? 0
        var groups: [String] = []
        let cached = !call.command.contains("--no-cache")
        let readable = repository.snapshots.filter { cached || !repository.damaged.contains($0.id) }
        for host in Set(readable.map(\.host)).sorted() where call.env["RESTIC_HOST"].map({ $0 == host }) ?? true {
            var members = Array(readable.filter { $0.host == host }.enumerated())
            let flip = repository.shufflesTies && repository.dryRuns.isMultiple(of: 2)
            members.sort { left, right in
                left.element.time == right.element.time
                    ? (left.offset < right.offset) != flip
                    : left.element.time > right.element.time
            }
            let ordered = members.map(\.element)
            func list(_ part: ArraySlice<Snapshot>) -> String {
                part.isEmpty ? "null" : "[" + part.map(json).joined(separator: ",") + "]"
            }
            groups.append(#"{"tags":null,"host":"\#(host)","paths":["/data"],"#
                + #""keep":\#(list(ordered.prefix(keepLast))),"remove":\#(list(ordered.dropFirst(keepLast))),"#
                + #""reasons":[]}"#)
        }
        return groups.isEmpty ? "" : "[" + groups.joined(separator: ",") + "]\n"
    }

    private static func json(_ snapshot: Snapshot) -> String {
        #"{"time":"\#(snapshot.time)","tree":"\#(snapshot.tree)","paths":["/data"],"hostname":"\#(snapshot.host)","#
            + #""username":"u","id":"\#(snapshot.id)","short_id":"\#(snapshot.id.prefix(8))"}"#
    }

    private func forget(_ repository: inout Repository, _ call: Call) throws -> (exit: Int32, out: String, err: String) {
        let named = Set(call.command.filter { $0.count == 64 })
        func remove(_ ids: Set<String>) { repository.snapshots.removeAll { ids.contains($0.id) } }
        let fault = _faults[call.repo]?.isEmpty == false ? _faults[call.repo]!.removeFirst() : nil
        switch fault {
        case nil:
            if repository.locked { return (11, "", "locked\n") }
            remove(named)
            return (0, "", "")
        case .cannotRemove(let kept):
            remove(named.subtracting(kept))
            return (3, "", "unable to remove a snapshot\n")
        case .pruneFails:
            remove(named)
            return (1, "", "Fatal: prune failed\n")
        case .refuses:
            return (1, "", "Fatal: refused\n")
        case .timesOutAfterRemoving:
            remove(named)
            repository.locked = true
            throw ProcessRunnerError.timeout
        case .timesOutBeforeRemoving:
            throw ProcessRunnerError.timeout
        case .doesNotLaunch:
            throw ProcessRunnerError.launchFailed("fake: no such file")
        case .claimsSuccess:
            return (0, "", "")
        case .locked:
            return (11, "", "locked\n")
        }
    }
}
