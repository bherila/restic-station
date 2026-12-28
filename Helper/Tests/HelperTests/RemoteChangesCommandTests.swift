import Foundation
@testable import ResticStationCore
import Testing

@testable import restic_station_helper

/// What someone reads before they say yes, and afterwards in the log.
@Suite struct RemoteChangesCommandTests {
    private func log(_ entries: String) throws -> [RemoteChangeLog.Entry] {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try paths.ensureDirectories()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try Data(#"{"version":1,"entries":[\#(entries)]}"#.utf8).write(to: paths.remoteChangesFile)
        return try RemoteChangeLog.load(paths).entries
    }

    private func entry(_ rest: String) -> String {
        #"{"at":"2026-03-01T09:00:00.000Z","connection":"6F9619FF-8B86-D011-B42D-00C04FC964AA","changeId":1,"setId":"6F9619FF-8B86-D011-B42D-00C04FC964FF","setName":"Docu\u001b[2Jments","askedBy":"Alex Rivera",\#(rest)}"#
    }

    @Test func theLogSaysWhatChangedAndWhoAsked() throws {
        let entries = try log([
            entry(#""outcome":"applied","approved":true,"before":{"name":"Documents","folders":["/a","/b"],"schedule":{"kind":"daily","hour":21,"minute":5},"keep":{}},"after":{"name":"Papers","folders":["/b","/c\u202e"],"schedule":{"kind":"weekly","weekday":2,"hour":3,"minute":0},"keep":{"keepDaily":7,"keepMonthly":12}}"#),
            entry(#""outcome":"refused","approved":false,"refusal":"said_no""#),
            entry(#""outcome":"started","approved":false"#),
        ].joined(separator: ","))
        #expect(RemoteChangesLog.describe(entries[0]) == """
        2026-03-01T09:00:00Z  "Docu[2Jments": changed, allowed here. Alex Rivera asked.
          - Name: "Documents" becomes "Papers"
          - Also backs up /c
          - No longer backs up /a
          - Schedule: every day at 21:05 becomes every Monday at 03:00
          - Keeps: every backup becomes 7 daily, 12 monthly
        """)
        #expect(RemoteChangesLog.describe(entries[1]).hasSuffix("refused, because someone here said no. Alex Rivera asked."))
        #expect(RemoteChangesLog.describe(entries[2]).contains("it isn't known whether it was finished"))
    }

    /// Before a yes, and not in the log: what is there now says nothing about then.
    @Test func aFolderThatIsNotHereIsSaidBeforeAYes() {
        let before = RemoteSettings(name: "x", folders: ["/"], schedule: .hourly(minute: 1), keep: nil, changeable: [])
        var after = before
        after.folders += [NSTemporaryDirectory(), "/no-such-folder"]
        let lines = RemoteChangeText.differences(from: before, to: after)
        #expect(lines.count == 2 && lines[0].contains("not found") == false)
        #expect(lines.last == "Also backs up /no-such-folder (not found here now)")
    }

    @Test func anotherOrderIsSaidToo() throws {
        let entries = try log(entry(#""outcome":"applied","approved":true,"before":{"folders":["/a","/b"]},"after":{"folders":["/b","/a"]}"#))
        #expect(RemoteChangesLog.describe(entries[0]).hasSuffix("  - The same folders in another order"))
    }

    @Test(arguments: [
        (Schedule.everyMinutes(30), "every 30 minutes"), (.hourly(minute: 5), "every hour, 5 minutes past"),
        (.weekly(weekday: 7, hour: 0, minute: 0), "every Saturday at 00:00"), (.weekly(weekday: 9, hour: 0, minute: 0), "every week at 00:00"),
    ])
    func schedulesAreWords(_ schedule: Schedule, _ words: String) {
        #expect(RemoteChangeText.text(schedule) == words)
    }

    /// Input that ends, or anything unclear, is never a yes.
    @Test func onlyAYesIsAYes() {
        #expect(RemoteChanges.ask("?", answer: { nil }) == "")
        #expect(RemoteChanges.ask("?", answer: { " Y " }) == "y")
    }

    @Test func whoAllowsItReadsWhatThatMeans() throws {
        let connection = ConsoleConnection(
            address: "https://console.example.com", owner: .init(name: "Alex Rivera", email: "alex@example.com"), secretId: UUID(), computer: "x", connectedAt: Date()
        )
        let text = RemoteChangesAllow.explanation(connection)
        for part in ["Alex Rivera (alex@example.com)", "https://console.example.com", "waits until someone here says yes", "names of the folders"] {
            #expect(text.contains(part))
        }
    }

    /// `ConsoleReport` leaves them out until someone allows changes.
    @Test func theStatusHasTheSettings() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try paths.ensureDirectories()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let destination = Destination(id: UUID(), label: "Office", repoURL: "/srv/backup", isPrimary: true)
        try ConfigStore(paths: paths).save(AppConfig(sets: [BackupSet(
            id: UUID(), name: "Documents", sources: ["/home/sam"], schedule: .daily(hour: 1, minute: 0), destinations: [destination]
        )]))
        let status = await ConsoleReporting.status(paths: paths)
        #expect(status.sets?.first?.settings?.folders == ["/home/sam"])
    }
}
