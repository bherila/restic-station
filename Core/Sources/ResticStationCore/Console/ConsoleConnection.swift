import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `console.json`: which web console this computer reports to, and how far
/// the reporting got (`docs/web-console.md`). Host-local. The key itself is
/// in the secret store, under ``secretId``.
public struct ConsoleConnection: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public struct Owner: Codable, Equatable, Sendable {
        public let name: String
        public let email: String

        public init(name: String, email: String) {
            self.name = name
            self.email = email
        }
    }

    /// Why the last check-in didn't arrive. A closed list, so that no text
    /// from a console ends up in this file.
    public enum Problem: String, Codable, Equatable, Sendable {
        /// Saved when a check-in starts, and replaced when it ends.
        case unfinished
        case unreachable, refused, copied, noIdentity, unexpectedAnswer, keyUnreadable, curlMissing

        public var explanation: String {
            switch self {
            case .unfinished: return "The last check-in stopped before it was done. It is tried again."
            case .unreachable: return "The console couldn't be reached. It is tried again."
            case .refused: return "The console couldn't accept the report. It is tried again."
            case .unexpectedAnswer: return "Something else than the console answered. It is tried again."
            case .keyUnreadable: return "This computer's key couldn't be read from where secrets are kept. It is tried again."
            case .curlMissing: return "curl isn't installed."
            case .noIdentity: return ConsoleError.noIdentity.localizedDescription
            case .copied:
                return "This data folder was copied from another computer. Disconnect, then connect again "
                    + "to report this one as a computer of its own."
            }
        }
    }

    public var version = ConsoleConnection.currentVersion
    public let address: String
    /// Whose console account this computer agreed to report to.
    public let owner: Owner
    public let secretId: UUID
    /// ``ComputerIdentity/current()`` when it was connected.
    public let computer: String?
    public let connectedAt: Date
    /// The console may not have heard this computer's yes yet.
    public var confirmed = false
    /// Someone here allowed the console to ask for other settings. Kept with
    /// the connection, so it ends with it. A new id each time, so that a yes
    /// from before it was turned off counts for nothing afterwards.
    var permission: UUID?
    public var allowsChanges: Bool { permission != nil }
    /// How many changes waited for a yes at the last check-in. Shown by the app.
    public var waitingChanges: Int?
    /// The console said that this key no longer works. Nothing is sent again.
    public var ended = false
    /// How many entries of `runs/index.jsonl` it has, and the last of them.
    public var sentRuns = 0
    public var lastSentRunId: String?
    public var lastAttempt: Date?
    public var lastSuccess: Date?
    public var problem: Problem?
    /// What it was when the last check-in started.
    public var problemBefore: Problem?

    /// Something waits for a yes here, as far as the last check-in knows.
    public var asksForYes: Bool { !ended && allowsChanges && waitingChanges ?? 0 > 0 }

    /// The promise to the server, independent of any extra days before
    /// an email goes out. A changed clock calls for a fresh check-in too.
    public func contactOverdue(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(lastSuccess ?? connectedAt)
        return age < 0 || age >= TimeInterval(ConsoleReport.nextContactInSeconds)
    }

    /// The problem to show to a person. While a check-in runs, which takes
    /// less than two minutes, that is the one from before it.
    public func shownProblem(now: Date = Date()) -> Problem? {
        if problem == .unfinished, let lastAttempt, (0..<120).contains(now.timeIntervalSince(lastAttempt)) { return problemBefore }
        return problem
    }

    public init(address: String, owner: Owner, secretId: UUID, computer: String?, connectedAt: Date) {
        self.address = address
        self.owner = owner
        self.secretId = secretId
        self.computer = computer
        self.connectedAt = connectedAt
    }
}

/// Reads and writes `console.json`. Writers hold `locks/console.lock`.
public struct ConsoleStore: Sendable {
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public var lock: FileLock { FileLock(path: paths.consoleLockFile, trustedRoot: paths.root) }

    /// nil when this computer isn't connected. A file that can't be read is
    /// an error, never "not connected".
    public func load() throws -> ConsoleConnection? {
        let data: Data
        do {
            data = try Data(contentsOf: paths.consoleFile)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        struct Version: Decodable { let version: Int }
        let decoder = ConfigStore.makeDecoder()
        guard let version = try? decoder.decode(Version.self, from: data).version else {
            throw ConsoleError.damagedFile(paths.consoleFile.path)
        }
        guard version == ConsoleConnection.currentVersion else { throw ConsoleError.newerFile }
        guard let connection = try? decoder.decode(ConsoleConnection.self, from: data) else {
            throw ConsoleError.damagedFile(paths.consoleFile.path)
        }
        return connection
    }

    func save(_ connection: ConsoleConnection) throws {
        let temp = paths.root.appendingPathComponent("console.json.tmp", isDirectory: false)
        try DurableFile.write(ConfigStore.makeEncoder().encode(connection), to: paths.consoleFile, via: temp, mode: 0o600)
    }

    func remove() throws {
        do {
            try FileManager.default.removeItem(at: paths.consoleFile)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
}

public enum ConsoleError: Error, Equatable, LocalizedError {
    case badAddress(String), newerFile, damagedFile(String), alreadyConnected(String), busy, lock(LockFailure)
    case codeExpired, answeredTooLate, refused(Int), unexpectedAnswer, unreachable(String), curlMissing, noIdentity, notConnected
    case notConnectedHere, changesOff, copied, keyUnreadable, damagedLog(String)

    public var errorDescription: String? {
        switch self {
        case .badAddress(let reason): return "This isn't a console address: \(reason)"
        case .newerFile: return "console.json was written by a newer version of Restic Station. Update this one."
        case .damagedFile(let path):
            return "\(path) can't be read. Delete it and connect again, and disconnect this computer on the console."
        case .alreadyConnected(let address):
            return "This computer already reports to \(address). Disconnect first."
        case .busy: return "Another connect or check-in is running. Try again in a minute."
        case .lock(let failure): return "The console lock can't be used: \(failure)"
        case .codeExpired: return "Nobody used the code in time. Connect again for a new one."
        case .answeredTooLate: return "The yes came too late, after the code had expired. Connect again for a new one."
        case .refused(let status): return "The console answered with \(status). Try again later."
        case .unexpectedAnswer: return "The answer didn't come from a Restic Station console. Check the address."
        case .unreachable(let reason): return "The console can't be reached: \(reason)"
        case .curlMissing: return "curl isn't installed. Restic Station uses it to reach the console."
        case .noIdentity:
            #if canImport(Darwin)
            return "This Mac's hardware id can't be read, so a copy of its data couldn't be told apart."
            #else
            return "This computer has no id of its own in /etc/machine-id, so a copy of its data couldn't be told apart. "
                + "`systemd-machine-id-setup` makes one."
            #endif
        case .notConnected: return "The console doesn't know this computer any more."
        case .notConnectedHere: return "This computer isn't connected to a web console."
        case .changesOff:
            return "Changes from the console aren't allowed here. Allow them first, with `remote-changes allow` or in the Mac app's settings."
        case .copied: return ConsoleConnection.Problem.copied.explanation
        case .keyUnreadable: return "This computer's key couldn't be read from where secrets are kept."
        case .damagedLog(let path):
            return "\(path) can't be read, so nothing is changed from the console. Move it away to begin a new one."
        }
    }
}

/// The address a person types, checked and in one form. HTTPS only, because
/// every request carries the key. `localhost` may use HTTP, for development.
public enum ConsoleAddress {
    public static func normalize(_ text: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && !"\"\\<>^`{|}\u{7f}".unicodeScalars.contains($0) }) else {
            throw ConsoleError.badAddress("it has characters that don't belong in an address.")
        }
        guard let parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
              let host = parts.host, !host.isEmpty else {
            throw ConsoleError.badAddress("use one like https://console.example.com.")
        }
        guard parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw ConsoleError.badAddress("leave out names, passwords and anything after ? or #.")
        }
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)) else {
            throw ConsoleError.badAddress("it must start with https://.")
        }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme!)://\(bracketed.lowercased())\(parts.port.map { ":\($0)" } ?? "")\(path)"
    }
}

/// Tells this computer from one that its data folder was copied to. Only a
/// hash is kept, and it is never sent.
public enum ComputerIdentity {
    public static func current() -> String? {
        #if canImport(Darwin)
        var bytes = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        guard gethostuuid(&bytes, &wait) == 0 else { return nil }
        return hash(bytes.map { String(format: "%02x", $0) }.joined())
        #else
        for file in ["/etc/machine-id", "/var/lib/dbus/machine-id"] {
            let id = (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id, id.count >= 32 { return hash(id) }
        }
        return nil
        #endif
    }

    private static func hash(_ id: String) -> String {
        SHA256Digest.hex(Data(("restic-station-console " + id).utf8))
    }
}
