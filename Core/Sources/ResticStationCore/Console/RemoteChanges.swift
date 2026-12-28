import Foundation

/// Fetching what someone on the console wants changed, and doing or refusing
/// it here (`docs/web-console.md` §Changes from the console).
///
/// All of it happens under `console.lock`. A change is saved only over the
/// exact `config.json` that it was checked against.
extension ConsoleService {
    /// Turns it on or off. `connection` is the one that someone here agreed
    /// to it for: another one since then needs its own yes.
    public func allowChanges(_ allowed: Bool, over connection: UUID) throws {
        let lock = store.lock
        try acquire(lock)
        defer { lock.release() }
        guard var current = try store.load(), !current.ended, current.secretId == connection else {
            throw ConsoleError.notConnectedHere
        }
        current.permission = allowed ? current.permission ?? UUID() : nil
        current.waitingChanges = nil
        try store.save(current)
    }

    /// A change that needs a yes, and everything that the yes is for.
    public struct WaitingChange: Sendable {
        public let change: RemoteChange
        public let reasons: [RemoteChange.Reason]
        public let before: RemoteSettings
        public let after: RemoteSettings
        /// The set as it would be backed up on this computer.
        public let set: BackupSet
        let connection: UUID
        let permission: UUID?
        /// The `config.json` and `machine.json` that it was checked against.
        let config: String
        let machine: String
    }

    public enum Decision: Equatable, Sendable {
        case applied
        case refused(RemoteChange.Refusal)
        /// Taken back on the console, or replaced by another one.
        case gone
        /// Someone here was quicker.
        case decidedAlready
        /// The settings here aren't the ones that were shown any more.
        case changedMeanwhile
    }

    /// Fetches the changes, does those that need no yes, and returns the others.
    public func waitingChanges() async throws -> [WaitingChange] {
        try await connected { try await handleChanges($0, key: $1, until: .distantFuture) }
    }

    /// Does what someone here said about a change that they were shown.
    ///
    /// A yes counts for exactly that change over exactly those settings. Both
    /// are looked at again, because the person may have taken their time.
    public func decide(_ waiting: WaitingChange, yes: Bool) async throws -> Decision {
        try await connected { connection, key in
            guard connection.secretId == waiting.connection, connection.permission == waiting.permission else { return .gone }
            let change = waiting.change
            var log = try RemoteChangeLog.load(paths)
            guard log[change, over: connection.secretId] == nil else { return .decidedAlready }
            guard yes else {
                try refuse(change, .saidNo, setName: waiting.before.name, over: connection, in: &log)
                try? await answer(change, "refused", .saidNo, over: connection, key: key)
                return .refused(.saidNo)
            }
            guard try await fetchChanges(connection, key: key).contains(change) else { return .gone }
            let snapshot = try ConfigStore(paths: paths).snapshotWithoutMigrating()
            guard snapshot.fingerprint == waiting.config, machineFile == waiting.machine, let machine = try RemoteSettings.machineId(paths: paths),
                  case .needsYes(let config, waiting.reasons) = change.plan(
                      in: snapshot.config, for: machine, state: scheduleState, now: now()
                  ), RemoteSettings.all(in: config, for: machine)[change.setId] == waiting.after
            else { return .changedMeanwhile }
            do {
                try apply(change, config, over: snapshot.fingerprint, from: waiting.before, approved: true, connection, in: &log)
            } catch let error as ConfigStoreError where error.leftUntouched {
                return .changedMeanwhile
            }
            try? await answer(change, "applied", over: connection, key: key)
            return .applied
        }
    }

    // MARK: -

    private var machineFile: String { ConfigStore(paths: paths).machineFileFingerprint() }
    private var scheduleState: ScheduleStateReadResult { StateStore(paths: paths).readScheduleStateResult() }

    private func connected<T: Sendable>(_ body: (ConsoleConnection, String) async throws -> T) async throws -> T {
        let lock = store.lock
        // A check-in, such as the one after the last review, is usually done
        // within seconds.
        var tries = 0
        while true {
            do {
                try acquire(lock)
                break
            } catch ConsoleError.busy where tries < 20 {
                tries += 1
                try await pause(0.5)
            }
        }
        defer { lock.release() }
        guard let connection = try store.load(), !connection.ended, connection.confirmed else { throw ConsoleError.notConnectedHere }
        guard connection.allowsChanges else { throw ConsoleError.changesOff }
        guard let identity else { throw ConsoleError.noIdentity }
        guard connection.computer == identity else { throw ConsoleError.copied }
        guard let key = try? await secrets.password(destId: connection.secretId) else { throw ConsoleError.keyUnreadable }
        return try await body(connection, key)
    }

    /// - Returns: the ones that wait for a yes.
    func handleChanges(_ connection: ConsoleConnection, key: String, until deadline: Date) async throws -> [WaitingChange] {
        let changes = try await fetchChanges(connection, key: key)
        guard !changes.isEmpty else { return [] }
        var log = try RemoteChangeLog.load(paths)
        var needYes: [RemoteChange] = []
        var sets: Set<UUID> = []
        for change in changes where now() < deadline {
            // Its answer got lost. What was decided stays decided.
            if let known = log[change, over: connection.secretId], known.outcome != .started {
                try await answer(change, known.outcome.rawValue, known.refusal, over: connection, key: key)
                continue
            }
            // A console has one for each set. Any others wait for the next time.
            guard sets.insert(change.setId).inserted else { continue }
            let snapshot = try ConfigStore(paths: paths).snapshotWithoutMigrating()
            let machine = try RemoteSettings.machineId(paths: paths)
            let before = machine.flatMap { RemoteSettings.all(in: snapshot.config, for: $0)[change.setId] }
            let plan = change.plan(in: snapshot.config, for: machine, state: scheduleState, now: now())
            // Whether it was saved isn't known. Doing it again could undo what
            // someone here did since. They can ask for it again.
            if log[change, over: connection.secretId] != nil, plan != .nothingToDo {
                try await answer(change, "refused", .interrupted, over: connection, key: key)
                continue
            }
            switch plan {
            case .refused(let why):
                try refuse(change, why, setName: before?.name, over: connection, in: &log)
                try await answer(change, "refused", why, over: connection, key: key)
            case .nothingToDo:
                // Either saved before an interruption, or done here by hand.
                if var started = log[change, over: connection.secretId] {
                    started.outcome = .applied
                    log[change, over: connection.secretId] = started
                    try log.save(paths)
                }
                try await answer(change, "applied", over: connection, key: key)
            case .byItself(let config):
                guard let before else { continue }
                try apply(change, config, over: snapshot.fingerprint, from: before, approved: false, connection, in: &log)
                try await answer(change, "applied", over: connection, key: key)
            case .needsYes: needYes.append(change)
            }
        }

        // Last, because a yes counts only for the file as it is now, with
        // everything in it that was done above.
        guard !needYes.isEmpty else { return [] }
        let snapshot = try ConfigStore(paths: paths).snapshotWithoutMigrating(), machineFile = machineFile
        guard let machine = try RemoteSettings.machineId(paths: paths) else { return [] }
        var waiting: [WaitingChange] = []
        for change in needYes where now() < deadline {
            guard case .needsYes(let config, let reasons) = change.plan(in: snapshot.config, for: machine, state: scheduleState, now: now()),
                  let before = RemoteSettings.all(in: snapshot.config, for: machine)[change.setId],
                  let after = RemoteSettings.all(in: config, for: machine)[change.setId],
                  let set = config.resolved(for: machine).config.sets.first(where: { $0.id == change.setId }) else { continue }
            waiting.append(WaitingChange(
                change: change, reasons: reasons, before: before, after: after, set: set, connection: connection.secretId,
                permission: connection.permission, config: snapshot.fingerprint, machine: machineFile
            ))
            try await answer(change, "waiting", over: connection, key: key)
        }
        return waiting
    }

    private func fetchChanges(_ connection: ConsoleConnection, key: String) async throws -> [RemoteChange] {
        let answer = try await client.send("GET", "/settings-changes", address: connection.address, key: key)
        if answer.saysNotConnected { throw ConsoleError.notConnected }
        if answer.status == 404 { return [] } // a console from before this
        guard answer.status == 200 else { throw Self.failure(answer) }
        return try RemoteChange.read(answer.body)
    }

    private func answer(
        _ change: RemoteChange, _ what: String, _ why: RemoteChange.Refusal? = nil, over connection: ConsoleConnection, key: String
    ) async throws {
        let answer = try await client.send(
            "POST", "/settings-changes/\(change.id)/answer", address: connection.address, key: key,
            body: JSONEncoder().encode(["answer": what, "reason": why?.rawValue].compactMapValues { $0 })
        )
        if answer.saysNotConnected { throw ConsoleError.notConnected }
        // 404: the console doesn't want to know any more.
        guard answer.status == 204 || answer.status == 404 else { throw Self.failure(answer) }
    }

    private func refuse(
        _ change: RemoteChange, _ why: RemoteChange.Refusal, setName: String?, over connection: ConsoleConnection,
        in log: inout RemoteChangeLog
    ) throws {
        log[change, over: connection.secretId] = RemoteChangeLog.Entry(
            at: now(), connection: connection.secretId, changeId: change.id, setId: change.setId, setName: setName,
            askedBy: change.askedBy, outcome: .refused, refusal: why, approved: false
        )
        try log.save(paths)
    }

    /// In the log first. An interruption then leaves a line without an end,
    /// never a change that nothing here explains.
    private func apply(
        _ change: RemoteChange, _ config: AppConfig, over fingerprint: String, from before: RemoteSettings, approved: Bool,
        _ connection: ConsoleConnection, in log: inout RemoteChangeLog
    ) throws {
        let after = change.applied(to: before)
        func values(_ settings: RemoteSettings) -> RemoteChangeLog.Entry.Values {
            RemoteChangeLog.Entry.Values(
                name: after.name.isExactly(before.name) ? nil : settings.name,
                folders: after.folders.isExactly(before.folders) ? nil : settings.folders,
                schedule: after.schedule == before.schedule ? nil : settings.schedule,
                keep: after.keep == before.keep ? nil : settings.keep ?? RetentionPolicy()
            )
        }
        var entry = RemoteChangeLog.Entry(
            at: now(), connection: connection.secretId, changeId: change.id, setId: change.setId, setName: before.name,
            askedBy: change.askedBy, outcome: .started, approved: approved, before: values(before), after: values(after)
        )
        let logBefore = log
        log[change, over: connection.secretId] = entry
        try log.save(paths)
        do {
            try ConfigStore(paths: paths).save(config, ifUnchangedFrom: fingerprint)
        } catch let error as ConfigStoreError where error.leftUntouched {
            log = logBefore
            try log.save(paths)
            throw error
        }
        entry.outcome = .applied
        log[change, over: connection.secretId] = entry
        try log.save(paths)
    }
}

private extension ConfigStoreError {
    /// The save ended before it replaced anything. After any other error that
    /// isn't certain.
    var leftUntouched: Bool {
        switch self {
        case .changedOnDisk, .writeLockBusy, .writeLockUnusable: return true
        default: return false
        }
    }
}
