import Foundation
import Testing
@testable import ResticStationCore

@Suite("RemoteResticCommand") struct RemoteResticCommandTests {
    @Test(arguments: [("/repo with space", "'/repo with space'"), ("/repo; touch pwned", "'/repo; touch pwned'")])
    func shellQuoteProtectsRemoteOperands(value: String, expected: String) {
        #expect(ShellQuote.singleQuote(value) == expected)
    }

    @Test("single quotes use the POSIX shell splice")
    func quoteEscapesSingleQuote() {
        let quoted = ShellQuote.singleQuote("/repo'quote")
        #expect(quoted == "'/repo'\"'\"'quote'")
    }

    @Test("remote prune sends password only on stdin")
    func pruneUsesStdinPassword() throws {
        let command = RemoteResticCommand(sshTarget: "backup@example", resticPath: "/usr/local/bin/restic", repoPath: "/repo; nope", dryRun: false, password: "secret")
        #expect(command.argv.contains("secret") == false)
        #expect(command.argv.contains("'/repo; nope'"))
        // Located rather than indexed: the ssh option prefix grows (keepalive
        // was added after a hang analysis) and a hardcoded index only asserts
        // how many options there happen to be today.
        let separator = try #require(command.argv.firstIndex(of: "--"))
        #expect(command.argv[separator + 1] == "backup@example")
        #expect(command.argv.first == "/usr/bin/ssh")
        #expect(command.argv.suffix(6) == ["'/usr/local/bin/restic'", "'-r'", "'/repo; nope'", "'-p'", "'/dev/stdin'", "'prune'"])
        #expect(command.password == Data("secret\n".utf8))
    }

    @Test("passwordless construction exposes the exact redacted launch argv")
    func passwordlessCommandExposesLaunchArgv() {
        let pending = RemoteResticCommand(
            sshTarget: "backup@example",
            resticPath: "/usr/local/bin/restic",
            repoPath: "/repo",
            dryRun: false
        )
        let launched = pending.withPassword("secret")

        #expect(pending.passwordStdinArgv == launched.argv)
        #expect(pending.passwordStdinArgv.contains("'-p'"))
        #expect(pending.passwordStdinArgv.contains("'/dev/stdin'"))
        #expect(!pending.passwordStdinArgv.contains("secret"))
    }

    /// The remote reads must reach the same repository as the prune, so
    /// everything up to the subcommand has to be the same argv.
    @Test("the remote reads differ from the prune only in the subcommand", arguments: ["/repo; nope", "prune"])
    func readsAddressThePrunedRepository(repoPath: String) {
        let identity = RemoteResticCommand.catConfig(
            sshTarget: "backup@example", resticPath: "/usr/local/bin/restic", repoPath: repoPath
        ).withPassword("secret")
        let prune = RemoteResticCommand(
            sshTarget: "backup@example", resticPath: "/usr/local/bin/restic", repoPath: repoPath, dryRun: false
        ).withPassword("secret")

        #expect(identity.argv.suffix(7) == [
            "'/usr/local/bin/restic'", "'-r'", ShellQuote.singleQuote(repoPath), "'-p'", "'/dev/stdin'",
            "'cat'", "'config'",
        ])
        #expect(identity.argv.dropLast(2) == prune.argv.dropLast(1))
        let list = RemoteResticCommand.listSnapshotIDs(
            sshTarget: "backup@example", resticPath: "/usr/local/bin/restic", repoPath: repoPath
        ).withPassword("secret")
        #expect(list.argv == identity.argv.dropLast(2) + ["'list'", "'snapshots'"])
        #expect(list.password == identity.password)
        #expect(identity.password == Data("secret\n".utf8))
        #expect(!identity.argv.contains { $0.contains("secret") })
    }

    @Test("remote version has no repository or password operands")
    func versionIsRemoteOnly() throws {
        let command = RemoteResticCommand.version(sshTarget: "user@host", resticPath: "/opt/restic")
        let separator = try #require(command.argv.firstIndex(of: "--"))
        #expect(command.argv[separator + 1] == "user@host")
        #expect(command.argv.suffix(3) == ["'/opt/restic'", "'version'", "'--json'"])
        #expect(command.password == nil)
    }

    /// `ConnectTimeout` bounds only the handshake. Without a keepalive, a
    /// partition during a running prune leaves ssh blocked on a dead session
    /// forever, and the helper hangs holding the set lock — stopping every
    /// scheduled backup for that set until it is killed by hand.
    @Test("every remote invocation bounds a dead session with a keepalive")
    func remoteSessionsAreKeptAlive() {
        for argv in [
            RemoteResticCommand(sshTarget: "backup@example", resticPath: "restic", repoPath: "/repo", dryRun: false).argv,
            RemoteResticCommand.version(sshTarget: "backup@example", resticPath: "restic").argv,
            RemoteResticCommand.catConfig(sshTarget: "backup@example", resticPath: "restic", repoPath: "/repo").argv,
            RemoteResticCommand.listSnapshotIDs(sshTarget: "backup@example", resticPath: "restic", repoPath: "/repo").argv,
        ] {
            #expect(argv.contains("ServerAliveInterval=15"))
            #expect(argv.contains("ServerAliveCountMax=3"))
            #expect(argv.contains("BatchMode=yes"))
            #expect(argv.contains("ConnectTimeout=15"))
            // Never `accept-new`: this channel carries the repository
            // password, so trust-on-first-use hands it to whoever answers.
            #expect(argv.contains("StrictHostKeyChecking=yes"))
            #expect(!argv.contains("StrictHostKeyChecking=accept-new"))
        }
    }
}
