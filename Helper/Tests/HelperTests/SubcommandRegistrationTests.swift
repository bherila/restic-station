import Foundation
import ResticStationCore
import Testing

@testable import restic_station_helper

/// The root SwiftPM package's test target exists so `swift test` at the repo
/// root has something to run (T21) — SwiftPM does not run a path
/// dependency's test targets, so Core's suite is still invoked separately
/// via `swift test --package-path Core`.
///
/// This asserts the verification the T21 issue asks for — "the helper lists
/// all subcommands" — off the command tree rather than by shelling out to
/// the built binary, so it behaves identically on macOS and Linux.
@Test func exposesEverySubcommand() {
    // Spelled as an explicit closure with an explicit result type: the
    // key-path form `map(\.configuration.commandName)` over an existential
    // metatype crashes SILGen in Swift 6.3.3.
    let names: [String?] = HelperMain.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }

    // `timer` is Linux-only (T26): scheduling is registered by the app on
    // macOS and by the helper on Linux. Asserted as a full ordered list on
    // both platforms rather than as a `contains` check, so a subcommand
    // silently disappearing from `--help` still fails the build.
    #if os(Linux)
    #expect(
        names == [
            "tick",
            "run-set",
            "backup",
            "snapshots",
            "retention",
            "purge",
            "maintenance",
            "init-secondary",
            "restore",
            "probe-repo",
            "unlock",
            "fda-check",
            "secret",
            "config",
            "excludes",
            "status",
            "sets",
            "runs",
            "connect",
            "disconnect",
            "check-in",
            "remote-changes",
            "cli",
            "print-password",
            "timer",
            "capabilities",
            "version",
        ]
    )
    #else
    #expect(
        names == [
            "tick",
            "run-set",
            "backup",
            "snapshots",
            "retention",
            "purge",
            "maintenance",
            "init-secondary",
            "restore",
            "probe-repo",
            "unlock",
            "fda-check",
            "secret",
            "config",
            "excludes",
            "status",
            "sets",
            "runs",
            "connect",
            "disconnect",
            "check-in",
            "remote-changes",
            "cli",
            "print-password",
            "capabilities",
            "version",
        ]
    )
    #expect(!names.contains("timer"))
    #endif
}

/// T27 (issue #29): the headless CLI surface is available and identical on
/// both platforms — this is the "identical CLI surface on macOS and Linux"
/// acceptance criterion, pinned as a registration-list assertion the same
/// way `exposesEverySubcommand()` above pins `timer`'s asymmetry. Unlike
/// `timer`, none of these four are platform-conditional.
@Test func headlessCLICommandsAreRegisteredOnEveryPlatform() {
    let names: [String?] = HelperMain.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    for name in ["config", "excludes", "status", "sets", "runs"] {
        #expect(names.contains(name), "\(name) should be registered on every platform")
    }
}

@Test func configExposesItsSubcommands() {
    let names: [String?] = Config.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["export", "import", "validate", "show", "upgrade", "acknowledge-migration"])
}

@Test func retryMirrorBindsTheDestinationAndCannotDefaultToBackup() throws {
    let set = UUID()
    let mirror = UUID()
    let command = HelperCommand.retryMirror(setId: set, destId: mirror, expectedConfig: "settings")
    let parsed = try #require(HelperMain.parseAsRoot(command.argv) as? RunSet)
    #expect(parsed.kind == .copy)
    #expect(parsed.set == set)
    #expect(parsed.dest == mirror)
    #expect(parsed.expectedConfig == "settings")
    let base = ["run-set", "--set", set.uuidString]
    #expect(throws: (any Error).self) { try HelperMain.parseAsRoot(base + ["--kind", "copy"]) }
    #expect(throws: (any Error).self) { try HelperMain.parseAsRoot(base + ["--dest", mirror.uuidString]) }
}

@Test func setsExposesListOnly() {
    let names: [String?] = Sets.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["list"])
}

@Test func runsExposesListAndShow() {
    let names: [String?] = Runs.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["list", "show"])
}

@Test func purgeExposesPreviewAndTokenGatedApply() {
    let names: [String?] = Purge.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["preview", "apply"])
}

@Test func retentionExposesPreviewPlanAndTokenGatedApply() throws {
    let names: [String?] = Retention.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["preview", "plan", "apply"])
    let argv = ["retention", "apply", "--set", UUID().uuidString]
    let parsed = try #require(HelperMain.parseAsRoot(argv + ["--preview-token-stdin"]) as? RetentionApplyCommand)
    #expect(parsed.previewTokenStdin)
    // There is no way past the token, and no way to hand it over in argv.
    for extra in ["--force", "--yes", "--keep-last=1", "--preview-token=x", "x"] {
        #expect(throws: (any Error).self) { try HelperMain.parseAsRoot(argv + [extra]) }
    }
}

@Test func maintenanceExposesStandalonePrune() {
    let names: [String?] = Maintenance.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["prune"])
}

@Test func maintenancePruneBindsConfirmedDestinationToItsPreview() throws {
    let setId = UUID()
    let destinationId = UUID()
    let parsed = try #require(HelperMain.parseAsRoot([
        "maintenance", "prune", "--set", setId.uuidString,
        "--dest", destinationId.uuidString,
        "--expected-destination-stdin",
    ]) as? MaintenancePrune)
    #expect(parsed.expectedDestinationStdin)
}

@Test func maintenancePruneSelectsItsStdinBindingWithoutAnArgvValue() throws {
    let setId = UUID()
    let destinationId = UUID()
    let parsed = try #require(HelperMain.parseAsRoot([
        "maintenance", "prune", "--set", setId.uuidString,
        "--dest", destinationId.uuidString,
        "--expected-destination-stdin",
    ]) as? MaintenancePrune)
    #expect(parsed.expectedDestinationStdin)
}

@Test func purgeApplySelectsItsStdinTokenWithoutAnArgvValue() throws {
    let setId = UUID()
    let parsed = try #require(HelperMain.parseAsRoot([
        "purge", "apply", "--set", setId.uuidString,
        "--preview-token-stdin",
    ]) as? PurgeApply)
    #expect(parsed.previewTokenStdin)
}

@Test func maintenancePruneAcceptsItsUnchangedEffectiveDestination() throws {
    let destination = Destination(
        id: UUID(),
        label: "Primary",
        repoURL: "s3:s3.us-east-1.amazonaws.com/example",
        isPrimary: true,
        nonSecretEnv: ["AWS_DEFAULT_REGION": "us-east-1"]
    )

    #expect(destination.pruneConfirmationFingerprint(secretEnv: [:])
        == destination.pruneConfirmationFingerprint(secretEnv: [:]))
}

@Test func maintenancePruneRejectsAChangedSecretEnvironment() throws {
    let destination = Destination(
        id: UUID(),
        label: "Primary",
        repoURL: "s3:s3.us-east-1.amazonaws.com/example",
        isPrimary: true
    )
    let previewBinding = destination.pruneConfirmationFingerprint(
        secretEnv: ["AWS_ACCESS_KEY_ID": "preview-account"]
    )

    #expect(previewBinding != destination.pruneConfirmationFingerprint(
        secretEnv: ["AWS_ACCESS_KEY_ID": "changed-account"]
    ))
}

/// T28 (issue #30): the `restic-station` PATH symlink manager.
@Test func cliExposesItsThreeSubcommands() {
    let names: [String?] = Cli.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["install", "uninstall", "status"])
}

/// `print-password` is registered but must stay out of `--help`: it is the
/// machinery behind `RESTIC_PASSWORD_COMMAND`, not a user-facing action.
@Test func printPasswordIsHiddenFromHelp() {
    #expect(PrintPassword.configuration.shouldDisplay == false)
    // Everything else is visible.
    for subcommand in HelperMain.configuration.subcommands
    where subcommand.configuration.commandName != "print-password" {
        #expect(
            subcommand.configuration.shouldDisplay,
            "\(subcommand.configuration.commandName ?? "?") should appear in --help"
        )
    }
}

@Test func secretExposesItsFourSubcommands() {
    let names: [String?] = Secret.configuration.subcommands.map { subcommand in
        subcommand.configuration.commandName
    }
    #expect(names == ["set", "set-env", "rm", "list"])
}

/// #95 review: the repair every secret refusal prints must be a command the
/// CLI accepts — it once omitted the required `--dest`.
@Test func theSecretSetRepairCommandParses() throws {
    let destId = UUID()
    let words = DestinationAttention.secretSetCommand(destId: destId).split(separator: " ").map(String.init)
    #expect(words.first == "restic-station-helper")
    let command = try HelperMain.parseAsRoot(Array(words.dropFirst()))
    let secretSet = try #require(command as? SecretSet)
    #expect(secretSet.dest == destId)
}
