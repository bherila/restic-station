import Foundation

// MARK: - The policy dry run, read for deciding what may be deleted (#82)

/// One group of `restic forget --json --dry-run`.
///
/// Separate from ``ForgetResult``, which is for display and tolerates what
/// it does not know. Here every snapshot is a strict ``SnapshotRecord``, and
/// both lists must be in the answer: restic writes `null` for an empty list,
/// so a list that is absent means the answer is not the one expected.
struct RetentionPlanGroup: Decodable, Equatable, Sendable {
    let keep: [SnapshotRecord]
    let remove: [SnapshotRecord]

    var records: [SnapshotRecord] { keep + remove }

    private enum CodingKeys: String, CodingKey {
        case keep, remove
    }

    init(keep: [SnapshotRecord], remove: [SnapshotRecord]) {
        self.keep = keep
        self.remove = remove
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Not `decodeIfPresent`, which reads an absent key as an empty list.
        keep = try container.decode([SnapshotRecord]?.self, forKey: .keep) ?? []
        remove = try container.decode([SnapshotRecord]?.self, forKey: .remove) ?? []
    }

    /// Every group in the dry run's whole stdout, or a thrown error.
    ///
    /// restic prints nothing at all when no snapshot was considered (an empty
    /// repository, or a `RESTIC_HOST` that matches none), so no output is no
    /// groups. The caller compares the result with the repository's own list
    /// of snapshot files, which is what tells those two apart.
    static func decodeAll(stdout: String) throws -> [RetentionPlanGroup] {
        guard !stdout.allSatisfy(\.isWhitespace) else { return [] }
        return try JSONDecoder().decode([RetentionPlanGroup].self, from: Data(stdout.utf8))
    }
}

// MARK: - One repository's plan

/// What the policy would keep and remove in one repository, with the reads
/// it was made from. Only ``make(repositoryId:groups:listedIDs:)`` builds
/// one, so a plan that was not checked for completeness cannot exist.
struct RetentionRepositoryPlan: Equatable, Sendable {
    let repositoryId: String
    let groups: [RetentionPlanGroup]
    /// Sorted.
    let keepIDs: [String]
    /// Sorted.
    let removeIDs: [String]

    /// The same reads as evidence for #111's mirror rule.
    var evidence: RepositoryEvidence {
        RepositoryEvidence(repositoryId: repositoryId, snapshots: groups.flatMap(\.records))
    }

    enum Problem: Error, Equatable, Sendable {
        /// The dry run did not name `count` of the repository's snapshots:
        /// restic could not read them, another machine added them between
        /// the two reads, or `RESTIC_HOST` hid them.
        case notCovered(count: Int, total: Int)
        /// The dry run named snapshots the repository no longer lists.
        case vanished
        /// One snapshot is in two groups, or both kept and removed.
        case ambiguous
        /// The policy would keep nothing in some group.
        case groupKeepsNothing
        case tooManyRemovals(Int)
    }

    /// - Parameter listedIDs: every snapshot file in the repository, by
    ///   name. restic before 0.20 leaves a snapshot it cannot read out of a
    ///   dry run and still exits 0, so the dry run alone proves nothing.
    static func make(
        repositoryId: String,
        groups: [RetentionPlanGroup],
        listedIDs: Set<String>
    ) -> Result<RetentionRepositoryPlan, Problem> {
        let named = groups.flatMap { $0.records.map(\.id) }
        let namedSet = Set(named)
        guard namedSet.count == named.count else { return .failure(.ambiguous) }
        let uncovered = listedIDs.subtracting(namedSet).count
        guard uncovered == 0 else {
            return .failure(.notCovered(count: uncovered, total: listedIDs.count))
        }
        guard namedSet == listedIDs else { return .failure(.vanished) }
        guard groups.allSatisfy({ !$0.keep.isEmpty }) else { return .failure(.groupKeepsNothing) }
        let removeIDs = groups.flatMap { $0.remove.map(\.id) }.sorted()
        guard removeIDs.count <= ResticCommand.maximumForgetSnapshotIDs else {
            return .failure(.tooManyRemovals(removeIDs.count))
        }
        return .success(RetentionRepositoryPlan(
            repositoryId: repositoryId,
            groups: groups,
            keepIDs: groups.flatMap { $0.keep.map(\.id) }.sorted(),
            removeIDs: removeIDs
        ))
    }

    private init(repositoryId: String, groups: [RetentionPlanGroup], keepIDs: [String], removeIDs: [String]) {
        self.repositoryId = repositoryId
        self.groups = groups
        self.keepIDs = keepIDs
        self.removeIDs = removeIDs
    }
}

// MARK: - Is the authorized plan still the plan?

/// Why a repository no longer matches what was authorized.
enum RetentionPlanMismatch: Equatable, Sendable {
    case differentRepository
    case snapshotsChanged
    /// The same snapshots, but the policy would now choose others.
    case selectionChanged

    /// - Returns: `nil` when removing exactly `authorized.removeIDs` is
    ///   still what the policy asks for.
    ///
    /// **This can only refuse.** The ids that are deleted are always the
    /// authorized ones, never the fresh ones.
    ///
    /// Not plain equality of the two removal lists. restic orders snapshots
    /// with equal times differently from one run to the next, so a policy
    /// that keeps one of a pair names either (docs/restic-cli.md §forget by
    /// id). What must be equal is how many are removed at each time in each
    /// group. The time is restic's own string: a parsed `Date` drops the
    /// nanoseconds, and would call different times equal.
    static func between(
        authorized: RetentionAuthorizedDestination,
        fresh: RetentionRepositoryPlan
    ) -> RetentionPlanMismatch? {
        guard authorized.repositoryId == fresh.repositoryId else { return .differentRepository }
        guard authorized.allIDs == Set(fresh.keepIDs).union(fresh.removeIDs) else { return .snapshotsChanged }
        let authorizedRemovals = Set(authorized.removeIDs)
        for group in fresh.groups {
            let removed = group.records.filter { authorizedRemovals.contains($0.id) }
            guard removed.count < group.records.count,
                  countsByTime(removed) == countsByTime(group.remove) else { return .selectionChanged }
        }
        return nil
    }

    private static func countsByTime(_ records: [SnapshotRecord]) -> [String: Int] {
        records.reduce(into: [:]) { $0[$1.content.time, default: 0] += 1 }
    }
}

// MARK: - What a finished command did

/// What one destination's `forget` changed, established by listing the
/// repository afterwards. The exit code cannot say: exit 1 may mean that
/// every snapshot is gone and only the prune failed, exit 3 that some are.
public enum RetentionOutcome: String, Codable, Equatable, Sendable, CaseIterable {
    /// Every authorized snapshot is gone and restic exited 0.
    case applied
    /// Every authorized snapshot is gone, but the space was not reclaimed.
    case removedNotPruned
    case partiallyRemoved
    case nothingRemoved
    /// The repository could not be listed afterwards, or a snapshot that was
    /// to stay is missing. Must be treated as changed.
    case unknown
    /// An earlier destination stopped the request.
    case notAttempted
    /// The plan had nothing to remove here.
    case unchanged

    /// - Parameters:
    ///   - exitCode: `nil` when restic's result was never seen.
    ///   - live: every id in the repository now, or `nil` if it could not
    ///     be listed.
    /// - Returns: the outcome, and how many authorized ids are gone when
    ///   that is known.
    static func settle(
        exitCode: Int32?,
        authorized: RetentionAuthorizedDestination,
        live: Set<String>?
    ) -> (outcome: RetentionOutcome, removed: Int?) {
        guard let live else { return (.unknown, nil) }
        let remaining = authorized.removeIDs.filter(live.contains).count
        let removed = authorized.removeIDs.count - remaining
        guard live.isSuperset(of: authorized.keepIDs) else { return (.unknown, removed) }
        if remaining == 0 { return (exitCode == 0 ? .applied : .removedNotPruned, removed) }
        return (removed == 0 ? .nothingRemoved : .partiallyRemoved, removed)
    }
}
