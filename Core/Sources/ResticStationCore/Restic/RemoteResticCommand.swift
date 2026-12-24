import Foundation

/// Shell-safe construction of the remote half of sftp maintenance. SSH
/// concatenates remote operands and hands them to a login shell, so each
/// operand is quoted independently before it crosses the connection.
public enum ShellQuote {
    public static func singleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

public struct RemoteResticCommand: Equatable, Sendable {
    /// `ConnectTimeout` bounds only the handshake. Once a prune is running,
    /// a silent partition — a NAT or firewall dropping an idle flow — leaves
    /// local ssh blocked on a dead TCP session with no keepalive and no
    /// timeout, and the helper hangs **holding the set lock**, so every
    /// scheduled backup for that set stops until someone kills it by hand.
    /// That is the T19 failure this codebase has already been bitten by, so
    /// the session is kept under active keepalive: three missed 15-second
    /// probes tears it down and prune fails honestly instead of hanging.
    static let sshPrefix = [
        "/usr/bin/ssh",
        "-o", "BatchMode=yes",
        // `yes`, not `accept-new`. This channel carries the repository
        // password on stdin for `restic -p /dev/stdin`, so trust-on-first-use
        // means a MITM present at first contact is handed the password and
        // then answers `restic version` convincingly. The operator has
        // already ssh'd to this host to set the destination up, so the key is
        // normally pinned; when it is not, failing with an actionable message
        // is better than silently trusting whoever answers.
        "-o", "StrictHostKeyChecking=yes",
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=3",
    ]

    public let argv: [String]
    public let password: Data?
    /// Where `-p /dev/stdin` goes in ``argv``: just before the restic
    /// subcommand. `nil` when it is already there, or when the command
    /// opens no repository.
    private let passwordIndex: Int?

    public init(sshTarget: String, resticPath: String, repoPath: String, dryRun: Bool, password: String? = nil) {
        let command = Self.repositoryCommand(
            sshTarget: sshTarget, resticPath: resticPath, repoPath: repoPath,
            ["prune"] + (dryRun ? ["--dry-run"] : [])
        )
        self = password.map(command.withPassword) ?? command
    }

    /// `restic cat config` on the maintenance host: which repository is at
    /// the exact path a prune would be given. Same ssh options, and the
    /// password on stdin, as the prune itself.
    public static func catConfig(sshTarget: String, resticPath: String, repoPath: String) -> RemoteResticCommand {
        repositoryCommand(sshTarget: sshTarget, resticPath: resticPath, repoPath: repoPath, ["cat", "config"])
    }

    /// `restic list snapshots` at that same path: the ids of the snapshot
    /// files there, which is what tells the repository from an older copy of
    /// its files. The copy keeps the repository's id.
    public static func listSnapshotIDs(
        sshTarget: String, resticPath: String, repoPath: String
    ) -> RemoteResticCommand {
        repositoryCommand(sshTarget: sshTarget, resticPath: resticPath, repoPath: repoPath, ["list", "snapshots"])
    }

    private static func repositoryCommand(
        sshTarget: String, resticPath: String, repoPath: String, _ subcommand: [String]
    ) -> RemoteResticCommand {
        let head = sshPrefix + ["--", sshTarget] + [resticPath, "-r", repoPath].map(ShellQuote.singleQuote)
        return RemoteResticCommand(
            argv: head + subcommand.map(ShellQuote.singleQuote), password: nil, passwordIndex: head.count
        )
    }

    public static func version(sshTarget: String, resticPath: String) -> RemoteResticCommand {
        RemoteResticCommand(
            argv: Self.sshPrefix + [
                "--", sshTarget, ShellQuote.singleQuote(resticPath), "'version'", "'--json'"
            ],
            password: nil,
            passwordIndex: nil
        )
    }

    private init(argv: [String], password: Data?, passwordIndex: Int?) {
        self.argv = argv
        self.password = password
        self.passwordIndex = passwordIndex
    }

    /// Exact passwordless argv handed to ssh when the repository password is
    /// supplied on stdin. This is also the redacted destructive audit argv;
    /// constructing it does not require loading the secret.
    public var passwordStdinArgv: [String] {
        guard let passwordIndex else { return argv }
        var updated = argv
        updated.insert(contentsOf: ["'-p'", "'/dev/stdin'"], at: passwordIndex)
        return updated
    }

    public func withPassword(_ password: String) -> RemoteResticCommand {
        RemoteResticCommand(
            argv: passwordStdinArgv,
            password: Data((password + "\n").utf8),
            passwordIndex: nil
        )
    }
}
