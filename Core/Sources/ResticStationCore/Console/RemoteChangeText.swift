import Foundation

/// A change in words. Names of sets and folders are cleaned, because those
/// from a console can be anything.
public enum RemoteChangeText {
    public static func differences(from before: RemoteSettings, to after: RemoteSettings) -> [String] {
        var lines: [String] = []
        if !before.name.isExactly(after.name) { lines.append(name(before.name, after.name)) }
        if !before.folders.isExactly(after.folders) { lines += folders(before.folders, after.folders, looks: true) }
        if before.schedule != after.schedule { lines.append(schedule(before.schedule, after.schedule)) }
        if before.keep != after.keep { lines.append(keep(before.keep, after.keep)) }
        return lines
    }

    public static func differences(from before: RemoteChangeLog.Entry.Values, to after: RemoteChangeLog.Entry.Values) -> [String] {
        var lines: [String] = []
        if let old = before.name, let new = after.name { lines.append(name(old, new)) }
        if let old = before.folders, let new = after.folders { lines += folders(old, new, looks: false) }
        if let old = before.schedule, let new = after.schedule { lines.append(schedule(old, new)) }
        if let old = before.keep, let new = after.keep { lines.append(keep(old, new)) }
        return lines
    }

    private static func name(_ old: String, _ new: String) -> String { "Name: \"\(clean(old))\" becomes \"\(clean(new))\"" }

    /// - Parameter looks: whether to say that a new folder isn't there.
    private static func folders(_ old: [String], _ new: [String], looks: Bool) -> [String] {
        let added = new.filter { folder in !old.contains { $0.isExactly(folder) } }.map { folder in
            var isFolder = ObjCBool(false)
            let there = !looks || FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder)
            return "Also backs up \(clean(folder))\(there ? "" : " (not found here now)")"
        }
        let removed = old.filter { folder in !new.contains { $0.isExactly(folder) } }.map { "No longer backs up \(clean($0))" }
        return added.isEmpty && removed.isEmpty ? ["The same folders in another order"] : added + removed
    }

    private static func schedule(_ old: Schedule, _ new: Schedule) -> String { "Schedule: \(text(old)) becomes \(text(new))" }

    private static func keep(_ old: RetentionPolicy?, _ new: RetentionPolicy?) -> String { "Keeps: \(text(old)) becomes \(text(new))" }

    public static func text(_ schedule: Schedule) -> String {
        func time(_ hour: Int, _ minute: Int) -> String { String(format: "%02d:%02d", hour, minute) }
        switch schedule {
        case .everyMinutes(let minutes): return "every \(minutes) minutes"
        case .hourly(let minute): return "every hour, \(minute) minutes past"
        case .daily(let hour, let minute): return "every day at \(time(hour, minute))"
        case .weekly(let weekday, let hour, let minute):
            let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
            return "every \(days.indices.contains(weekday - 1) ? days[weekday - 1] : "week") at \(time(hour, minute))"
        }
    }

    public static func text(_ policy: RetentionPolicy?) -> String {
        let parts = policy.map {
            [($0.keepLast, "last"), ($0.keepHourly, "hourly"), ($0.keepDaily, "daily"), ($0.keepWeekly, "weekly"),
             ($0.keepMonthly, "monthly"), ($0.keepYearly, "yearly")].compactMap { count, kind in count.map { "\($0) \(kind)" } }
        } ?? []
        return parts.isEmpty ? "every backup" : parts.joined(separator: ", ")
    }

    /// What a yes would do besides, for each reason that has more to say.
    public static func warning(_ reason: RemoteChange.Reason) -> String? {
        switch reason {
        case .folders: return nil
        case .fewerBackups: return "Keeping fewer backups deletes older ones for good."
        case .moreOften: return "Backing up more often can delete older backups sooner, for good, also those of others in the same repository."
        case .sooner:
            return "A backup may come sooner than planned now, as an extra one. Extra backups can delete older ones sooner, for good."
        }
    }

    /// - Parameter oldest: nil when none would be deleted.
    public static func deletions(of removed: Int, from all: Int, oldest: Date?, label: String) -> String {
        guard removed > 0, let oldest else { return "\(clean(label)): no backup would be deleted now." }
        return "\(clean(label)): \(removed) of \(all) backups would be deleted for good, "
            + "the oldest from \(oldest.formatted(date: .abbreviated, time: .omitted))."
    }

    public static let deletedLater = "The next scheduled backup does this. It looks again at what there is then."

    /// What became of a change, in one sentence.
    public static func outcome(of entry: RemoteChangeLog.Entry) -> String {
        let set = entry.setName.map { "\"\(clean($0))\"" } ?? "an unknown set"
        let yes = entry.approved ? ", allowed here" : ""
        let what: String
        switch entry.outcome {
        case .applied: what = "changed\(yes)"
        case .refused: what = "refused, because \(entry.refusal?.explanation ?? "it couldn't be done")"
        case .started: what = "started\(yes), and it isn't known whether it was finished"
        }
        return "\(set): \(what). \(entry.askedBy) asked."
    }

    /// What it was about. Empty for one that was refused.
    public static func differences(in entry: RemoteChangeLog.Entry) -> [String] {
        guard let before = entry.before, let after = entry.after else { return [] }
        return differences(from: before, to: after)
    }

    /// Without what could move the cursor, hide text or turn it around.
    public static func clean(_ text: String) -> String { ConsoleText.printable(text, most: 1000) }
}
