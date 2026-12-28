# Reporting to a web console

A computer can report how its backups are doing to a web console
([restic-station-web](https://github.com/bherila/restic-station-web)), so that
one page shows several computers. It is off until someone connects the
computer. Backups never depend on it.

The API is described in that repository, in `docs/computer-api.yaml`. This
document has the rules for this side.

## Use

```
restic-station-helper connect https://console.example.com
restic-station-helper connect       # shows the current connection
restic-station-helper check-in      # sends the status now
restic-station-helper disconnect
restic-station-helper remote-changes allow    # lets the console ask for other settings
restic-station-helper remote-changes review   # decides about those that wait for a yes
restic-station-helper remote-changes log
restic-station-helper remote-changes stop
```

`connect` shows a code. Someone who is signed in to the console types it in
there. `connect` then shows that person's name and email address, and connects
only after a `y`. Input that ends counts as a no. The code lasts 15 minutes.

In the Mac app the same is in Settings → Web console, which also shows whose
account this Mac reports to and has "Log Out…" for `disconnect`. Both the pane
and `connect` without an address check the installed hourly job. Settings
offers "Repair and Check In" if it finds a problem. Repair keeps the minute from
an existing saved job. A disabled job needs permission in Login Items first.
If the job cannot be set up, the pane still tries a report now.

Both sides have to agree: the console never learns about a computer from
someone who only knows a code, and nobody can add a computer to their account
without a yes at that computer.

`disconnect` removes the key here and at the console. When the console can't
be reached, it says so, and the computer has to be disconnected there too.

## What is sent

Everything that leaves the computer is a field of `ConsoleReport` in
`Core/Sources/ResticStationCore/Console/ConsoleReport.swift`:

- this computer's name (`machineId`), its platform and Restic Station's version
- for each backup set on this machine: its id, name, schedule, next due time,
  whether the first backup is overdue (`firstBackupOverdue`), whether it
  is running and whether it needs attention, and for each
  destination its id, label, whether it is the primary, and whether it was
  reachable
- `partialConfiguration` is true if the size limits dropped any sets or
  destinations, false if all fit and absent if the configuration is
  unreadable (`sets` is null). Earlier clients omit both new fields.
- for each finished run: its ids, kind, status, trigger, start, end, number of
  new and changed files, bytes added, and the reason for a problem in one word
  such as `storage_full`
- whether newer runs are still to come, so the console doesn't take the last
  ones of a part of the history for the current state
- `remoteChanges`: whether the console may ask for changes. Only while it may,
  each set also has `settings`: the folders it backs up, how many backups it
  keeps, which of its settings can be changed from there, and a `version`, a
  hash of the settings. They are left out for a set with more than 100 folders
  or a path over 1,000 characters, and for all sets when the report would get
  too large with them.

Never sent: names of files, or of folders while changes aren't allowed, repository addresses, exclusions,
passwords, other secrets, snapshot ids, logs and error text. The one word for
a problem comes from comparing the error text with known messages
(`ConsoleProblem`). A text that matches nothing becomes `other`. A check that
ends with "repository contains errors" becomes `repository_errors`: restic
found damage, or couldn't read a part of the repository, and doesn't say which.

After connecting, the runs already in the history are sent too.

## When

- **After work.** `tick` starts `check-in --if-due` when nothing more is due.
  On a Mac it then looks once more for work, because launchd doesn't start a
  second `tick` for a time that comes while the first still waits.
- **About once an hour**, so that a computer that is merely quiet doesn't look
  lost. On Linux the timer's ticks do this. A Mac only wakes for its schedule,
  so connecting installs a LaunchAgent, `net.herila.ResticStation.check-in`,
  and disconnecting or learning of revocation removes it. Only the default
  data folder of a signed-in user can manage the job. Root and custom
  data folders leave it alone.
- **During a long run**, every 15 minutes when something is due, because no
  other tick starts on Linux until it ends. This starts as well when the
  computer is connected during the run. On a Mac the hourly job does this
  instead.

`--if-due` sends when there is a run the console doesn't have, or an hour has
passed. After a failure it waits 15 minutes. Each check-in promises the next
contact within two hours. The Mac warns after two hours without a successful
report, counting from connection if none succeeded. The console can allow
a longer grace period before sending email.

Manual runs (`run-set`, the app) are sent by the next check-in.

## Rules

1. **Reporting can't affect a backup.** Every check-in is a process of its
   own with a time limit. `tick` ignores its result, and its own exit code
   stays what the backups made it. A check-in holds `locks/console.lock` and no
   lock that a run, retention or a purge needs, except `config.lock` for the
   moment of reading the configuration, as every command does, or of saving a
   change that the console asked for. It doesn't
   inherit the set's lock from `tick` either. It reads the audit
   records without their locks, twice when something looks wrong, and reports
   only what both looks found. The last check-in starts after the tick lock is
   released.
2. **HTTPS only**, checked by `curl` with the system's certificates. Redirects
   aren't followed. Only `localhost` may use HTTP, for development.
3. **The key is a secret like the others.** This computer makes it, 32 random
   bytes. It is kept in the secret store under a random id, and goes to `curl`
   through standard input, never as an argument, in the environment or in a
   file. The console stores a hash of it. On a Mac, saving it to the keychain
   has the same short exposure as every other password (`keychain-and-fda.md`
   §1). Over HTTP to this computer no proxy is used.
4. **A run counts as sent only after the console has stored it.**
   `console.json` holds how many entries of `runs/index.jsonl` were sent, and
   the last one's id as a check. That file is only added to, in the order in
   which runs end. When the check fails, everything is sent again, which is
   harmless: the console matches runs by id.
5. **Only `401` with the code `not_connected` ends the connection.** Any other
   answer is a problem that is tried again. After an end, nothing is sent
   until someone connects again.
6. **Text from the console isn't trusted.** The address to open is built here,
   control characters are removed from the person's name, and problems are
   stored as one of a fixed list. A change that it asks for is read strictly:
   an unknown field or an odd value refuses all of it.

## Changes from the console

The console can ask for other settings of a backup set. That is off until
someone here runs `remote-changes allow`, which shows who could ask and what
the console then learns. The permission is part of the connection: a new
connection needs its own.

**What can be asked for:** the name, the folders, the schedule and the retention
policy of a set that this computer backs up. Nothing else: no destination,
repository address, exclusion, command or password, no other computer's
settings, nothing that restores or deletes, and not the permission itself.

**Who decides.** A check-in fetches the changes before it collects the status,
so its report has the result.

| Change | |
|---|---|
| Another name | by itself |
| Backups less often | by itself, unless the next one would come sooner than planned now. While one is due, the one after it counts too. When `schedule-state.json` can't be read, it needs a yes |
| Backups more often | needs a yes: older backups go sooner. Also without a policy, because the one of any set, on any computer, covers the whole repository |
| As often as now, at another time | needs a yes: "in two minutes", again and again, would do the same. Usually the new time has already passed since the last backup, so one is due at once |
| Keeping more, or every backup | by itself |
| A lower number of any kind, or a first retention policy | needs a yes. One with only zeros or with a negative number counts as none, because restic then keeps everything |
| Other folders, also fewer or in another order | needs a yes: a new folder can hold what nobody here wants to give away, and one that is gone is no longer backed up |

`remote-changes review` shows each change that needs a yes. When it keeps fewer
backups, it first asks every destination with the new policy and says how many
would be deleted and how old the oldest is. If one of them can't be looked at,
the change can't be allowed then. Enter, or input that ends, decides nothing.
The numbers are what is there at that moment. The next scheduled backup looks
again. On a Mac, Settings → Web console and a banner do the same as the commands
(`ui-spec.md`).

**A yes counts for exactly what was shown.** After it, the changes are fetched
again and `config.json` is read again. If the change isn't there word for word
any more, or a single byte of that file or of `machine.json` is different,
nothing is changed. So `review` fetches again after each answer.

**When settings are shared.** While `config.json` mentions another computer, only
folders and schedule can be changed, and only as an override for this one.
With `RESTIC_STATION_MACHINE_ID` set, or in a file from an older schema,
nothing can be. A change never raises the file's schema version. A
`config.json` that several computers use without naming any of them doesn't
look shared: a change then counts for all of them. `remote-changes allow` says so.

`remote-changes.json` records each change before it is made and what became of
it, whoever asked. `remote-changes log` shows it. On a Mac the calendar job is
updated after a check-in, because it holds the schedule's times. That goes on
after `remote-changes stop`, because the changed schedule stays.

### What can go wrong there

| What happens | Result |
|---|---|
| Someone here changes the settings while a change is on its way | It names the version it was made from, and is refused as `changed_there`. |
| Someone here saves while a change is being made | The change is saved only over the exact file it was checked against, and not while `config.json` is locked. The next check-in tries again. |
| The answer gets lost | The console offers the change again. The log knows its number for this connection, and only the answer is repeated, even if someone here has undone the change since. |
| A stop while a change is made | The log says "started". If the settings are what was asked for, it was done. Otherwise it is refused as interrupted and not tried again, because someone may have undone it. |
| The change is taken back or replaced, or the asker's role ends, while someone here thinks about it | It isn't in the list that is fetched after the yes. Nothing changes. |
| The console can't be reached after a yes | Nothing changes. A no counts anyway, and is told later. |
| `remote-changes stop` or a new connection while someone decides | The yes counts for nothing, also when it is allowed again meanwhile. |
| Two people here decide about the same change | The first decision stays. |
| The log can't be read or written | Nothing is changed, because it holds what someone here said no to. Reports go on. |
| The console is older, slow or sends nonsense | No change is made. The report goes out. |
| The console is hostile, and changes are allowed | It can rename sets, put backups off, up to once a week, and keep more. A change without a yes makes backups less frequent. It can add one extra backup only after one that started very late. To delete older backups sooner, or to have other folders read, it needs a yes here. That stays visible here, in the app and in `remote-changes log`. |
| Names with control characters, or ones that change the direction of text | The change is refused. What is shown here has none. |
| A copy of the data folder | It makes no changes, as it sends no reports. |

## What can go wrong

| What happens | Result |
|---|---|
| Two check-ins, or a check-in and a `connect` or `disconnect`, at once | `console.lock` lets one through. The others say so, or do nothing. The Mac's hourly job is installed and removed under the same lock. |
| A missing or old installed helper, a disabled job or an interrupted installation | Settings checks that the helper in Applications supports `check-in`, the saved job is intact and launchd has loaded it. Reports after scheduled backups still run. |
| A different job has the same label | Leave it alone. A loaded job must match the plist path, installed helper and complete command arguments, with no data directory override. |
| A stop while removing the hourly job | Save the ended connection or finish removing the local connection first. Delete the owned plist before unloading the job, which can terminate its own check-in. A later check-in retries cleanup without sending anything. |
| A stop after the person's yes, before the console hears it | The connection is saved first with `confirmed: false`. The next check-in confirms it. If the code has expired by then, the connection ends and `connect` starts again. |
| A stop between storing the key and writing `console.json` | An unused key stays in the secret store. The console never connected it. |
| A stop between the console storing runs and recording that here | They are sent again and matched by id. |
| A stop in the middle of `disconnect` | The key goes before the file. `disconnect` can be run again. The console may still list the computer, which then becomes silent. |
| The data folder is copied to another computer | `console.json` holds a hash of the computer's own id. A copy sends nothing and can't end the original's connection, and disconnecting it says to leave that one on the console. Two computers whose own ids are equal, such as cloned virtual machines, aren't told apart. A computer without an id of its own can't connect. |
| The clock is wrong or changed | A last contact in the future counts as due. The console measures silence with its own clock. |
| An entry in the history can't be read or sent | It is left out. The ones after it still go. |
| Work ends while a check-in runs | That one finishes first. The one after it sends the result. |
| The configuration is so large that the console would refuse the report | Reports include up to 200 sets and 50 destinations per set. For sets over 800,000 bytes in total, shorten names first, then include only the first 10 destinations of each set. |
| The history or configuration can't be read | The check-in says that the computer needs attention, and the console keeps the sets it had. |
| The console is slow, down, or something else answers | Each request takes at most 20 seconds, a check-in about 60, and the process is stopped after 120. On Linux the next tick can start that much later, at most once in 15 minutes. |
| The console is hostile | It learns what is listed above, can't redirect a request, and can end its own connection, which removes its hourly job. It can't change settings unless that was allowed here, and then only as described above. |
| `console.json` is damaged or from a newer version | It is an error, never "not connected". |

## Files

`console.json` (host-local, mode `0600`, never in `config export`):

| Field | |
|---|---|
| `version` | `1` |
| `address`, `owner` | the console, and the name and email address of the person who was agreed to |
| `secretId` | the key's id in the secret store |
| `computer` | hash of this computer's own id |
| `connectedAt`, `confirmed`, `ended` | |
| `permission` | an id while the console may ask for changes, a new one each time it is allowed. Missing means no |
| `waitingChanges` | how many waited for a yes at the last check-in, for the app's banner |
| `sentRuns`, `lastSentRunId` | how far the history was sent |
| `lastAttempt`, `lastSuccess`, `problem`, `problemBefore` | the last check-in; `problem` is `unfinished` while it runs, and for its first two minutes `problemBefore`, the one from before it, is shown instead; otherwise it is one of `unreachable`, `refused`, `unexpectedAnswer`, `keyUnreadable`, `curlMissing`, `copied`, `noIdentity` |

`remote-changes.json` (host-local, mode `0600`, never in `config export`) has
`version` `1` and up to 500 `entries`: the connection and number of the change,
its set, who asked, when it was done, whether someone here said yes, `outcome`
(`started`, `applied` or `refused`) and why, and the settings before and after.
When it is full, the oldest refused ones go first, except those that someone
here said no to. It stays when the computer
is disconnected.

`secret list` doesn't show the console's key, because it lists destinations.

`curl` has to be installed. macOS and most Linux systems have it.
