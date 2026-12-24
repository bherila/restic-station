import Foundation

// MARK: - RetentionPlan

/// `retention plan` (#82): the exact snapshots manual retention would keep
/// and remove, in every repository of one set that can be judged now.
///
/// Produced only by ``BackupEngine/planRetention(_:)``, which changes no
/// repository.
public struct RetentionPlan: Sendable, Equatable {
    /// One repository the plan covers.
    public struct Entry: Sendable, Equatable {
        public let destination: Destination
        public let groups: [RetentionPreview.Group]
        public var keepCount: Int { groups.reduce(0) { $0 + $1.keep.count } }
        public var removeCount: Int { groups.reduce(0) { $0 + $1.remove.count } }
    }

    /// A mirror the plan leaves alone, and why. Never the primary: a problem
    /// there refuses the whole plan, because every mirror is judged by it.
    public struct Exclusion: Sendable, Equatable {
        /// Published names (`docs/cli-json.md` §Manual retention).
        public enum Reason: String, Sendable, Equatable, CaseIterable {
            case offline
            case behindPrimary = "behind_primary"
            case sameRepository = "same_repository"
            case unreadable
            case secretUnavailable = "secret_unavailable"
            case tooManyRemovals = "too_many_removals"
        }

        public let destination: Destination
        public let reason: Reason
        public let message: String
    }

    /// The live capability. Prints as a placeholder, so that describing a
    /// plan cannot put it in a log.
    public struct Token: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        public let value: String
        public let expiresAt: Date
        public var description: String { "Token(<redacted>, expiresAt: \(expiresAt))" }
        public var debugDescription: String { description }
    }

    public let setId: UUID
    public let policy: RetentionPolicy
    /// In the order an apply works: mirrors in config order, then the primary.
    public let destinations: [Entry]
    public let excluded: [Exclusion]
    /// `nil` when nothing would be removed, and always while
    /// ``ManualRetentionApplyAvailability`` is closed.
    public let token: Token?

    public var removeCount: Int { destinations.reduce(0) { $0 + $1.removeCount } }
}

// MARK: - RetentionApplyReport

/// What `retention apply` did, destination by destination, in execution
/// order. Returned whenever the token was spent, whatever happened then.
public struct RetentionApplyReport: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        /// Why this destination did not finish, beyond ``outcome``.
        public enum Failure: Sendable, Equatable {
            /// It no longer matched the plan just before the launch.
            case planChanged
            /// The run's audit evidence is incomplete, or an earlier
            /// destructive run's is.
            case auditIncomplete
            /// Run history could not be written, so restic was not started.
            case historyUnusable
            case failed
        }

        public let destinationId: UUID
        public let isPrimary: Bool
        public let outcome: RetentionOutcome
        public let plannedRemoveCount: Int
        /// How many of them are gone, when that is known.
        public let removedCount: Int?
        /// `nil` when no run was recorded for this destination.
        public let runId: String?
        public let failure: Failure?
        public let message: String?

        /// Whether a snapshot is gone from here, or may be.
        public var mayHaveChanged: Bool {
            switch outcome {
            case .applied, .removedNotPruned, .partiallyRemoved, .unknown: return true
            case .nothingRemoved, .notAttempted, .unchanged: return false
            }
        }

        var finished: Bool {
            failure == nil && (outcome == .applied || outcome == .unchanged)
        }
    }

    /// The first recorded run, which the later ones carry as their group.
    public let groupId: String?
    public let destinations: [Entry]

    public var isComplete: Bool { destinations.allSatisfy(\.finished) }

    /// The destination that stopped the request.
    public var stoppedAt: Entry? {
        destinations.first { !$0.finished && $0.outcome != .notAttempted }
    }
}

// MARK: - RetentionError

/// Why `retention plan` produced no plan, or `retention apply` stopped
/// before it spent the token. Nothing was removed in any of these cases.
/// None carries the token.
public enum RetentionError: Error, Sendable, Equatable {
    /// ``ManualRetentionApplyAvailability`` is closed.
    case unavailableInThisBuild
    /// The set has no retention policy, or one with no keep rule.
    case noRetentionPolicy
    /// `AppConfig.validate()` rejects such a set; checked anyway.
    case noPrimary
    /// Another operation holds the set lock, the destructive-operation gate
    /// or the token store.
    case busy
    case lockUnusable(String)
    /// The restic binary could not be identified, so nothing can be bound
    /// to it.
    case resticUnavailable
    /// Unknown, malformed, for another operation, or for another machine or
    /// set.
    case previewRequired
    case previewExpired
    /// Used, or invalidated by a mismatch.
    case previewAlreadyUsed
    /// Something the plan depended on changed. The token is spent.
    case previewStale(destinationId: UUID?, reason: String)
    case tokenStoreUnusable(String)
    /// A repository could not be read. The token is still good.
    case query(RepositoryQueryError)
    /// The repositories were read, and the plan may not be made or carried
    /// out.
    case refused(destinationId: UUID?, reason: String)
    /// An earlier destructive run has unresolved audit evidence.
    case auditBlocked(reason: String, runId: String)
    case historyUnusable(String)

    init(_ error: PreviewTokenError) {
        switch error {
        case .unavailable: self = .busy
        case .storeUnusable(let detail): self = .tokenStoreUnusable(detail)
        case .unknown: self = .previewRequired
        case .expired: self = .previewExpired
        case .alreadyUsed: self = .previewAlreadyUsed
        }
    }
}
