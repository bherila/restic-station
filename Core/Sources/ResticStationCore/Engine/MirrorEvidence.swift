import Foundation

// MARK: - Live evidence that a mirror is caught up to its primary (#111)

/// Why a mirror may not be pruned. Every case is a *negative* answer reached
/// from complete listings of both repositories; a listing that could not be
/// obtained or read in full is a ``RepositoryQueryError`` instead. Neither
/// ever reads as "caught up".
public enum MirrorRefusal: Equatable, Sendable {
    /// `missing` of the primary's `total` snapshots have no counterpart on
    /// the mirror. Usually a copy it missed. The other cause is a cleanup
    /// that applied retention to the mirror and then failed, or was stopped,
    /// before the primary: retention always runs on mirrors first, so the
    /// primary still holds what the mirror has already dropped. The two look
    /// the same from here and have one remedy. The next backup run copies
    /// the missing snapshots back, and its cleanup then reaches the primary.
    case behind(missing: Int, total: Int)
    /// The primary listed no snapshots. "Every primary snapshot is on the
    /// mirror" is then true of any mirror at all, so it proves nothing.
    case primaryHasNoSnapshots
    /// Both destinations report one repository id. A repository always
    /// contains its own snapshots, so the comparison would be vacuous.
    case sameRepository
    /// The set has no primary to compare with (`AppConfig.validate()`
    /// rejects such a set; checked anyway).
    case noPrimary

    /// One sentence that names the mirror and what to do.
    public func message(mirrorLabel: String) -> String {
        switch self {
        case .behind(let missing, let total):
            return "Mirror \"\(mirrorLabel)\" is behind its primary: \(missing) of the primary's \(total) "
                + "snapshot\(total == 1 ? " is" : "s are") not on it. "
                + "It may have missed a copy, or a cleanup may have finished on the mirror but not on the primary. "
                + "A backup run that completes, including its copy and cleanup, clears both."
        case .primaryHasNoSnapshots:
            return "The primary holds no snapshots, so nothing shows that mirror \"\(mirrorLabel)\" is caught up. "
                + "Check the primary before pruning the mirror."
        case .sameRepository:
            return "Mirror \"\(mirrorLabel)\" and its primary are the same repository, so it is not a second copy. "
                + "Check both destinations' paths."
        case .noPrimary:
            return "The backup set has no primary destination to compare mirror \"\(mirrorLabel)\" with."
        }
    }
}

/// One repository as read during a single proof.
struct RepositoryEvidence: Equatable, Sendable {
    let repositoryId: String
    let snapshots: [SnapshotRecord]

    /// `nil` when `mirror` is caught up to `primary`: they are different
    /// repositories, the primary has at least one snapshot, and every one of
    /// them has a counterpart on the mirror (``SnapshotRecord/Content``).
    ///
    /// One-directional on purpose. A mirror may hold more than its primary:
    /// older snapshots the primary has already forgotten, or both the old
    /// and the new form of a rewritten one.
    static func refusal(primary: RepositoryEvidence, mirror: RepositoryEvidence) -> MirrorRefusal? {
        guard primary.repositoryId != mirror.repositoryId else { return .sameRepository }
        guard !primary.snapshots.isEmpty else { return .primaryHasNoSnapshots }
        let held = Set(mirror.snapshots.map(\.content))
        let missing = primary.snapshots.filter { !held.contains($0.content) }.count
        return missing == 0 ? nil : .behind(missing: missing, total: primary.snapshots.count)
    }
}

/// One element of `restic snapshots --json`, decoded for comparison across
/// repositories. Separate from ``Snapshot``, which is for display: here a
/// missing or malformed field must fail the whole listing, and the tree and
/// the untouched time string matter.
struct SnapshotRecord: Decodable, Equatable, Sendable {
    /// What a snapshot *is*, apart from which repository holds it.
    ///
    /// `tree` is the SHA-256 that addresses the snapshot's root directory
    /// and, through it, every name, attribute and content chunk below.
    /// `restic copy` writes the snapshot only after all of those are in the
    /// destination, and moves chunks verbatim, so the tree id is equal in
    /// both repositories. The other fields are the ones restic's own `copy`
    /// compares before it skips a snapshot as already present (`time`,
    /// `hostname`, `username`, `uid`, `gid`, `paths`, `excludes`, `tags`).
    ///
    /// **The snapshot id and `original` are deliberately not compared.**
    /// Verified against restic 0.19.1 (`docs/restic-cli.md` §Matching a
    /// mirror's snapshots to its primary's):
    ///
    /// - A copy has a new id, and its `original` is the source's `original`
    ///   when it has one, otherwise the source's id. So "`original` is a
    ///   primary snapshot id" misses every tagged or rewritten snapshot.
    /// - `original` survives a rewrite's change of content. A mirror still
    ///   holding the *unpurged* copy shares its `original` with the
    ///   primary's rewritten snapshot, so matching on it alone would call a
    ///   mirror with different content caught up.
    /// - `rewrite` sets `original` to the id it replaced. Purging the
    ///   primary and the mirror separately, as this app does, leaves equal
    ///   content under unrelated `original`s.
    ///
    /// Equal content is the property that matters, so it is what is tested.
    struct Content: Hashable, Sendable {
        let tree: String
        /// Restic's string, not a `Date`: `copy` and `rewrite` keep it byte
        /// for byte, and parsing would round the nanoseconds away.
        let time: String
        let hostname: String
        let username: String
        /// Restic omits a zero uid or gid.
        let uid: UInt32
        let gid: UInt32
        /// Sorted, as are `tags`: restic compares both as sets, and a
        /// stricter rule here would refuse a mirror no `copy` can improve.
        let paths: [String]
        let excludes: [String]
        let tags: [String]
    }

    let id: String
    let content: Content

    private enum CodingKeys: String, CodingKey {
        case id, tree, time, hostname, username, uid, gid, paths, excludes, tags
    }

    init(id: String, content: Content) {
        self.id = id
        self.content = content
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try Self.hash(container, .id)
        content = Content(
            tree: try Self.hash(container, .tree),
            time: try container.decode(String.self, forKey: .time),
            hostname: try container.decodeIfPresent(String.self, forKey: .hostname) ?? "",
            username: try container.decodeIfPresent(String.self, forKey: .username) ?? "",
            uid: try container.decodeIfPresent(UInt32.self, forKey: .uid) ?? 0,
            gid: try container.decodeIfPresent(UInt32.self, forKey: .gid) ?? 0,
            paths: try container.decode([String].self, forKey: .paths).sorted(),
            excludes: try container.decodeIfPresent([String].self, forKey: .excludes) ?? [],
            tags: (try container.decodeIfPresent([String].self, forKey: .tags) ?? []).sorted()
        )
    }

    private static func hash(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) throws -> String {
        let value = try container.decode(String.self, forKey: key)
        guard BackupEngine.isCompleteSnapshotID(value) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: container, debugDescription: "\(key.stringValue) is not a complete restic hash"
            )
        }
        return value
    }
}
