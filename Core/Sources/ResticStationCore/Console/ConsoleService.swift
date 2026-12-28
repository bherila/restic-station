import Foundation

/// Connecting this computer to a web console, checking in with it, and
/// disconnecting (`docs/web-console.md`).
///
/// Nothing here is part of a backup. It takes no lock that one needs, and
/// `tick` runs it in a process of its own.
public struct ConsoleService: Sendable {
    /// Sets up (true) or removes (false) what checks in once an hour. Called
    /// while `console.lock` is held, so that a `connect` and a `disconnect` at
    /// the same time can't leave a connection without it.
    public typealias Hourly = @Sendable (Bool) async -> Void

    let paths: AppPaths
    let client: ConsoleClient
    let secrets: any SecretStore
    let computer: ConsoleComputer
    /// nil when this computer has no id of its own. It can't connect then,
    /// because a copy of its data couldn't be told apart.
    let identity: String?
    let hourly: Hourly
    let now: @Sendable () -> Date
    let pause: @Sendable (TimeInterval) async throws -> Void

    var store: ConsoleStore { ConsoleStore(paths: paths) }

    public init(paths: AppPaths, secrets: any SecretStore, computer: ConsoleComputer, hourly: @escaping Hourly = { _ in }) {
        self.init(
            paths: paths, client: ConsoleClient(), secrets: secrets, computer: computer,
            identity: ComputerIdentity.current(), now: { Date() },
            pause: { try await Task.sleep(for: .seconds($0)) }, hourly: hourly
        )
    }

    init(
        paths: AppPaths, client: ConsoleClient, secrets: any SecretStore, computer: ConsoleComputer,
        identity: String?, now: @escaping @Sendable () -> Date, pause: @escaping @Sendable (TimeInterval) async throws -> Void,
        hourly: @escaping Hourly = { _ in }
    ) {
        self.paths = paths
        self.client = client
        self.secrets = secrets
        self.computer = computer
        self.identity = identity
        self.now = now
        self.pause = pause
        self.hourly = hourly
    }

    // MARK: - Connecting

    public struct Code: Sendable {
        public let code: String
        public let enterAt: String

        public init(code: String, enterAt: String) {
            self.code = code
            self.enterAt = enterAt
        }
    }

    static let codeLifetime: TimeInterval = 15 * 60

    /// Connects this computer after a yes from both sides: `show` tells the
    /// person here the code, and `agree` shows them who typed it in.
    /// - Returns: nil when they said no.
    public func connect(
        to address: String, show: @Sendable (Code) async -> Void, agree: @Sendable (ConsoleConnection.Owner) async -> Bool
    ) async throws -> ConsoleConnection? {
        let address = try ConsoleAddress.normalize(address)
        guard let identity else { throw ConsoleError.noIdentity }
        try paths.ensureDirectories()
        let lock = store.lock
        try acquire(lock)
        defer { lock.release() }
        if let existing = try store.load(), !existing.ended {
            throw ConsoleError.alreadyConnected(existing.address)
        }

        let key = Self.makeKey()
        let start = try await client.send(
            "POST", "/connection", address: address, key: key,
            body: JSONEncoder().encode(["name": computer.name, "platform": computer.platform, "version": computer.version])
        )
        struct Started: Decodable { let data: Body; struct Body: Decodable { let code: String } }
        guard start.status == 201 else { throw Self.failure(start) }
        guard let code = try? JSONDecoder().decode(Started.self, from: start.body).data.code,
              code.wholeMatch(of: /[A-Z0-9]{4}-[A-Z0-9]{4}/) != nil else { throw ConsoleError.unexpectedAnswer }
        await show(Code(code: code, enterAt: address + "/computers/add"))

        let owner: ConsoleConnection.Owner
        do {
            owner = try await waitForOwner(address: address, key: key)
        } catch is CancellationError {
            await takeBack(address: address, key: key)
            throw CancellationError()
        }
        guard await agree(owner) else {
            await takeBack(address: address, key: key)
            return nil
        }

        // Saved first. If this stops before the console has heard the yes, or
        // before its answer arrives, the next check-in says it again.
        try await forget(try store.load())
        var connection = ConsoleConnection(
            address: address, owner: owner, secretId: UUID(), computer: identity, connectedAt: now()
        )
        try await secrets.setPassword(key, destId: connection.secretId)
        do {
            try store.save(connection)
        } catch {
            try? await secrets.deletePassword(destId: connection.secretId)
            throw error
        }
        await hourly(true)
        for attempt in 0..<4 {
            do {
                if attempt > 0 { try await pause(3) }
                try await confirm(&connection, key: key)
                break
            } catch ConsoleError.notConnected {
                try await forget(connection)
                await hourly(false)
                throw ConsoleError.answeredTooLate
            } catch {
                // Agreed and saved, so the next check-in can go on from here.
            }
        }
        return connection
    }

    /// Makes the code useless. In a task of its own, because this one may be
    /// cancelled, and `curl` would be stopped with it.
    private func takeBack(address: String, key: String) async {
        let client = client
        _ = await Task { try? await client.send("DELETE", "/connection", address: address, key: key) }.value
    }

    private func waitForOwner(address: String, key: String) async throws -> ConsoleConnection.Owner {
        let deadline = now().addingTimeInterval(Self.codeLifetime)
        while now() < deadline {
            try await pause(3)
            let answer: ConsoleClient.Answer
            do {
                answer = try await client.send("GET", "/connection", address: address, key: key)
            } catch ConsoleError.unreachable {
                continue // the code still works
            }
            if answer.saysNotConnected { throw ConsoleError.codeExpired }
            guard answer.status == 200 else { continue }
            guard let state = Self.state(answer) else { throw ConsoleError.unexpectedAnswer }
            if let owner = state.owner, state.status != "waiting" { return owner }
        }
        throw ConsoleError.codeExpired
    }

    private func confirm(_ connection: inout ConsoleConnection, key: String) async throws {
        let answer = try await client.send("POST", "/connection/confirm", address: connection.address, key: key)
        if answer.saysNotConnected { throw ConsoleError.notConnected }
        guard answer.status == 200, Self.state(answer)?.status == "connected" else { throw Self.failure(answer) }
        connection.confirmed = true
        try store.save(connection)
    }

    // MARK: - Disconnecting

    public enum ConsoleTold: Sendable {
        case yes
        case couldNot
        /// These data may be a copy of another computer's, whose connection
        /// goes on. Ending it on the console would end that one.
        case leftAlone
    }

    /// - Returns: the connection that ended, and whether the console knows.
    ///   nil when there was none.
    public func disconnect() async throws -> (connection: ConsoleConnection, told: ConsoleTold)? {
        try paths.ensureDirectories()
        let lock = store.lock
        try acquire(lock)
        defer { lock.release() }
        guard let connection = try store.load() else {
            await hourly(false) // one that was left behind, if any
            return nil
        }

        // A copy of another computer's folder must not end that one's connection.
        var told = ConsoleTold.yes
        if !connection.ended {
            if identity == nil || connection.computer != identity {
                told = .leftAlone
            } else if let key = try? await secrets.password(destId: connection.secretId) {
                let answer = try? await client.send("DELETE", "/connection", address: connection.address, key: key)
                told = answer?.status == 204 || answer?.saysNotConnected == true ? .yes : .couldNot
            } else {
                told = .couldNot
            }
        }
        try await forget(connection)
        await hourly(false)
        return (connection, told)
    }

    /// The key first: a file without its key is harmless and can be removed
    /// later, a key without its file would stay for good.
    private func forget(_ connection: ConsoleConnection?) async throws {
        guard let connection else { return }
        try await secrets.deletePassword(destId: connection.secretId)
        try store.remove()
    }

    /// Reject a repair requested for a connection that has since ended
    /// or been replaced, even when the new one has the same address.
    public func repairHourly(for secretId: UUID) async throws {
        let lock = store.lock
        try acquire(lock)
        defer { lock.release() }
        guard let current = try store.load(), !current.ended, current.secretId == secretId else {
            throw ConsoleError.notConnected
        }
        await hourly(true)
    }

    // MARK: - Checking in

    public enum CheckIn: Equatable, Sendable {
        case notConnected
        /// Another process is doing it.
        case busy
        case notDue
        case done(runs: Int)
        case failed(ConsoleConnection.Problem)
        /// The console, or its owner there, ended the connection.
        case ended
    }

    static let interval: TimeInterval = 3600
    static let retryAfter: TimeInterval = 900
    /// After this, the rest waits for the next check-in.
    static let mostTime: TimeInterval = 60
    /// After this, no other change is begun in the same check-in.
    static let timeForChanges: TimeInterval = 30

    /// Sends the status and every run the console doesn't have yet, oldest
    /// first. A run is recorded as sent only after the console has stored it,
    /// and the console matches runs by id, so stopping anywhere loses nothing
    /// and repeats nothing.
    /// - Parameter ifDue: only when there is something new or an hour has
    ///   passed, and not soon after a failure.
    public func checkIn(ifDue: Bool, status: @Sendable () async -> ConsoleStatus) async throws -> CheckIn {
        // An interrupted disconnect may have removed only the connection.
        // A machine that has never connected needn't create a lock directory.
        if try store.load() == nil, !FileManager.default.fileExists(atPath: paths.locksDir.path) { return .notConnected }
        let lock = store.lock
        do {
            try acquire(lock)
        } catch ConsoleError.busy {
            return .busy
        }
        defer { lock.release() }
        guard var connection = try store.load() else {
            await hourly(false)
            return .notConnected
        }
        if connection.ended {
            await hourly(false) // retry after a crash or failed bootout
            return .ended
        }

        // A history that can't be read is something the console should hear about.
        let runs = try? unsentRuns(connection)
        if ifDue, !isDue(connection, somethingNew: runs?.unsent.isEmpty == false) { return .notDue }

        do {
            let sent = try await send(
                runs?.unsent ?? [], after: runs?.sent, over: &connection, status: runs == nil ? { @Sendable in .unreadable } : status
            )
            connection.problem = nil
            try store.save(connection)
            return .done(runs: sent)
        } catch let error as CheckInFailure {
            connection.problem = error.problem
            connection.ended = error.problem == nil
            try store.save(connection)
            if connection.ended { await hourly(false) }
            return error.problem.map(CheckIn.failed) ?? .ended
        }
    }

    /// nil: the console said that the connection has ended.
    private struct CheckInFailure: Error { let problem: ConsoleConnection.Problem? }

    private func isDue(_ connection: ConsoleConnection, somethingNew: Bool) -> Bool {
        let now = now()
        /// A time in the future means that the clock was changed since.
        func passed(_ date: Date?, _ time: TimeInterval) -> Bool {
            date.map { !(0..<time).contains(now.timeIntervalSince($0)) } ?? true
        }
        if connection.problem != nil, !passed(connection.lastAttempt, Self.retryAfter) { return false }
        return somethingNew || passed(connection.lastSuccess, Self.interval)
    }

    /// All of them when the index isn't the one that was sent from.
    private func unsentRuns(_ connection: ConsoleConnection) throws -> (sent: Int, unsent: [RunIndexEntry]) {
        let runs = try RunStore(paths: paths).runsAsWritten()
        let sent = connection.sentRuns
        guard sent > 0, runs.count >= sent, runs[sent - 1].runId == connection.lastSentRunId else { return (0, runs) }
        return (sent, Array(runs[sent...]))
    }

    private func send(
        _ runs: [RunIndexEntry], after sentBefore: Int?, over connection: inout ConsoleConnection,
        status: @Sendable () async -> ConsoleStatus
    ) async throws -> Int {
        // Written before anything can go wrong, so a failure that stops this
        // process isn't tried again every two minutes.
        let started = now()
        connection.lastAttempt = started
        connection.problemBefore = connection.problem
        connection.problem = .unfinished
        try store.save(connection)
        guard let identity else { throw CheckInFailure(problem: .noIdentity) }
        guard connection.computer == identity else { throw CheckInFailure(problem: .copied) }
        guard let key = try? await secrets.password(destId: connection.secretId) else {
            throw CheckInFailure(problem: .keyUnreadable)
        }

        if !connection.confirmed {
            do {
                try await confirm(&connection, key: key)
            } catch {
                throw Self.checkInFailure(error)
            }
        }

        // First, so that the report has the settings as they are afterwards.
        if connection.allowsChanges {
            do {
                connection.waitingChanges = try await handleChanges(
                    connection, key: key, until: started.addingTimeInterval(Self.timeForChanges)
                ).count
            } catch ConsoleError.notConnected {
                throw CheckInFailure(problem: nil)
            } catch {
                // The report still goes. What is left is fetched again next time.
            }
        }

        let status = await status()
        var sent = 0
        repeat {
            let batch = Array(runs[sent...].prefix(ConsoleReport.runsPerReport))
            let report = ConsoleReport(
                status: status, runs: batch, moreRuns: sent + batch.count < runs.count, computer: computer, now: now(),
                allowsChanges: connection.allowsChanges
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            do {
                let answer = try await client.send(
                    "POST", "/check-ins", address: connection.address, key: key, body: encoder.encode(report)
                )
                if answer.saysNotConnected { throw ConsoleError.notConnected }
                guard answer.status == 204 else { throw Self.failure(answer) }
            } catch {
                throw Self.checkInFailure(error)
            }
            sent += batch.count
            if let last = batch.last, let sentBefore {
                connection.sentRuns = sentBefore + sent
                connection.lastSentRunId = last.runId
            }
            connection.lastSuccess = now()
            try store.save(connection)
        } while sent < runs.count && now().timeIntervalSince(started) < Self.mostTime
        return sent
    }

    // MARK: - Small parts

    private struct State: Decodable {
        let status: String
        let owner: ConsoleConnection.Owner?
    }

    private static func state(_ answer: ConsoleClient.Answer) -> State? {
        struct Body: Decodable { let data: State }
        guard let state = try? JSONDecoder().decode(Body.self, from: answer.body).data else { return nil }
        return State(status: state.status, owner: state.owner.map {
            ConsoleConnection.Owner(name: ConsoleText.printable($0.name), email: ConsoleText.printable($0.email))
        })
    }

    static func failure(_ answer: ConsoleClient.Answer) -> ConsoleError {
        [409, 413, 422, 429].contains(answer.status) || answer.status >= 500 ? .refused(answer.status) : .unexpectedAnswer
    }

    private static func checkInFailure(_ error: any Error) -> CheckInFailure {
        switch error as? ConsoleError {
        case .notConnected: return CheckInFailure(problem: nil)
        case .curlMissing: return CheckInFailure(problem: .curlMissing)
        case .refused: return CheckInFailure(problem: .refused)
        case .unexpectedAnswer: return CheckInFailure(problem: .unexpectedAnswer)
        default: return CheckInFailure(problem: .unreachable)
        }
    }

    func acquire(_ lock: FileLock) throws {
        switch lock.acquire() {
        case .acquired: return
        case .busy: throw ConsoleError.busy
        case .failed(let failure): throw ConsoleError.lock(failure)
        }
    }

    /// 32 random bytes. The console only ever stores a hash of this.
    static func makeKey() -> String {
        var random = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) }
        return "rsc_" + Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
