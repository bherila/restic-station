# Release checklist

Manual process for cutting a Restic Station release. There is no release automation yet; every step below is run by hand from a clean, green `main`.

## 0. Pre-flight

- [ ] CI green on `main` — all five jobs (`linux`, `macos`, `release-linux`, `linux-integration`, `linux-runtime-verify`; see `docs/testing.md`'s CI table).
- [ ] No open issues labeled release-blocking.

## 1. Version bump

Both fields live in `project.yml` (they flow into the app *and* embedded helper Info.plists via xcodegen):

| Field | Meaning |
|---|---|
| `MARKETING_VERSION` | User-visible semver, e.g. `0.2.0` |
| `CURRENT_PROJECT_VERSION` | Monotonic build number; bump by 1 every release |

Also set `Version.version` in `Helper/Sources/Commands/Version.swift` to the same `MARKETING_VERSION` — the Linux helper has no bundle to read it from, and `VersionReportTests` fails until the two match. `CURRENT_PROJECT_VERSION` is what Sparkle orders updates by, and `scripts/make-appcast.sh` refuses a build that isn't newer than the published one.

After editing: `./scripts/bootstrap.sh` (re-runs `xcodegen generate`), commit as `Release vX.Y.Z`.

## 2. Build — `scripts/release.sh build`

The release script uses `scripts/build-macos.sh` for the universal build.
Derived data lives in `build.noindex` and the temporary signing and archive
copy in `dist/stage-<tag>.noindex`. The installed app name and the archive
layout are unchanged.

Requires a machine with full Xcode (not CLT-only). Build the release
artifacts **before** step 5, so the manual verification runs against the
exact files that will be published:

```sh
export RELEASE_GPG_KEY=<OpenPGP fingerprint>                       # signs tarballs, SHA256SUMS, tag
export RESTIC_STATION_SIGNING_KEYCHAIN=… RESTIC_STATION_SIGNING_KEYCHAIN_PASSWORD_FILE=…   # §3
export SPARKLE_KEY_FILE=…                                         # §Updates (or the login keychain)
scripts/release.sh build X.Y.Z                                    # → dist/vX.Y.Z/, nothing published
```

This builds the universal app, signs it (§3), and produces everything §6
publishes; see §6 for its checks. Nothing in `dist/vX.Y.Z` may change after
this step — `publish` verifies every file against the manifest written here.

## 3. Sign — the release identity

Restic Station is **not** signed with a Developer ID and is **not** notarized;
that is permanent. Releases are signed with the project's own **self-signed
code-signing certificate** (SHA-1 `8c6fa76a26165b3aee42279c994b949f745bd00d`,
pinned in `scripts/sign-release.sh`), held by the maintainer in a dedicated
keychain file outside the login keychain.

macOS does not trust that certificate, and does not need to. What it buys is
a designated requirement that is the same for every release —
`identifier "net.herila.ResticStation" and certificate root = H"8c6f…d00d"`
(and `net.herila.ResticStation.helper` for the embedded helper) — which is
what TCC keys a Full Disk Access grant to. An ad-hoc signature's requirement
is the build's own `cdhash`, which changes every release, so an ad-hoc update
loses the grant; a release-identity update keeps it (verified 2026-09-30:
a same-certificate rebuild kept its grant, an ad-hoc build of the same bundle
ID was denied). Sparkle checks code signatures without asking macOS to trust
the certificate, so updates are unaffected (§Updates).

```sh
RESTIC_STATION_SIGNING_KEYCHAIN=<keychain file> \
RESTIC_STATION_SIGNING_KEYCHAIN_PASSWORD_FILE=<its password file> \
scripts/sign-release.sh "$APP"
```

The script signs inside-out — the embedded helper (with the stable identifier
`net.herila.ResticStation.helper`; the linker's default embeds a per-build
UUID), Sparkle's nested helpers in Sparkle's documented order, then the app
with `App/ResticStation.entitlements`, which drops Xcode's debug-only
`get-task-allow` — and refuses to finish unless both designated requirements
are exactly the pinned ones. `scripts/sign-release.sh --verify "$APP"` checks a
bundle without signing it; `make-appcast.sh` runs it and refuses any other
signature, ad-hoc included.

Consequences, stated in every release's notes:

- **First install:** Gatekeeper blocks a downloaded app that isn't notarized.
  The user clears quarantine (`xattr -dr com.apple.quarantine "/Applications/Restic Station.app"`)
  or approves it in System Settings → Privacy & Security → Open Anyway.
  Updates installed by Sparkle don't go through this.
- **Full Disk Access:** granted once to the app and to `restic-station-helper`,
  it survives updates signed with the release identity. The first
  release-identity build after an ad-hoc one (v0.1.2, after v0.1.1) is a new
  identity to TCC, so that one update needs the grants again.
- **If the certificate is lost,** a new one works the same way, but the first
  release signed with it costs every installed copy one more re-grant, and the
  pin in `scripts/sign-release.sh` changes.

## 4. Notarize

Not applicable — notarization requires a Developer ID.

## 5. Release-artifact verification

- [ ] Run **every** manual checklist in [testing.md §Layer 3](testing.md#layer-3--manual-checklists-docstasks-reference-these-run-before-tagging-a-release) with the app from `dist/vX.Y.Z/restic-station-macos-universal-vX.Y.Z.tar.gz` (step 2's output — the exact archive `publish` uploads; its SHA-256 is in `dist/vX.Y.Z/.manifest`) copied to `/Applications`, and record the required build SHA/artifact identity with each result. This includes SMAppService, stall detection, FDA, the Keychain evidence matrix, sleep/catch-up, physical-mirror recovery, read-only retention preview, the manual-apply containment refusal, scheduled retention via a due tick, token-confirmed reclaim space, and restores from local, external-volume, and SFTP destinations. These cannot be automated — do not skip them. A release that waives this gate anyway says so in its release notes, and names the evidence that ran instead (for example, the hosted `macOS Release Verification` workflow).

## 6. Tag and publish — `scripts/release.sh publish`

The second phase of the script whose first phase ran in step 2:

```sh
scripts/release.sh publish X.Y.Z --notes ~/release-notes-vX.Y.Z.md   # outside the repo: publish needs a clean tree
```

`build` requires a clean tree at `origin/main` whose `project.yml` says
`X.Y.Z`, no existing `vX.Y.Z` tag, and a successful `ci.yml` run for that
commit. It builds the universal Release app and refuses unless the app, the
helper and Sparkle all carry arm64 and x86_64 slices and the helper reports
`X.Y.Z`. It then signs the app (§3), makes the Sparkle zip and signed
appcast (`make-appcast.sh`), and writes the macOS tarball (no AppleDouble
files). It takes the Linux tarballs from that CI run's `release-linux`
artifact after verifying its `SHA256SUMS`, and writes `SHA256SUMS` plus a
verified armored OpenPGP signature for every tarball and the checksums.
`RELEASE_SKIP_PRECHECKS=1` builds from any tree for a rehearsal; `publish`
always re-checks.

`build` also records the CI run used, the commit, and a SHA-256 manifest of
every shipped file; a `RELEASE_CI_RUN` override must be a successful CI run of
`HEAD` too. A rehearsal build is marked and can never be published.

`publish` refuses unless `dist/vX.Y.Z` was built from the current `HEAD`, is
not a rehearsal, still matches its manifest exactly (no changed, missing or
extra files), and every OpenPGP signature in it verifies. It can be re-run
after a failure past the tag push: an existing tag pointing at `HEAD` with a
good signature is reused, and an existing release has the verified assets
re-uploaded.
It creates an **OpenPGP**-signed tag (forced with
`-c gpg.format=openpgp`, since git's default may be ssh) and verifies it,
pushes it, and creates the GitHub release as `--latest`, never as a
pre-release, because Sparkle's feed follows `latest`. Finally it downloads
the live `latest/download/appcast.xml` and the update zip and requires both
to be byte-identical to what was built.

The Sparkle zip is the macOS app download: build it with the script (it zips the
final, stapled `$APP`) rather than zipping by hand, because its signature is
what every installed copy checks. Upload `appcast.xml` exactly as the script
wrote it — the feed is signed, and any edit (even whitespace) makes every
installed copy refuse it until it is re-signed.

Release notes should state the signing posture (self-signed release identity, not notarized, and what that means for first install and Full Disk Access), the minimum macOS (14) and restic (≥ 0.18) versions, and link the FDA setup walkthrough in the README.

## 7. Post-release smoke test

On a machine (or account) that has never run the app: download the release zip, unzip, move to `/Applications`, clear quarantine as the release notes say, launch. Complete onboarding through the FDA step and confirm one scheduled backup fires.


## Updates (Sparkle)

The app updates itself with [Sparkle](https://sparkle-project.org) 2.10.1
(pinned exactly in `project.yml`), reading the appcast attached to the
**latest** GitHub release:
`https://github.com/bherila/restic-station/releases/latest/download/appcast.xml`.
GitHub's `latest` skips pre-releases and drafts, so a release that installed
copies should be offered must be published as a normal release.

**Policy** (Info.plist, `App/Resources/Info.plist`): checks once a day
(`SUScheduledCheckInterval` 86400), shows Sparkle's standard update window,
and never installs silently (`SUAllowsAutomaticUpdates` NO). Users can turn
background checks off in Settings → General; "Check for Updates…" is in the
app menu, the menu bar extra, and Settings.

**Signed feed.** The appcast is signed as a whole, not just the archive
(`SURequireSignedFeed`, with `SUVerifyUpdateBeforeExtraction`, which Sparkle
requires alongside it). Sparkle's archive signature covers only the zip, so an
unsigned feed could pair any genuine release archive — including an old one —
with any version number or schema claim. `SUSignedFeedFailureExpirationInterval`
is 0: by default Sparkle falls back, after 20 days of failures, to offering
items from a feed it cannot verify; with 0 a feed that fails verification is
always an error and nothing is downloaded.

**Signing key.** Updates are signed with an Ed25519 key whose public half is
`SUPublicEDKey`. The private key lives in the release machine's login keychain
(generic password, account `restic-station`, service
`https://sparkle-project.org`) with one offline backup kept by the maintainer.
The same key signs the archive and the feed.
**Losing it strands every installed copy**: Sparkle rejects any update not
signed by the key the running app trusts. Rotating it requires an update signed
by the *old* key that ships the new `SUPublicEDKey`. `scripts/make-appcast.sh`
cannot package that transition yet: it verifies every signature against the
key inside the bundle being released, which is the new one. Add a
transitional trust-key option before attempting a rotation.

**Code signing.** Sparkle accepts an update whose EdDSA signature verifies,
and additionally requires a code-signed update to be *validly* signed — a
static validity check with no anchor requirement, which the untrusted release
certificate passes. When the installed copy is signed with the same
certificate, the designated requirements match as well. Releases are signed
with the release identity (§3), so Full Disk Access for the app and the helper
survives updates; the one exception is the first such release after an ad-hoc
one. Verified 2026-09-30 with real Sparkle and a localhost feed: an ad-hoc
build 2 and a release-identity build 2 each installed a release-identity
build 3, whose signature then verified.

**Config schema gate.** Each appcast item carries
`<resticstation:configSchemaVersion>`: the running app may be writing
`config.json` at this schema and install the release without anything changing
for the other hosts that share the file. That is the schema the release writes
every config at (`AppConfig.baselineVersion`), read by
`scripts/make-appcast.sh` from the built helper's `version --json`, never from
source. The running app compares it with its own `AppConfig.baselineVersion`
before Sparkle may offer the update. A release that adds a feature with a newer
schema keeps declaring the baseline, because installing it changes no file
(`docs/data-model.md` §Versioning & migration). The element is
evidence only because the feed is signed: it and the archive's signature sit in
the same signed document, so the claim is bound to that archive.

| Declared schema | Behaviour |
|---|---|
| any, from a feed whose signature did not verify | refused (Sparkle normally stops before this point; the gate re-checks `SUAppcastItem.signingValidationStatus` so it never trusts an unverified claim) |
| equal | offered normally |
| higher, except the retired 6 | an alert explains that installing migrates the shared config and that every host sharing it must upgrade together; "Not Now" cancels, "Continue to Update…" proceeds to Sparkle's window and is remembered for that build |
| 6, when the app writes a lower one | offered normally: 6 is retired and no release writes it (see below) |
| missing or malformed | treated as an unknown change: same alert |
| lower | refused — that release may not read the config this one wrote |

**Builds from `main` that wrote schema 6.** v0.1.4 writes and reads up to 5,
so it takes an entry that declares 5 without an alert. Builds from `main` made
while schema 6 was current have the same gate with 6 as their own schema, so
they refuse that entry as `lower`, even though this release reads what they
wrote. No release ever declared 6, and declaring it for everyone would show
v0.1.4 users a warning that is not true. So `make-appcast.sh` writes two
entries for the same archive:

1. declares 6, with `<sparkle:minimumUpdateVersion>6</sparkle:minimumUpdateVersion>`;
2. declares the release's own schema, for everyone.

Sparkle 2.10.0 (v0.1.4) and 2.10.1 both drop an entry whose
`minimumUpdateVersion` is above the running build, and take the first of two
entries with the same version. v0.1.4 is build 5, so it sees only the second.
A `main` build numbered 6 takes the first. Later releases take it too, and
their gate offers it normally. Two limits:

- The release must have a build number of at least **7**. Sparkle does not
  offer build 6 to a build that is already 6, so `make-appcast.sh` refuses to
  write these entries for a lower one.
- A `main` build made after schema 6 arrived but before the version was set to
  0.1.5 is numbered **5**. Sparkle cannot tell it from v0.1.4, so it refuses
  the update and has to be replaced by hand once.

Remove the first entry when no such build is left.

The element prefix must stay exactly `resticstation:` — Sparkle keys
non-Sparkle elements by their qualified name as written.

**`scripts/make-appcast.sh`** takes the final signed `.app`, zips it, signs the
zip, verifies the signature against the app's own `SUPublicEDKey` with
OpenSSL 3, and writes `appcast.xml`, which it then signs with
`sign_update` and verifies the same way — over the bytes before the trailing
`<!-- sparkle-signatures:` block, the only bytes Sparkle parses — including
that the signed feed still declares the helper's schema. The published feed it
compares against must verify too; its build and schema are read only from the
signed bytes. It refuses a build number not
greater than the published one (Sparkle orders by `CFBundleVersion`, so bump
`CURRENT_PROJECT_VERSION` every release), a schema older than the published
one, and a missing published feed unless `PREVIOUS_APPCAST=none` (first
Sparkle release only). On a schema bump it prepends the fleet warning to the
release notes. Sign from another machine with
`SPARKLE_KEY_FILE=<exported key>`.

**Verified 2026-09-28** on macOS with ad-hoc builds: a build-1 copy under a
separate bundle ID and data directory found a localhost appcast for build 2,
downloaded and installed it, and the result passed
`codesign --verify --deep --strict`. With the same feed declaring schema v5,
it fetched the appcast and stopped at the confirmation without downloading the
archive. With the feed signed, the same build-1 copy installed build 2 from the
signed feed, and after a one-byte edit to that feed it fetched the appcast and
downloaded nothing. Not yet exercised: an update of a
running copy that holds FDA.

---

**Dry-run status (2026-07-27):** steps 1–3 verified with ad-hoc signing.
