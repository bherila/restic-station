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
    /// the same from here, and the next backup run that copies to the mirror
    /// normally clears both.
    ///
    /// Not always at once. After a purge, versions before #238 copied every
    /// snapshot that was purged separately to the mirror a second time, and
    /// `forget --keep-last N` counts both. Such a mirror keeps fewer distinct
    /// snapshots than the primary until enough new backups have pushed the
    /// duplicates out of the newest N.
    case behind(missing: Int, total: Int)
    /// The primary listed no snapshots. "Every primary snapshot is on the
    /// mirror" is then true of any mirror at all, so it proves nothing.
    case primaryHasNoSnapshots
    /// Both destinations report one repository id. A repository always
    /// contains its own snapshots, so the comparison would be vacuous.
    case sameRepository
    /// The mirror's remote maintenance settings reach a repository with a
    /// different id from the one that was compared, so a prune there would
    /// change a repository nothing has been shown about.
    case remoteRepositoryDiffers
    /// The repository there has the id that was compared but not the same
    /// snapshots. Either it is an older or diverged copy of the mirror's
    /// files, or the mirror changed between the two reads; they look alike.
    case remoteSnapshotsDiffer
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
                + "The next backup run that copies to it normally clears this. After a purge, "
                + "with a \"keep last\" rule, it can take several runs."
        case .primaryHasNoSnapshots:
            return "The primary holds no snapshots, so nothing shows that mirror \"\(mirrorLabel)\" is caught up. "
                + "Check the primary before pruning the mirror."
        case .sameRepository:
            return "Mirror \"\(mirrorLabel)\" and its primary report the same repository id, so nothing here shows "
                + "that they are separate copies. Check both destinations' paths. A mirror made by copying the "
                + "primary's files also reports the primary's id, and cannot be reclaimed here."
        case .remoteRepositoryDiffers:
            return "Remote maintenance for mirror \"\(mirrorLabel)\" points at a different repository than the "
                + "mirror's own address, so it was not pruned. Check the SSH target and the remote repository "
                + "path in its remote maintenance settings."
        case .remoteSnapshotsDiffer:
            return "The repository in the remote maintenance settings of mirror \"\(mirrorLabel)\" does not list the "
                + "same snapshots as the mirror's own address, so it was not pruned. The mirror may have changed "
                + "during the check, so try again first. If this repeats, check that the SSH target and the remote "
                + "repository path lead to the mirror itself and not to a copy of its files."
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
    /// The id this snapshot was made from. Only for predicting what `copy`
    /// will recognise (``MirrorCopySelection``), never as proof of content.
    let original: String?
    let content: Content

    private enum CodingKeys: String, CodingKey {
        case id, original, tree, time, hostname, username, uid, gid, paths, excludes, tags
    }

    init(id: String, original: String? = nil, content: Content) {
        self.id = id
        self.original = original
        self.content = content
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try Self.hash(container, .id)
        original = try container.decodeIfPresent(String.self, forKey: .original)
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

// MARK: - What to copy to a mirror (#238)

/// Which snapshots a `restic copy` to a mirror should name.
///
/// `copy` skips a snapshot only when the mirror holds the same content *and*
/// the two agree on where it came from (`original`, or the id without one). A
/// purge rewrites the primary and the mirror separately, which breaks the
/// second half, so a plain `copy` then adds every purged snapshot to the
/// mirror again. `forget --keep-last N` counts both, and the mirror drops
/// snapshots the primary keeps.
enum MirrorCopySelection: Equatable, Sendable {
    /// Nothing would be duplicated: copy as asked.
    case asRequested
    /// Name exactly these, because the mirror listed the other `held`. That
    /// is true only of the moment it was read.
    case only([String], held: Int)
    /// The mirror holds everything, and `copy` would recognise none of it,
    /// so there is no id that could be named without duplicating it.
    case nothingToName
    /// The mirror's host filter excludes every snapshot in scope.
    case noneFromHost

    /// - Parameters:
    ///   - requested: the ids `copy` was to be given; empty for all.
    ///   - host: `RESTIC_HOST` as a copy of all snapshots would see it. A
    ///     copy that names ids has to run without it.
    init(requested: [String], host: String?, primary: [SnapshotRecord], mirror: [SnapshotRecord]) {
        let candidates = Self.candidates(requested: requested, host: host, primary: primary)
        // A plain copy exits successfully even when the mirror's host
        // matches nothing. An empty primary listing alone cannot show
        // that the filter excluded anything.
        if requested.isEmpty, host != nil, !primary.isEmpty, candidates.isEmpty {
            self = .noneFromHost
            return
        }
        // Requested, but no longer listed: still named, so that restic
        // answers for them as it always did.
        let listed = Set(primary.map(\.id))
        let unlisted = requested.filter { !listed.contains($0) }

        let onMirror = Dictionary(grouping: mirror, by: \.content)
        var missing: [String] = []
        var recognised: [String] = []
        var unrecognised = 0
        for snapshot in candidates {
            guard let same = onMirror[snapshot.content] else {
                missing.append(snapshot.id)
                continue
            }
            let origin = snapshot.original ?? snapshot.id
            if same.contains(where: { $0.id == origin || $0.original == origin }) {
                recognised.append(snapshot.id)
            } else {
                unrecognised += 1
            }
        }

        // A copy that names ids runs without `RESTIC_HOST`, so what the
        // variable excludes has to be left out here. Otherwise it reaches a
        // mirror whose purge, which does obey the variable, never saw the
        // unpurged originals (#242).
        let excluded = Set(requested).count > candidates.count + unlisted.count
        guard unrecognised > 0 || excluded else {
            self = .asRequested
            return
        }
        // Without any id `copy` takes every snapshot, so with nothing to
        // copy it is given one that it will skip.
        let named = missing + unlisted
        let held = candidates.count - missing.count
        if named.isEmpty, candidates.isEmpty {
            self = .noneFromHost
        } else if named.isEmpty {
            self = recognised.last.map { .only([$0], held: held) } ?? .nothingToName
        } else {
            self = .only(named, held: held)
        }
    }

    /// The primary's snapshots that a copy with these arguments is about.
    static func candidates(requested: [String], host: String?, primary: [SnapshotRecord]) -> [SnapshotRecord] {
        let wanted = Set(requested)
        return primary.filter {
            (wanted.isEmpty || wanted.contains($0.id)) && (host == nil || $0.content.hostname == host)
        }
    }

    enum AfterCopy: Equatable, Sendable {
        case complete
        /// The mirror lacks this many snapshots that the copy was to leave there.
        case incomplete(Int)
        /// It lacks only snapshots that reached the primary after the choice.
        case overtaken(Int)
    }

    /// Whether the mirror, read again after the copy, has every snapshot of
    /// any reading of the primary, `considered` being the earlier ones. One
    /// that the later reading lacks still
    /// counts: before 0.20 restic leaves out a snapshot it cannot read without
    /// an error, so its absence does not prove that it was removed.
    static func afterCopy(
        considered: Set<SnapshotRecord.Content>, primary: [SnapshotRecord], mirror: [SnapshotRecord]
    ) -> AfterCopy {
        let held = Set(mirror.map(\.content))
        let overlooked = considered.subtracting(held).count
        if overlooked > 0 { return .incomplete(overlooked) }
        let new = Set(primary.map(\.content)).subtracting(held).count
        return new == 0 ? .complete : .overtaken(new)
    }
}
