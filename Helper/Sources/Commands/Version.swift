import ArgumentParser
import Foundation
import ResticStationCore

/// `version [--json]` — the helper's own version.
///
/// The one command with no configuration, no state and no restic: an agent
/// calls it first to find out what it is talking to, so it must work on a
/// host where nothing else does.
struct Version: AsyncParsableCommand, JSONRenderable {
    static let configuration = CommandConfiguration(
        commandName: "version",
        abstract: "Print the helper's version and exit. --json for scripting."
    )

    @Flag(name: .long, help: "Emit JSON. Only JSON reaches stdout in this mode.")
    var json = false

    /// The single source of truth for the printed version. The human line
    /// is built from this rather than the other way round, so the two can
    /// never disagree. It must equal `MARKETING_VERSION` in `project.yml`,
    /// which the app bundle carries; `VersionReportTests` enforces that,
    /// because the Linux helper has no bundle to read it from.
    static let name = "restic-station-helper"
    static let version = "0.1.5"

    /// `version --json`'s shape — see `docs/cli-json.md`.
    struct Report: Encodable {
        let name: String
        let version: String
        /// The OS this binary was built for. An agent choosing between
        /// `launchctl` and `systemctl` advice, or deciding whether
        /// `fda-check` means anything here, needs it — and it is otherwise
        /// only inferable from prose.
        let platform: String
        /// The schema this binary writes a `config.json` at unless its
        /// contents need a newer one (`AppConfig.baselineVersion`). The
        /// release appcast is stamped from this value rather than from source
        /// (`docs/release.md` §Updates).
        let configSchemaVersion: Int
        /// The newest `config.json` schema this binary reads
        /// (`AppConfig.newestReadableVersion`). Every host sharing a config
        /// must report at least the config's version here
        /// (`docs/data-model.md` §Versioning).
        let newestReadableConfigSchemaVersion: Int
    }

    func run() async throws {
        guard json else {
            print("\(Self.name) \(Self.version)")
            return
        }
        CLIJSON.print(Self.report)
    }

    static var report: Report {
        Report(
            name: name,
            version: version,
            platform: platform,
            configSchemaVersion: AppConfig.baselineVersion,
            newestReadableConfigSchemaVersion: AppConfig.newestReadableVersion
        )
    }

    static var platform: String {
        #if os(macOS)
        return "macOS"
        #elseif os(Linux)
        return "Linux"
        #else
        return "unknown"
        #endif
    }
}
