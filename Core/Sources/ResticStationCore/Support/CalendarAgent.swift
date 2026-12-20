#if os(macOS)
import CryptoKit
import Foundation

/// A launch is a chance to check due work. Only the helper decides what runs.
/// The plist contains no set names, repository locations or credentials.
public struct CalendarAgent: Equatable, Sendable {
    public static let helper = "/Applications/Restic Station.app/Contents/MacOS/restic-station-helper"
    public static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
            .appendingPathComponent(LaunchctlCommand.helperPlistName)
    }

    public let slots: [[String: Int]]
    public let interval: Int?

    public init(config: AppConfig) {
        self.init(schedules: config.sets.map(\.schedule), checks: config.sets.contains { $0.checkPolicy?.enabled == true })
    }

    init(schedules: [Schedule], checks: Bool) {
        var times = Set<[String: Int]>()
        var relative = false
        for schedule in schedules {
            switch schedule {
            case .everyMinutes: relative = true
            case .hourly(let minute): times.insert(["Minute": minute])
            case .daily(let hour, let minute): times.insert(["Hour": hour, "Minute": minute])
            case .weekly(let day, let hour, let minute):
                times.insert(["Weekday": day - 1, "Hour": hour, "Minute": minute])
            }
        }
        // A backup takes precedence over a due integrity check. Give checks
        // another opportunity away from the configured backup times.
        if checks && !relative {
            for offset in 0..<1440 {
                let hour = (offset / 60 + 12) % 24, minute = offset % 60
                if !times.contains(where: { $0["Minute"] == minute && ($0["Hour"] ?? hour) == hour }) {
                    times.insert(["Hour": hour, "Minute": minute])
                    break
                }
            }
        }
        slots = times.sorted { left, right in
            for field in ["Weekday", "Hour", "Minute"] where left[field] != right[field] {
                return (left[field] ?? -1) < (right[field] ?? -1)
            }
            return false
        }
        // Relative intervals follow actual backup starts, including manual
        // runs. Only those schedules need the existing two-minute resolution.
        interval = relative ? 120 : nil
    }

    private static let marker = "RESTIC_STATION_CALENDAR"
    public func propertyList() throws -> Data {
        var job: [String: Any] = [
            "Label": LaunchctlCommand.helperLabel,
            "ProgramArguments": [Self.helper, "tick"],
            "RunAtLoad": true, "ProcessType": "Background",
        ]
        if !slots.isEmpty { job["StartCalendarInterval"] = slots }
        if let interval { job["StartInterval"] = interval }
        let payload = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        job["EnvironmentVariables"] = [Self.marker: Self.identifier(payload)]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    private static func identifier(_ payload: Data) -> String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    static func marker(in data: Data) throws -> String {
        guard var job = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              job["Label"] as? String == LaunchctlCommand.helperLabel,
              job["ProgramArguments"] as? [String] == [helper, "tick"],
              let env = job.removeValue(forKey: "EnvironmentVariables") as? [String: String],
              let marker = env[Self.marker], env.count == 1,
              marker == identifier(try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0))
        else { throw CalendarAgentError.unmanaged }
        return marker
    }

    public func matches(_ output: Data) -> Bool {
        guard let data = try? propertyList(), let marker = try? Self.marker(in: data) else { return false }
        return String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces) == "\(Self.marker) => \(marker)"
        }
    }
}

public enum CalendarAgentError: LocalizedError {
    case unmanaged, busy, failed(String)
    public var errorDescription: String? {
        switch self {
        case .unmanaged: return "A different or modified LaunchAgent uses this name. Review it before continuing."
        case .busy: return "The scheduler is busy. Wait for the current job to finish, then retry."
        case .failed(let message): return message
        }
    }
}
#endif
