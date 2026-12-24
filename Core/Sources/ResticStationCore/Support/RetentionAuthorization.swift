import Foundation

// MARK: - What a manual retention token authorizes (#82)

/// The exact deletions one `retention plan` authorizes, and everything they
/// depend on. Stored inside the ``PreviewToken`` in the owner-only index and
/// published nowhere.
///
/// Holds no secret and no repository URL: ids, digests, the policy and the
/// restic path.
struct RetentionAuthorization: Codable, Equatable, Sendable {
    /// Any other value refuses. A field this build does not know would be
    /// dropped by the decoder, so a new binding must raise this.
    static let currentVersion = 1

    /// The ``PreviewToken/patterns`` of a retention token. It survives a
    /// rewrite of the index by an older helper, which drops the unknown
    /// `retention` field, so such a token still belongs to no other
    /// operation.
    static let marker = ["retention-apply:v1"]

    let version: Int
    let policy: RetentionPolicy
    /// Canonical path and SHA-256 of the restic that made the plan. Not
    /// optional: a plan that could not identify its restic has no token.
    let resticExecutablePath: String
    let resticExecutableIdentity: String
    /// ``ResticRunner/addressingEnvironmentFingerprint()``.
    let environmentFingerprint: String
    /// In execution order: mirrors in config order, then the primary.
    let destinations: [RetentionAuthorizedDestination]

    /// Whether this can be executed at all. ``PreviewTokenStore`` refuses to
    /// issue or return one that cannot, so no later step has to handle it.
    var isWellFormed: Bool {
        guard version == Self.currentVersion, !policy.isEmpty,
              resticExecutablePath.hasPrefix("/"), !resticExecutableIdentity.isEmpty,
              destinations.last?.isPrimary == true,
              destinations.filter(\.isPrimary).count == 1,
              destinations.contains(where: { !$0.removeIDs.isEmpty }),
              Set(destinations.map(\.destinationId)).count == destinations.count,
              Set(destinations.map(\.repositoryId)).count == destinations.count else { return false }
        return destinations.allSatisfy(\.isWellFormed)
    }
}

extension RetentionAuthorization {
    /// Reads `version` first, and nothing more of any other version. Such an
    /// entry is not well formed, so it authorizes nothing, but it must not
    /// make the whole index undecodable: purge and reclaim keep their tokens
    /// there too, and a later version may rename or drop any other field.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            self.init(
                version: version, policy: RetentionPolicy(), resticExecutablePath: "",
                resticExecutableIdentity: "", environmentFingerprint: "", destinations: []
            )
            return
        }
        self.init(
            version: version,
            policy: try container.decode(RetentionPolicy.self, forKey: .policy),
            resticExecutablePath: try container.decode(String.self, forKey: .resticExecutablePath),
            resticExecutableIdentity: try container.decode(String.self, forKey: .resticExecutableIdentity),
            environmentFingerprint: try container.decode(String.self, forKey: .environmentFingerprint),
            destinations: try container.decode([RetentionAuthorizedDestination].self, forKey: .destinations)
        )
    }
}

/// One repository's part of a ``RetentionAuthorization``.
struct RetentionAuthorizedDestination: Codable, Equatable, Sendable {
    let destinationId: UUID
    let isPrimary: Bool
    /// From `restic cat config`.
    let repositoryId: String
    /// `Destination.pruneConfirmationFingerprint`: resolved URL, both
    /// environments, remote settings and the restic binary, as one digest.
    let effectiveDestinationFingerprint: String
    /// Complete ids, sorted. Together with `removeIDs` they are every
    /// snapshot the repository held.
    let keepIDs: [String]
    /// Complete ids, sorted. Empty when the plan removes nothing here.
    let removeIDs: [String]

    var allIDs: Set<String> { Set(keepIDs).union(removeIDs) }

    var isWellFormed: Bool {
        BackupEngine.isCompleteSnapshotID(repositoryId)
            && !effectiveDestinationFingerprint.isEmpty
            // The policy always keeps something, so an empty list here can
            // only be a damaged plan.
            && !keepIDs.isEmpty
            && keepIDs.allSatisfy(BackupEngine.isCompleteSnapshotID)
            && keepIDs == keepIDs.sorted() && removeIDs == removeIDs.sorted()
            && allIDs.count == keepIDs.count + removeIDs.count
            && (removeIDs.isEmpty || ResticCommand.forgetSnapshotsProblem(removeIDs) == nil)
    }
}
