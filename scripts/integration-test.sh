#!/usr/bin/env bash
# Deliberately NOT `#!/bin/bash -euo pipefail`, which this script used until
# it first ran on Linux. Darwin splits a shebang's argument string on
# whitespace, so bash there receives `-e -u -o pipefail` and it works; the
# Linux kernel passes the whole remainder as a *single* argument, so bash
# gets one `-euo pipefail` token, consumes the script path as `-o`'s option
# name, and dies with "invalid option name" — at the shebang, before a line
# of this script runs. The `set -euo pipefail` below is the portable way to
# get the same flags, and is now the only thing setting them.
# scripts/integration-test.sh — Layer 2 integration test (docs/testing.md
# §Layer 2, docs/tasks/T19-integration-test.md): builds the real app/helper
# (macOS) or uses an already-built one (Linux — see the override below),
# seeds a real secret (login keychain on macOS, FileSecretStore on Linux),
# and drives `restic-station-helper` against real local restic repositories
# end to end.
#
# Runs on both macOS and Linux (T29 / issue #31 extended this from a
# macOS-only script — see `assert_fixture_flow` for the Linux/M5-specific
# half: importing a config exported from macOS, `secret set` via stdin,
# backup + mirror via `restic copy`, `config validate` correctly excluding a
# set disabled for this machine, and `status --json`).
#
# Local dev escape hatch: on macOS, this machine may have no Xcode.app, in
# which case `xcodebuild` cannot run. On Linux there is no app to build at
# all. Either way, set RESTIC_STATION_HELPER_OVERRIDE to the path of an
# already-built helper binary (e.g. from a throwaway SwiftPM harness, or —
# per issue #31 — the packaged **static** release binary, so this test
# exercises what actually ships rather than a debug build) to skip the
# xcodebuild step entirely. macOS CI never sets this — it always builds the
# real app bundle. Linux CI always sets it, to the static binary.
set -euo pipefail

# ── Fixed test identifiers ──────────────────────────────────────────────
# Fixed (not randomly generated) so failures are reproducible and the
# keychain items this script creates/deletes are always identifiable.
SET_ID="00000000-0000-4000-8000-000000000AAA"
PRIMARY_DEST_ID="00000000-0000-4000-8000-0000000000AA"
SECONDARY_DEST_ID="00000000-0000-4000-8000-0000000000BB"
KEYCHAIN_SERVICE="restic-station"
TEST_PASSWORD="restic-station-integration-test-password"

PRIMARY_DEST_ID_LOWER="$(printf '%s' "$PRIMARY_DEST_ID" | tr '[:upper:]' '[:lower:]')"
SECONDARY_DEST_ID_LOWER="$(printf '%s' "$SECONDARY_DEST_ID" | tr '[:upper:]' '[:lower:]')"

# `uname -s` — "Darwin" or "Linux". Selects the secret backend (keychain vs
# FileSecretStore) for both scenario blocks below: the first (runs 1-4 +
# migration + retention + lock-busy) uses whichever is native to the host it
# runs on (macOS CI: keychain; Linux CI: file, since there is no keychain);
# the M5 fixture-import scenario (§Fixture) always forces the file backend
# regardless of host, matching `scripts/headless-cli-test.sh`'s convention of
# exercising the Linux-default secret path on every platform.
OS_NAME="$(uname -s)"

# ── M5 story: import a config exported from macOS (checked-in fixture) ──
# (docs/tasks/T29 / issue #31 "Linux integration test"). Own IDs, own repos,
# own data directory — kept entirely separate from the SET_ID/PRIMARY_DEST_ID
# scenario above so the two cannot interfere with each other's state or
# machine identity.
FIXTURE_MACHINE_ID="ci-fixture-host"
# Uppercase (matching SET_ID/PRIMARY_DEST_ID's own convention above): Swift's
# `UUID.uuidString` always serializes canonical-uppercase, and idx_select /
# idx_count below do an exact string match against runs/index.jsonl's
# `setId`/`destId` fields — a lowercase constant here would silently never
# match a single record. UUID parsing itself is case-insensitive (these
# still refer to the same ids the lowercase JSON fixture below declares).
FIXTURE_SET_ID="F1000000-0000-4000-8000-000000000001"
FIXTURE_PRIMARY_ID="F1000000-0000-4000-8000-000000000002"
FIXTURE_MIRROR_ID="F1000000-0000-4000-8000-000000000003"
FIXTURE_DISABLED_SET_ID="F1000000-0000-4000-8000-000000000004"
FIXTURE_PASSWORD="fixture-import-integration-test-password"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURE_FILE="$SCRIPT_DIR/fixtures/mac-exported-config.json"

SECONDS=0

# ── Globals populated as the script runs (referenced by cleanup()) ─────
WORK=""
DATA_DIR=""
INDEX_FILE=""
HELPER=""
LOCK_HOLDER_PID=""
TEMP_KEYCHAIN=""
ORIGINAL_DEFAULT_KEYCHAIN=""
ORIGINAL_KEYCHAINS=()

# =========================================================================
# Cleanup (trap): workspace + keychain items + temp keychain + stray procs.
# =========================================================================
cleanup() {
    local exit_code=$?
    set +e

    if [[ -n "$LOCK_HOLDER_PID" ]]; then
        kill "$LOCK_HOLDER_PID" >/dev/null 2>&1
        wait "$LOCK_HOLDER_PID" 2>/dev/null
    fi
    if [[ -n "$HELPER" ]]; then
        pkill -f "$HELPER" >/dev/null 2>&1
    fi

    if [[ "$OS_NAME" == "Darwin" ]]; then
    /usr/bin/security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$PRIMARY_DEST_ID_LOWER" >/dev/null 2>&1
    /usr/bin/security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$SECONDARY_DEST_ID_LOWER" >/dev/null 2>&1
    fi

    if [[ -n "$TEMP_KEYCHAIN" ]]; then
        if [[ ${#ORIGINAL_KEYCHAINS[@]} -gt 0 ]]; then
            security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}" >/dev/null 2>&1
        fi
        if [[ -n "$ORIGINAL_DEFAULT_KEYCHAIN" ]]; then
            security default-keychain -d user -s "$ORIGINAL_DEFAULT_KEYCHAIN" >/dev/null 2>&1
        fi
        security delete-keychain "$TEMP_KEYCHAIN" >/dev/null 2>&1
    fi

    if [[ -n "$WORK" && -d "$WORK" ]]; then
        rm -rf "$WORK"
    fi

    exit "$exit_code"
}
# RESTIC_STATION_IT_NO_CLEANUP=1: local debugging escape hatch that skips
# the workspace teardown below, so $WORK (printed by setup_workspace's log
# line) survives a failure for inspection. Never set in CI.
[[ -n "${RESTIC_STATION_IT_NO_CLEANUP:-}" ]] || trap cleanup EXIT

log() { printf '\n=== %s ===\n' "$*"; }

# Dumps index.jsonl + the state files an assertion is most likely to need,
# then exits 1. Every assertion function calls this on failure.
fail() {
    local step="$1"
    shift
    {
        echo
        echo "==============================================================="
        echo "ASSERTION FAILED at step: $step"
        echo "Reason: $*"
        echo "==============================================================="
        echo "--- runs/index.jsonl ---"
        if [[ -f "$INDEX_FILE" ]]; then cat "$INDEX_FILE"; else echo "(missing)"; fi
        echo "--- state/repo-status-${PRIMARY_DEST_ID}.json ---"
        cat "$DATA_DIR/state/repo-status-${PRIMARY_DEST_ID}.json" 2>/dev/null || echo "(missing)"
        echo "--- state/repo-status-${SECONDARY_DEST_ID}.json ---"
        cat "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" 2>/dev/null || echo "(missing)"
        echo "--- state/schedule-state.json ---"
        cat "$DATA_DIR/state/schedule-state.json" 2>/dev/null || echo "(missing)"
        echo "--- config.json ---"
        cat "$DATA_DIR/config.json" 2>/dev/null || echo "(missing)"
        echo "==============================================================="
    } >&2
    exit 1
}

# =========================================================================
# JSON helpers: jq is a required preflight dependency. CI installs it, and a
# missing local dependency fails before the script creates any test state.
# =========================================================================

jlen() { # stdin: a JSON array -> its length
    jq 'length'
}

json_field() { # json_field <file> <field> -> raw value, "" if missing/null
    local file="$1" field="$2"
    [[ -f "$file" ]] || { echo ""; return 0; }
    # NOT `.[$f] // empty` — jq's `//` treats JSON `false` (and 0, "") as
    # falsy too, which would silently swallow `"reachable": false`.
    jq -r --arg f "$field" 'if .[$f] == null then "" else .[$f] end' "$file"
}

field_of() { # field_of <json-line> <field> -> raw value, "" if missing/null
    local line="$1" field="$2"
    [[ -n "$line" ]] || { echo ""; return 0; }
    # See json_field's comment above re: `//` and JSON `false`.
    printf '%s' "$line" | jq -r --arg f "$field" 'if .[$f] == null then "" else .[$f] end'
}

# idx_select KIND STATUS SETID DESTID GROUPID
# Prints matching runs/index.jsonl lines (compact JSON, one per line, file
# order — oldest first). STATUS/DESTID/GROUPID may be "" for "any".
idx_select() {
    local kind="$1" status="$2" setId="$3" destId="$4" groupId="$5"
    [[ -f "$INDEX_FILE" ]] || return 0
    jq -c \
        --arg k "$kind" --arg st "$status" --arg s "$setId" --arg d "$destId" --arg g "$groupId" '
        select(.kind == $k and .setId == $s)
        | select($st == "" or .status == $st)
        | select($d == "" or .destId == $d)
        | select($g == "" or .groupId == $g)
    ' "$INDEX_FILE" 2>/dev/null || true
}

idx_count() { # same args as idx_select -> match count
    idx_select "$@" | grep -c . || true
}

# =========================================================================
# Preflight
# =========================================================================

preflight_restic() {
    if command -v restic >/dev/null 2>&1; then
        return 0
    fi
    if [[ -z "${CI:-}" ]]; then
        echo "restic not found on PATH — skipping integration test (not running in CI)."
        exit 0
    fi
    echo "FATAL: restic not found on PATH in CI." >&2
    exit 1
}

preflight_jq() {
    command -v jq >/dev/null 2>&1 && return 0
    echo "FATAL: jq is required for integration-test.sh JSON assertions. Install jq and rerun." >&2
    exit 1
}

# =========================================================================
# Workspace + keychain setup
# =========================================================================

setup_workspace() {
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/restic-station-it.XXXXXX")"
    # macOS $TMPDIR ends in "/", so the template above yields a "//" in the
    # path. restic normalizes that away in the snapshot `paths` it records,
    # while config.json keeps whatever string it was given — and purge
    # attribution compares the two as strings. Collapsing it here keeps the
    # harness testing purge behavior rather than that mismatch.
    WORK="$(printf '%s' "$WORK" | sed 's:///*:/:g')"
    DATA_DIR="$WORK/data"
    INDEX_FILE="$DATA_DIR/runs/index.jsonl"
    SOURCE_DIR="$WORK/source"
    PRIMARY_REPO="$WORK/repo-primary"
    SECONDARY_REPO="$WORK/repo-secondary"
    SECONDARY_REPO_PARKED="$WORK/repo-secondary.unplugged"

    mkdir -p "$DATA_DIR" "$SOURCE_DIR/subdir"
    echo "file one"   > "$SOURCE_DIR/a.txt"
    echo "file two"   > "$SOURCE_DIR/b.txt"
    echo "file three" > "$SOURCE_DIR/subdir/c.txt"

    export RESTIC_STATION_DATA_DIR="$DATA_DIR"
    log "Workspace: $WORK"
}

mutate_source() {
    echo "mutation at $(date -u +%Y%m%dT%H%M%SZ) ($RANDOM)" >> "$SOURCE_DIR/a.txt"
}

# On CI the login keychain is normally unlocked already (macos-15 runners);
# if the default keychain is unavailable/locked, fall back to a temporary
# keychain, made default + first in the search list for the run, restored
# in cleanup().
setup_keychain_access() {
    if security show-keychain-info >/dev/null 2>&1; then
        log "Default keychain is accessible — using it directly."
        return 0
    fi

    log "Default keychain unavailable/locked — creating a temporary test keychain."
    ORIGINAL_DEFAULT_KEYCHAIN="$(security default-keychain -d user 2>/dev/null | tr -d ' \t' | sed -e 's/^"//' -e 's/"$//')"

    ORIGINAL_KEYCHAINS=()
    while IFS= read -r line; do
        local clean
        clean="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
        [[ -n "$clean" ]] && ORIGINAL_KEYCHAINS+=("$clean")
    done < <(security list-keychains -d user)

    TEMP_KEYCHAIN="$WORK/integration-test.keychain-db"
    security create-keychain -p "" "$TEMP_KEYCHAIN"
    security set-keychain-settings "$TEMP_KEYCHAIN"
    security unlock-keychain -p "" "$TEMP_KEYCHAIN"
    security list-keychains -d user -s "$TEMP_KEYCHAIN" "${ORIGINAL_KEYCHAINS[@]}"
    security default-keychain -d user -s "$TEMP_KEYCHAIN"
}

seed_keychain() {
    log "Seeding keychain items for the two test destinations"
    local acct
    for acct in "$PRIMARY_DEST_ID_LOWER" "$SECONDARY_DEST_ID_LOWER"; do
        # Delete-first for idempotency (docs/keychain-and-fda.md §1): a
        # leftover item from a previous crashed run must not carry stale
        # ACLs or a different password.
        /usr/bin/security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$acct" >/dev/null 2>&1 || true
        /usr/bin/security add-generic-password \
            -s "$KEYCHAIN_SERVICE" -a "$acct" -w "$TEST_PASSWORD" -T /usr/bin/security
    done
}

# Seeds the two test destinations' passwords via FileSecretStore, through
# `secret set` reading a pipe — never argv (T23's own rule, asserted again
# here against the real built binary). Requires $HELPER to already be built.
seed_file_secrets() {
    log "Seeding FileSecretStore passwords for the two test destinations (secret set, via stdin)"
    printf '%s' "$TEST_PASSWORD" | "$HELPER" secret set --dest "$PRIMARY_DEST_ID"
    printf '%s' "$TEST_PASSWORD" | "$HELPER" secret set --dest "$SECONDARY_DEST_ID"
}

# Picks the secret backend for the runs-1-4 scenario: keychain on macOS
# (the platform it actually ships on), FileSecretStore on Linux (there is no
# keychain). Must run AFTER build_helper AND after write_config — the Linux
# path needs $HELPER to seed via `secret set`, which in turn refuses a --dest
# that is not already a configured destination.
setup_secret_backend() {
    if [[ "$OS_NAME" == "Darwin" ]]; then
        setup_keychain_access
        seed_keychain
    else
        export RESTIC_STATION_SECRET_BACKEND=file
        seed_file_secrets
    fi
}

# The exact `RESTIC_PASSWORD_COMMAND` restic authenticates with for a given
# lowercased destination id, matching whichever backend `setup_secret_backend`
# chose. Quoting rule (needed because $HELPER can contain a space, e.g. the
# app bundle's "Restic Station.app"): double-quote only when the path has a
# character outside [A-Za-z0-9/._+=:,@-] — same rule
# `scripts/secret-cli-test.sh` step 7 documents and applies.
password_command_for() { # password_command_for <lowercased-dest-id>
    local dest_lower="$1"
    if [[ "$OS_NAME" == "Darwin" ]]; then
        echo "/usr/bin/security find-generic-password -s $KEYCHAIN_SERVICE -a $dest_lower -w"
    elif [[ "$HELPER" =~ ^[A-Za-z0-9/._+=:,@-]+$ ]]; then
        echo "$HELPER print-password --dest $dest_lower"
    else
        echo "\"$HELPER\" print-password --dest $dest_lower"
    fi
}

# =========================================================================
# Build
# =========================================================================

build_helper() {
    if [[ -n "${RESTIC_STATION_HELPER_OVERRIDE:-}" ]]; then
        HELPER="$RESTIC_STATION_HELPER_OVERRIDE"
        log "Using RESTIC_STATION_HELPER_OVERRIDE: $HELPER"
        [[ -x "$HELPER" ]] || { echo "FATAL: override helper is not executable: $HELPER" >&2; exit 1; }
        return 0
    fi

    if [[ "$OS_NAME" == "Linux" ]]; then
        # There is no app bundle on Linux — plain SwiftPM. CI always sets
        # RESTIC_STATION_HELPER_OVERRIDE to the packaged **static** release
        # binary instead (issue #31: test what ships, not a debug build);
        # this path is the local-dev fallback for running this script
        # directly on a Linux box.
        # Release: every pinned restic launch hashes the whole restic binary,
        # and the portable SHA-256 used on Linux takes many seconds per launch
        # in a debug build. Reclaiming a mirror makes about eight of them.
        log "Building via swift build -c release (Linux, no override given)"
        (cd "$REPO_ROOT" && swift build -c release --product restic-station-helper)
        HELPER="$REPO_ROOT/.build/release/restic-station-helper"
        [[ -x "$HELPER" ]] || { echo "FATAL: helper not found at $HELPER after build." >&2; exit 1; }
        return 0
    fi

    if [[ ! -d "$REPO_ROOT/ResticStation.xcodeproj" ]]; then
        command -v xcodegen >/dev/null 2>&1 || { echo "FATAL: xcodegen not found and no project present." >&2; exit 1; }
        log "Generating Xcode project (xcodegen generate)"
        (cd "$REPO_ROOT" && xcodegen generate)
    fi

    command -v xcodebuild >/dev/null 2>&1 || { echo "FATAL: xcodebuild not found." >&2; exit 1; }
    log "Building via xcodebuild -derivedDataPath \"$WORK/dd.noindex\""
    (cd "$REPO_ROOT" && xcodebuild -scheme "Restic Station" build CODE_SIGNING_ALLOWED=NO -derivedDataPath "$WORK/dd.noindex")

    local app="$WORK/dd.noindex/Build/Products/Debug/Restic Station.app"
    HELPER="$app/Contents/MacOS/restic-station-helper"
    [[ -x "$HELPER" ]] || { echo "FATAL: helper not found at $HELPER after build." >&2; exit 1; }
}

# =========================================================================
# Config
# =========================================================================

# write_config <retention-json-or-null>
#
# Deliberately written at schema **version 1**, with `resticPath` in
# config.json: every helper invocation below therefore runs the real v1 → v5
# migration (docs/data-model.md §Versioning & migration) against a real
# restic, which `assert_migration` checks once up front. Rewriting the file
# at v1 again between scenarios is fine — migration is idempotent and never
# overwrites the backup it already took.
write_config() {
    local retention_json="$1"
    local restic_bin
    restic_bin="$(command -v restic)"
    cat > "$DATA_DIR/config.json" <<EOF
{
  "version": 1,
  "resticPath": "$restic_bin",
  "showMenuBarIcon": true,
  "sets": [
    {
      "id": "$SET_ID",
      "name": "Integration Test Set",
      "sources": ["$SOURCE_DIR"],
      "excludes": [],
      "schedule": {"kind": "everyMinutes", "minutes": 5},
      "retention": $retention_json,
      "checkPolicy": null,
      "stalenessWarningDays": 14,
      "destinations": [
        {
          "id": "$PRIMARY_DEST_ID",
          "label": "Primary",
          "repoURL": "$PRIMARY_REPO",
          "isPrimary": true,
          "nonSecretEnv": {}
        },
        {
          "id": "$SECONDARY_DEST_ID",
          "label": "Secondary",
          "repoURL": "$SECONDARY_REPO",
          "isPrimary": false,
          "nonSecretEnv": {}
        }
      ]
    }
  ]
}
EOF
}

# =========================================================================
# Direct restic helpers (primary init + read-only snapshot checks; the
# helper CLI owns every other restic invocation)
# =========================================================================

restic_primary() {
    RESTIC_PASSWORD_COMMAND="$(password_command_for "$PRIMARY_DEST_ID_LOWER")" \
        restic -r "$PRIMARY_REPO" "$@"
}

restic_secondary_at() { # restic_secondary_at <repo-path> <args...>
    local repo="$1"
    shift
    RESTIC_PASSWORD_COMMAND="$(password_command_for "$SECONDARY_DEST_ID_LOWER")" \
        restic -r "$repo" "$@"
}

primary_snapshot_count() { restic_primary snapshots --json | jlen; }
secondary_snapshot_count_at() { restic_secondary_at "$1" snapshots --json | jlen; }

init_primary() {
    log "Initializing the primary repository directly via restic (proves the $([[ "$OS_NAME" == "Darwin" ]] && echo keychain || echo FileSecretStore) path)"
    restic_primary init --json >/dev/null
}

init_secondary() {
    log "Initializing the secondary repository via helper init-secondary"
    local out rc
    set +e
    out="$("$HELPER" init-secondary --set "$SET_ID" --dest "$SECONDARY_DEST_ID" 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "init-secondary" "exit $rc: $out"
}

# =========================================================================
# Helper invocation
# =========================================================================

run_backup() { # sets BACKUP_OUT / BACKUP_RC
    set +e
    BACKUP_OUT="$("$HELPER" run-set --set "$SET_ID" --kind backup 2>&1)"
    BACKUP_RC=$?
    set -e
}

# =========================================================================
# Assertions — one function per Layer-2 step, each with its own clear
# failure message (testing.md §Layer 2 / T19 acceptance criteria).
# =========================================================================

assert_run1() {
    local step="run1 (first backup)"
    log "$step"
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"

    local pcount scount
    pcount="$(primary_snapshot_count)"
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    [[ "$pcount" -eq 1 ]] || fail "$step" "expected 1 primary snapshot, got $pcount"
    [[ "$scount" -eq 1 ]] || fail "$step" "expected 1 secondary snapshot, got $scount"

    local backup_line group_id copy_line
    backup_line="$(idx_select backup success "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    [[ -n "$backup_line" ]] || fail "$step" "no successful backup index record found"
    group_id="$(field_of "$backup_line" groupId)"
    [[ -n "$group_id" ]] || fail "$step" "backup record has no groupId"

    copy_line="$(idx_select copy success "$SET_ID" "$SECONDARY_DEST_ID" "$group_id" | tail -n1)"
    [[ -n "$copy_line" ]] || fail "$step" "no successful copy record sharing groupId $group_id"

    local primary_synced secondary_synced
    primary_synced="$(json_field "$DATA_DIR/state/repo-status-${PRIMARY_DEST_ID}.json" lastSyncedAt)"
    secondary_synced="$(json_field "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" lastSyncedAt)"
    [[ -n "$primary_synced" ]] || fail "$step" "primary repo-status lastSyncedAt not set"
    [[ -n "$secondary_synced" ]] || fail "$step" "secondary repo-status lastSyncedAt not set"

    RUN1_GROUP_ID="$group_id"
    log "$step OK (groupId=$group_id)"
}

assert_run2() {
    local step="run2 (mutate source, run again)"
    log "$step"
    mutate_source
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"

    local pcount scount
    pcount="$(primary_snapshot_count)"
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    [[ "$pcount" -eq 2 ]] || fail "$step" "expected 2 primary snapshots, got $pcount"
    [[ "$scount" -eq 2 ]] || fail "$step" "expected 2 secondary snapshots, got $scount"

    local backup_line group_id copy_line
    backup_line="$(idx_select backup success "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    group_id="$(field_of "$backup_line" groupId)"
    [[ -n "$group_id" && "$group_id" != "$RUN1_GROUP_ID" ]] || fail "$step" "expected a new groupId, got '$group_id' (run1 was '$RUN1_GROUP_ID')"
    copy_line="$(idx_select copy success "$SET_ID" "$SECONDARY_DEST_ID" "$group_id" | tail -n1)"
    [[ -n "$copy_line" ]] || fail "$step" "no successful copy record sharing groupId $group_id"

    RUN2_GROUP_ID="$group_id"
    SECONDARY_SYNCED_AFTER_RUN2="$(json_field "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" lastSyncedAt)"
    log "$step OK (groupId=$group_id)"
}

assert_run3() {
    local step="run3 (unplug secondary)"
    log "$step"
    mv "$SECONDARY_REPO" "$SECONDARY_REPO_PARKED"
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"

    local pcount scount
    pcount="$(primary_snapshot_count)"
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO_PARKED")"
    [[ "$pcount" -eq 3 ]] || fail "$step" "expected 3 primary snapshots, got $pcount"
    [[ "$scount" -eq 2 ]] || fail "$step" "expected secondary to stay at 2 snapshots (offline), got $scount"

    local backup_line group_id copy_count
    backup_line="$(idx_select backup success "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    group_id="$(field_of "$backup_line" groupId)"
    [[ -n "$group_id" && "$group_id" != "$RUN2_GROUP_ID" ]] || fail "$step" "expected a new groupId, got '$group_id'"

    copy_count="$(idx_count copy "" "$SET_ID" "$SECONDARY_DEST_ID" "$group_id")"
    [[ "$copy_count" -eq 1 ]] || fail "$step" "expected exactly one mirror result, found $copy_count"
    [[ "$(idx_count copy skipped "$SET_ID" "$SECONDARY_DEST_ID" "$group_id")" -eq 1 ]] \
        || fail "$step" "expected a skipped copy in the backup group"

    local reachable secondary_synced
    reachable="$(json_field "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" reachable)"
    [[ "$reachable" == "false" ]] || fail "$step" "expected secondary reachable:false, got '$reachable'"
    secondary_synced="$(json_field "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" lastSyncedAt)"
    [[ "$secondary_synced" == "$SECONDARY_SYNCED_AFTER_RUN2" ]] \
        || fail "$step" "secondary lastSyncedAt changed while offline (was '$SECONDARY_SYNCED_AFTER_RUN2', now '$secondary_synced')"

    RUN3_GROUP_ID="$group_id"
    log "$step OK (groupId=$group_id, secondary correctly offline)"
}

assert_run4() {
    local step="run4 (replug secondary, catch up)"
    log "$step"
    mv "$SECONDARY_REPO_PARKED" "$SECONDARY_REPO"
    mutate_source
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"

    local pcount scount
    pcount="$(primary_snapshot_count)"
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    [[ "$pcount" -eq 4 ]] || fail "$step" "expected 4 primary snapshots, got $pcount"
    [[ "$scount" -eq 4 ]] || fail "$step" "expected secondary to catch up to 4 snapshots, got $scount"

    local backup_line group_id copy_line
    backup_line="$(idx_select backup success "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    group_id="$(field_of "$backup_line" groupId)"
    [[ -n "$group_id" && "$group_id" != "$RUN3_GROUP_ID" ]] || fail "$step" "expected a new groupId, got '$group_id'"
    copy_line="$(idx_select copy success "$SET_ID" "$SECONDARY_DEST_ID" "$group_id" | tail -n1)"
    [[ -n "$copy_line" ]] || fail "$step" "no successful copy record for the catch-up run"

    log "$step OK (groupId=$group_id)"
}

# #78: `backup dry-run` against the real primary. The point is what it does
# NOT do, so every assertion after the first is about state that must be
# byte-for-byte what it was: snapshot counts on both repositories, the run
# index, schedule state and both repo-status files. A held set lock must
# make it exit 2 without leaving the `skipped` record `run-set` writes.
assert_backup_dry_run() {
    local step="backup dry-run (no snapshot, no run record, no state change)"
    log "$step"

    echo "dry-run only $RANDOM" > "$SOURCE_DIR/dry-run-new.txt"

    local pcount_before scount_before index_before state_before
    pcount_before="$(primary_snapshot_count)"
    scount_before="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    index_before="$(cat "$INDEX_FILE")"
    state_before="$(cat "$DATA_DIR/state/schedule-state.json" \
        "$DATA_DIR/state/repo-status-${PRIMARY_DEST_ID}.json" \
        "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json")"

    local out err rc
    set +e
    out="$("$HELPER" backup dry-run --set "$SET_ID" --json 2>"$WORK/dry-run.err")"
    rc=$?
    set -e
    err="$(cat "$WORK/dry-run.err")"
    [[ $rc -eq 0 ]] || fail "$step" "backup dry-run exited $rc: $out $err"
    echo "$out" | jq -e '.ok == true and .data.operation == "backup-dry-run"' >/dev/null \
        || fail "$step" "not one success envelope on stdout: $out"
    echo "$out" | jq -e '.data.outcome == "success" and .data.summary.filesNew >= 1' >/dev/null \
        || fail "$step" "expected a success projecting the new file: $out"
    # Path-free: neither the source tree nor the unsaved snapshot id that
    # restic prints for a dry run may reach the published document.
    [[ "$out" != *"$SOURCE_DIR"* ]] || fail "$step" "JSON output names the source path: $out"
    echo "$out" | jq -e '[.. | objects | has("snapshotId")] | any | not' >/dev/null \
        || fail "$step" "JSON output carries a snapshotId: $out"

    [[ "$(primary_snapshot_count)" -eq "$pcount_before" ]] \
        || fail "$step" "primary snapshot count changed ($pcount_before -> $(primary_snapshot_count))"
    [[ "$(secondary_snapshot_count_at "$SECONDARY_REPO")" -eq "$scount_before" ]] \
        || fail "$step" "secondary snapshot count changed"
    [[ "$(cat "$INDEX_FILE")" == "$index_before" ]] || fail "$step" "runs/index.jsonl changed"
    [[ "$(cat "$DATA_DIR/state/schedule-state.json" \
        "$DATA_DIR/state/repo-status-${PRIMARY_DEST_ID}.json" \
        "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json")" == "$state_before" ]] \
        || fail "$step" "schedule state or repo-status changed"

    mkdir -p "$DATA_DIR/locks"
    python3 - "$DATA_DIR/locks/set-${SET_ID}.lock" <<'PY' &
import fcntl, sys, time
f = open(sys.argv[1], "a+")
fcntl.flock(f.fileno(), fcntl.LOCK_EX)
time.sleep(20)
PY
    LOCK_HOLDER_PID=$!
    sleep 1
    set +e
    out="$("$HELPER" backup dry-run --set "$SET_ID" --json 2>/dev/null)"
    rc=$?
    set -e
    kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
    LOCK_HOLDER_PID=""
    [[ $rc -eq 2 ]] || fail "$step" "expected exit 2 while the set lock is held, got $rc: $out"
    echo "$out" | jq -e '.ok == false and .error.code == "set_busy"' >/dev/null \
        || fail "$step" "expected a set_busy envelope: $out"
    [[ "$(cat "$INDEX_FILE")" == "$index_before" ]] || fail "$step" "a busy dry run wrote a run record"

    log "$step OK"
}

# T24: end-to-end proof that a real v1 config, loaded by the real helper,
# migrates non-destructively and keeps backing up exactly what it did before.
# Runs after the first backup, so migration has definitely happened.
assert_migration() {
    local step="migration (v1 -> v5, resticPath relocated, v1 backed up)"
    log "$step"

    local version restic_in_config machine_id machine_restic
    version="$(jq -r '.version' "$DATA_DIR/config.json")"
    restic_in_config="$(jq -r '.resticPath' "$DATA_DIR/config.json")"
    [[ "$version" == "5" ]] || fail "$step" "expected config.json at version 5, got '$version'"
    [[ "$restic_in_config" == "null" ]] || fail "$step" "expected resticPath cleared, got '$restic_in_config'"

    # No `machines` keys invented: absence already means "runs everywhere".
    local machines_count
    machines_count="$(jq '[.sets[] | select(has("machines"))] | length' "$DATA_DIR/config.json")"
    [[ "$machines_count" -eq 0 ]] || fail "$step" "migration invented $machines_count machines keys"

    [[ -f "$DATA_DIR/machine.json" ]] || fail "$step" "machine.json was not created"
    machine_id="$(jq -r '.machineId' "$DATA_DIR/machine.json")"
    machine_restic="$(jq -r '.resticPath' "$DATA_DIR/machine.json")"
    [[ "$machine_id" =~ ^[a-z0-9-]+$ ]] || fail "$step" "invalid generated machineId '$machine_id'"
    [[ "$machine_restic" == "$(command -v restic)" ]] \
        || fail "$step" "expected machine.json resticPath '$(command -v restic)', got '$machine_restic'"

    [[ -f "$DATA_DIR/config.v1.backup.json" ]] || fail "$step" "config.v1.backup.json was not written"
    local backup_version
    backup_version="$(jq -r '.version' "$DATA_DIR/config.v1.backup.json")"
    [[ "$backup_version" == "1" ]] || fail "$step" "backup should hold the untouched v1 file, got version '$backup_version'"

    # RESTIC_STATION_MACHINE_ID is documented as non-persistent. Run the real
    # helper under it against a v1 config, so the migration's write path to
    # machine.json fires while the override is in effect: the host's identity
    # on disk must not change. Baking a temporary profile id in here would
    # outlive the variable and silently rebind which `machines` overrides this
    # host applies.
    write_config "null"
    RESTIC_STATION_MACHINE_ID=second-profile "$HELPER" tick >/dev/null 2>&1 || true
    local machine_id_after
    machine_id_after="$(jq -r '.machineId' "$DATA_DIR/machine.json")"
    [[ "$machine_id_after" == "$machine_id" ]] \
        || fail "$step" "RESTIC_STATION_MACHINE_ID was persisted: machineId became '$machine_id_after'"

    log "$step OK (machineId=$machine_id)"
}

# Winds a set's recorded last-backup timestamps back far enough that the next
# `tick` finds it due. Used to drive the real scheduled entry point rather
# than a manual `run-set`, which dispatches with a different trigger.
wind_schedule_back() {
    local set_id="$1" step="$2" file="$DATA_DIR/state/schedule-state.json"
    local marker="$DATA_DIR/state/schedule-state.version-1"
    # Fails loudly THROUGH fail() on every path, labelled with the caller's
    # step. A missing file, a missing set entry, or a renamed field must not
    # quietly wind nothing back — and must not abort as a bare nonzero under
    # `set -e` either, which would skip fail()'s index/state dump and let the
    # EXIT trap delete the evidence before anyone can look at it.
    [[ -f "$file" ]] || fail "$step" "wind_schedule_back: no schedule-state.json at $file"
    [[ -f "$marker" ]] || fail "$step" "wind_schedule_back: no migration marker at $marker"
    local wind_out
    if ! wind_out="$(python3 - "$file" "$set_id" 2>&1 <<'WIND'
import json, sys
path, set_id = sys.argv[1], sys.argv[2]
with open(path) as handle:
    state = json.load(handle)
sets = state.get("sets") or {}
if set_id not in sets:
    sys.exit(f"schedule-state.json has no entry for set {set_id}: {sorted(sets)}")
entry = sets[set_id]
# `lastBackupStart` is the only backup timestamp SetScheduleState encodes.
# Asserted rather than assumed: if it is renamed, this must fail here and
# not silently leave the set not-due.
if "lastBackupStart" not in entry:
    sys.exit(f"no lastBackupStart in schedule-state entry: {sorted(entry)}")
entry["lastBackupStart"] = "2020-01-01T00:00:00Z"
# This test-only time travel cannot truthfully retain the v1 checksum. The
# shell removes the companion migration marker immediately afterward, rolling
# the whole fixture back to the supported pre-migration legacy shape. The tick
# must durably recreate both marker and envelope under the schedule-state lock
# before launching restic.
state.pop("version", None)
state.pop("checksum", None)
with open(path, "w") as handle:
    json.dump(state, handle)
WIND
    )"; then
        fail "$step" "wind_schedule_back: ${wind_out:-python3 failed with no output}"
    fi
    rm -f "$marker"
}

# #111: a mirror is reclaimed only when live listings of both repositories
# show it caught up. Real restic, because the rule rests on what `copy`,
# `rewrite` and `snapshots` actually do with ids, `original` and `tree`.
# Both repositories end as they began: in sync, four snapshots plus the runs
# this step makes.
run_reclaim() { # run_reclaim <args...> -> RECLAIM_OUT / RECLAIM_RC
    set +e
    RECLAIM_OUT="$("$HELPER" maintenance prune --set "$SET_ID" "$@" --json 2>/dev/null)"
    RECLAIM_RC=$?
    set -e
}

expect_reclaim_ok() { # expect_reclaim_ok <step> <what> <args...>
    local step="$1" what="$2"
    shift 2
    run_reclaim "$@"
    [[ $RECLAIM_RC -eq 0 ]] || fail "$step" "$what: expected success, got exit $RECLAIM_RC: $RECLAIM_OUT"
    printf '%s' "$RECLAIM_OUT" | jq -e '.ok == true and .data.status == "success"' >/dev/null \
        || fail "$step" "$what: not a success envelope: $RECLAIM_OUT"
}

# The preview and the real run must refuse alike, write no run record of any
# status, and name the destination that needs attention.
expect_reclaim_refused() { # expect_reclaim_refused <step> <what> <exit> <code> <dest-id> <message-regex>
    local step="$1" what="$2" want_rc="$3" want_code="$4" want_dest="$5" want_message="$6"
    local index_before
    index_before="$(cat "$INDEX_FILE")"
    local mode
    for mode in preview apply; do
        if [[ "$mode" == preview ]]; then
            run_reclaim --dest "$SECONDARY_DEST_ID" --dry-run
        else
            run_reclaim --dest "$SECONDARY_DEST_ID"
        fi
        [[ $RECLAIM_RC -eq $want_rc ]] \
            || fail "$step" "$what ($mode): expected exit $want_rc, got $RECLAIM_RC: $RECLAIM_OUT"
        printf '%s' "$RECLAIM_OUT" | jq -e --arg code "$want_code" --arg dest "$want_dest" --arg re "$want_message" \
            '.ok == false and .error.code == $code and .error.details.destinationId == $dest
                and (.error.message | test($re))' >/dev/null \
            || fail "$step" "$what ($mode): expected $want_code for $want_dest: $RECLAIM_OUT"
        [[ "$(cat "$INDEX_FILE")" == "$index_before" ]] \
            || fail "$step" "$what ($mode): a refusal wrote a run record"
    done
}

stash_repos() {
    cp -R "$PRIMARY_REPO" "$WORK/stash-primary"
    cp -R "$SECONDARY_REPO" "$WORK/stash-secondary"
}

restore_repos() {
    rm -rf "$PRIMARY_REPO" "$SECONDARY_REPO"
    mv "$WORK/stash-primary" "$PRIMARY_REPO"
    mv "$WORK/stash-secondary" "$SECONDARY_REPO"
}

assert_mirror_reclaim_evidence() {
    local step="reclaim a mirror (live evidence, never recorded times)"
    log "$step"

    # ── caught up: previewed, confirmed, recorded once ───────────────────
    local scount prunes_before binding out rc
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    prunes_before="$(idx_count prune success "$SET_ID" "$SECONDARY_DEST_ID" "")"
    expect_reclaim_ok "$step" "caught-up preview" --dest "$SECONDARY_DEST_ID" --dry-run
    binding="$(printf '%s' "$RECLAIM_OUT" | jq -r '.data.confirmationBinding')"
    set +e
    out="$(printf '%s\n' "$binding" | "$HELPER" maintenance prune --set "$SET_ID" \
        --dest "$SECONDARY_DEST_ID" --expected-destination-stdin --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "confirmed reclaim of a caught-up mirror exited $rc: $out"
    [[ "$(idx_count prune success "$SET_ID" "$SECONDARY_DEST_ID" "")" -eq $((prunes_before + 1)) ]] \
        || fail "$step" "the confirmed reclaim did not write exactly one prune record"
    [[ "$(secondary_snapshot_count_at "$SECONDARY_REPO")" -eq "$scount" ]] \
        || fail "$step" "reclaim changed the mirror's snapshots"

    # ── the reported sequence: the mirror misses a backup, then the clock
    #    makes its recorded sync the newer of the two ─────────────────────
    mv "$SECONDARY_REPO" "$SECONDARY_REPO_PARKED"
    mutate_source
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"
    mv "$SECONDARY_REPO_PARKED" "$SECONDARY_REPO"
    python3 - "$DATA_DIR/state/repo-status-${PRIMARY_DEST_ID}.json" "2026-01-01T00:00:50Z" \
        "$DATA_DIR/state/repo-status-${SECONDARY_DEST_ID}.json" "2026-01-01T00:01:40Z" <<'STATUS'
import json, sys
for path, value in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])):
    with open(path) as handle:
        status = json.load(handle)
    if "lastSyncedAt" not in status:
        sys.exit("no lastSyncedAt in " + path)
    status["lastSyncedAt"] = value
    with open(path, "w") as handle:
        json.dump(status, handle)
STATUS
    expect_reclaim_refused "$step" "rolled-back clock" 1 operation_not_allowed "$SECONDARY_DEST_ID" \
        "1 of the primary's [0-9]+ snapshots"

    # ── the next backup copies what was missing, and that clears it ──────
    mutate_source
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "catch-up run-set exited $BACKUP_RC: $BACKUP_OUT"
    expect_reclaim_ok "$step" "after the catch-up copy" --dest "$SECONDARY_DEST_ID" --dry-run

    # ── cleanup that reached the mirror and not the primary ──────────────
    # The next run copies the snapshots back; its own cleanup, mirror first
    # and then primary, leaves the two equal. (Not after a purge: see below.)
    stash_repos
    restic_secondary_at "$SECONDARY_REPO" forget --keep-last 2 --prune >/dev/null
    expect_reclaim_refused "$step" "interrupted cleanup" 1 operation_not_allowed "$SECONDARY_DEST_ID" \
        "cleanup may have finished on the mirror but not on the primary"
    restic_secondary_at "$SECONDARY_REPO" copy --from-repo "$PRIMARY_REPO" \
        --from-password-command "$(password_command_for "$PRIMARY_DEST_ID_LOWER")" >/dev/null
    restic_secondary_at "$SECONDARY_REPO" forget --keep-last 2 --prune >/dev/null
    restic_primary forget --keep-last 2 --prune >/dev/null
    expect_reclaim_ok "$step" "after a completed cleanup" --dest "$SECONDARY_DEST_ID" --dry-run
    restore_repos

    # ── purged primary: same `original`, different content ───────────────
    stash_repos
    restic_primary rewrite --forget --exclude a.txt >/dev/null
    expect_reclaim_refused "$step" "mirror holds the unpurged copies" 1 operation_not_allowed \
        "$SECONDARY_DEST_ID" "is behind its primary"
    # Purged on its own, the mirror has the same content under other
    # `original`s and counts as caught up.
    restic_secondary_at "$SECONDARY_REPO" rewrite --forget --exclude a.txt >/dev/null
    expect_reclaim_ok "$step" "both purged separately" --dest "$SECONDARY_DEST_ID" --dry-run
    # A plain copy, which is what versions before #238 ran, adds each of those
    # snapshots to the mirror a second time, and keep-last counts both. The
    # refusal is right, and must not promise that one more run clears it.
    restic_secondary_at "$SECONDARY_REPO" copy --from-repo "$PRIMARY_REPO" \
        --from-password-command "$(password_command_for "$PRIMARY_DEST_ID_LOWER")" >/dev/null
    restic_secondary_at "$SECONDARY_REPO" forget --keep-last 2 --prune >/dev/null
    restic_primary forget --keep-last 2 --prune >/dev/null
    expect_reclaim_refused "$step" "duplicates after a purge" 1 operation_not_allowed "$SECONDARY_DEST_ID" \
        "1 of the primary's 2 snapshots.*it can take several runs"
    restore_repos

    # ── purged separately, then backed up: no duplicates (#238) ──────────
    # The helper names only what the mirror lacks, so both repositories hold
    # the same snapshots once each and retention keeps the same ones.
    stash_repos
    local group_id copy_run id host
    restic_primary rewrite --forget --exclude a.txt >/dev/null
    restic_secondary_at "$SECONDARY_REPO" rewrite --forget --exclude a.txt >/dev/null
    host="$(restic_primary snapshots --json | jq -r '.[0].hostname')"
    cp "$DATA_DIR/config.json" "$WORK/config-before-host.json"
    for id in 1 2; do
        # The second time with RESTIC_HOST, which 0.20 refuses next to ids.
        [[ $id -eq 1 ]] || jq --arg h "$host" '.sets[0].destinations[].nonSecretEnv.RESTIC_HOST = $h' \
            "$WORK/config-before-host.json" > "$DATA_DIR/config.json"
        mutate_source
        run_backup
        [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set $id after a purge exited $BACKUP_RC: $BACKUP_OUT"
        [[ "$(secondary_snapshot_count_at "$SECONDARY_REPO")" -eq "$(primary_snapshot_count)" ]] \
            || fail "$step" "backup $id after a purge left $(secondary_snapshot_count_at "$SECONDARY_REPO") snapshots on the mirror and $(primary_snapshot_count) on the primary"
    done
    group_id="$(idx_select backup "" "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1 | jq -r .groupId)"
    copy_run="$(idx_select copy success "$SET_ID" "$SECONDARY_DEST_ID" "$group_id" | tail -n1 | jq -r .runId)"
    cp "$WORK/config-before-host.json" "$DATA_DIR/config.json"
    grep -q "are already on the mirror" "$DATA_DIR/runs/$copy_run/log.txt" \
        || fail "$step" "the copy after a purge did not name snapshots, so this proves nothing"
    restic_secondary_at "$SECONDARY_REPO" forget --keep-last 3 --prune >/dev/null
    restic_primary forget --keep-last 3 --prune >/dev/null
    expect_reclaim_ok "$step" "cleanup after a purge" --dest "$SECONDARY_DEST_ID" --dry-run
    restore_repos

    # ── a primary snapshot nobody can read ───────────────────────────────
    # Before 0.20, `restic snapshots --json` drops it and exits 0, so without
    # the cross-check this mirror, which lacks it, would pass. From 0.20 the
    # listing itself fails. Both must refuse, each with its own reason.
    stash_repos
    local ids_before damaged want_code want_message
    ids_before="$(restic_primary list snapshots --no-cache)"
    mutate_source
    restic_primary backup --no-cache "$SOURCE_DIR" >/dev/null
    damaged="$(restic_primary list snapshots --no-cache | grep -vxF "$ids_before")"
    [[ "$damaged" =~ ^[0-9a-f]{64}$ ]] || fail "$step" "could not identify the new primary snapshot: '$damaged'"
    chmod u+w "$PRIMARY_REPO/snapshots/$damaged"
    echo "damaged" > "$PRIMARY_REPO/snapshots/$damaged"
    if restic_primary snapshots --json --no-cache >/dev/null 2>&1; then
        want_code=internal_error want_message="could not read 1 of the repository's"
    else
        want_code=restic_failed want_message="failed to load snapshot"
    fi
    expect_reclaim_refused "$step" "unreadable primary snapshot" 1 "$want_code" "$PRIMARY_DEST_ID" \
        "$want_message"
    restore_repos

    # ── the primary is unplugged ─────────────────────────────────────────
    mv "$PRIMARY_REPO" "$PRIMARY_REPO.parked"
    expect_reclaim_refused "$step" "offline primary" 3 repository_offline "$PRIMARY_DEST_ID" "offline"
    mv "$PRIMARY_REPO.parked" "$PRIMARY_REPO"

    expect_reclaim_ok "$step" "back in sync" --dest "$SECONDARY_DEST_ID" --dry-run
    log "$step OK"
}

assert_retention() {
    # Manual retention apply is contained (Option A, issue #82): the
    # helper refuses `run-set --kind prune` outright. Retention itself is not
    # gone, so this step proves both halves — the refusal costs nothing, and
    # the scheduled path still applies the policy to the primary and to a
    # caught-up mirror. Dropping the second half would let containment turn
    # into "no retention at all" without any test noticing.
    local step="retention (contained manual apply; scheduled path still prunes)"
    log "$step"

    local prune_primary_before prune_secondary_before
    prune_primary_before="$(idx_count prune success "$SET_ID" "$PRIMARY_DEST_ID" "")"
    prune_secondary_before="$(idx_count prune success "$SET_ID" "$SECONDARY_DEST_ID" "")"
    # Any status, any destination: the contract is "no run record at all", so
    # filtering to success would let a regression that moved bookkeeping ahead
    # of the refusal write a failed or skipped record and still pass.
    local prune_any_before
    prune_any_before="$(idx_count prune "" "$SET_ID" "" "")"
    [[ "$prune_primary_before" -eq 0 ]] || fail "$step" "unexpected prune records before this step (retention was null throughout runs 1-4)"

    local pcount_before scount_before
    pcount_before="$(primary_snapshot_count)"
    scount_before="$(secondary_snapshot_count_at "$SECONDARY_REPO")"

    write_config '{"keepLast": 2, "keepHourly": null, "keepDaily": null, "keepWeekly": null, "keepMonthly": null, "keepYearly": null}'

    # ── half 1: manual apply refuses, and changes nothing ────────────────
    local out rc
    set +e
    out="$("$HELPER" run-set --set "$SET_ID" --kind prune 2>&1)"
    rc=$?
    set -e
    [[ $rc -ne 0 ]] || fail "$step" "run-set --kind prune succeeded; manual retention apply must be refused"
    grep -qi "unavailable in this build" <<<"$out" \
        || fail "$step" "prune refusal did not explain the posture: $out"

    local prune_any_refused
    prune_any_refused="$(idx_count prune "" "$SET_ID" "" "")"
    [[ "$prune_any_refused" -eq "$prune_any_before" ]] \
        || fail "$step" "the refusal manufactured a prune record (any status, any destination): before=$prune_any_before after=$prune_any_refused"
    [[ "$(primary_snapshot_count)" -eq "$pcount_before" ]] \
        || fail "$step" "the refusal removed primary snapshots"
    [[ "$(secondary_snapshot_count_at "$SECONDARY_REPO")" -eq "$scount_before" ]] \
        || fail "$step" "the refusal removed secondary snapshots"

    # ── half 1b: the read-only views of the same state (#80) ─────────────
    # `snapshots list` sees every primary snapshot; `retention preview`
    # plans keep-last 2 against them and removes nothing; a mirror's preview
    # says it is not evidence of a safe prune. Filter-free: snapshot counts
    # and the whole run index are unchanged afterwards.
    local index_before_preview
    index_before_preview="$(cat "$INDEX_FILE")"
    set +e
    out="$("$HELPER" snapshots list --set "$SET_ID" --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "snapshots list exited $rc: $out"
    echo "$out" | jq -e --argjson n "$pcount_before" \
        '.ok == true and .data.totalCount == $n and (.data.snapshots | length) == $n and .data.snapshots[0].paths == null' \
        >/dev/null || fail "$step" "snapshots list did not report the $pcount_before primary snapshots: $out"
    [[ "$out" != *"$SOURCE_DIR"* ]] || fail "$step" "snapshots list published the source path: $out"

    set +e
    out="$("$HELPER" retention preview --set "$SET_ID" --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "retention preview exited $rc: $out"
    echo "$out" | jq -e --argjson n "$pcount_before" \
        '.ok == true and .data.keepCount == 2 and .data.removeCount == ($n - 2) and .data.mirror == null' \
        >/dev/null || fail "$step" "retention preview did not plan keep-last 2 over $pcount_before snapshots: $out"

    set +e
    out="$("$HELPER" retention preview --set "$SET_ID" --dest "$SECONDARY_DEST_ID" --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "retention preview of the mirror exited $rc: $out"
    echo "$out" | jq -e '.ok == true and .data.destination.role == "secondary" and .data.mirror != null
        and (.data.warnings | map(test("not evidence")) | any)' \
        >/dev/null || fail "$step" "the mirror's preview did not carry its sync state and warning: $out"

    # `retention plan` (#82) judges both repositories at once: the mirror
    # first, the primary last, each with exactly its own snapshots. It must
    # issue no token, and `retention apply` must refuse one anyway.
    set +e
    out="$("$HELPER" retention plan --set "$SET_ID" --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "retention plan exited $rc: $out"
    echo "$out" | jq -e --argjson p "$pcount_before" --argjson s "$scount_before" \
        '.data | .excluded == [] and [.destinations[].destination.role] == ["secondary", "primary"]
            and [.destinations[].removeCount] == [$s - 2, $p - 2] and [.destinations[].keepCount] == [2, 2]
            and .removeCount == ($p + $s - 4) and .removeCount > 0
            and ([.destinations[].groups[] | (.keep + .remove)[].id | test("^[0-9a-f]{64}$")] | all)
            and .previewToken == null and .expiresAt == null' \
        >/dev/null || fail "$step" "retention plan is wrong for $pcount_before + $scount_before snapshots: $out"
    [[ "$out" != *"$SOURCE_DIR"* ]] || fail "$step" "retention plan published the source path: $out"

    set +e
    out="$(printf 'synthetic-token' | "$HELPER" retention apply --set "$SET_ID" --preview-token-stdin --json 2>/dev/null)"
    rc=$?
    set -e
    [[ $rc -eq 1 ]] || fail "$step" "retention apply exited $rc; it must refuse: $out"
    echo "$out" | jq -e '.error.code == "operation_not_allowed" and (.error.message | test("unavailable in this build"))' \
        >/dev/null || fail "$step" "retention apply did not refuse as contained: $out"

    [[ "$(primary_snapshot_count)" -eq "$pcount_before" ]] || fail "$step" "a preview removed primary snapshots"
    [[ "$(secondary_snapshot_count_at "$SECONDARY_REPO")" -eq "$scount_before" ]] \
        || fail "$step" "a preview removed secondary snapshots"
    [[ "$(cat "$INDEX_FILE")" == "$index_before_preview" ]] || fail "$step" "a preview wrote a run record"

    # ── half 2: the scheduled path still applies the same policy ─────────
    # Through `tick`, not `run-set --kind backup`: only `tick` runs the due
    # check and dispatches with trigger `.scheduled`. Driving `run-set` here
    # would exercise `runSet` under a *manual* trigger and prove nothing about
    # whether the scheduler still reaches retention at all.
    #
    # Wind the set's last backup back so it is due.
    local scheduled_before
    scheduled_before="$(idx_select backup success "$SET_ID" "" "" \
        | grep -cE '"trigger":[[:space:]]*"scheduled"' || true)"
    wind_schedule_back "$SET_ID" "$step"

    set +e
    out="$("$HELPER" tick 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "tick exited $rc: $out"
    jq -e '
        .version == 1
        and (.checksum | type == "string" and test("^[0-9a-f]{64}$"))
    ' "$DATA_DIR/state/schedule-state.json" >/dev/null \
        || fail "$step" "the scheduled mutation did not upgrade legacy schedule state to a checksummed v1 envelope"
    [[ "$(cat "$DATA_DIR/state/schedule-state.version-1")" == "1" ]] \
        || fail "$step" "the scheduled mutation did not durably recreate the version-1 migration marker"

    local scheduled_after
    # Whitespace-tolerant: `jq -c` emits `"trigger":"scheduled"` while the
    # no-jq `json.dumps` fallback emits `"trigger": "scheduled"`.
    scheduled_after="$(idx_select backup success "$SET_ID" "" "" \
        | grep -cE '"trigger":[[:space:]]*"scheduled"' || true)"
    # A delta, not a total: an earlier step already runs a `tick` against this
    # same set and discards the result, so a lifetime count >= 1 could be
    # satisfied by that one and assert nothing about *this* dispatch.
    [[ "$scheduled_after" -eq $((scheduled_before + 1)) ]] \
        || fail "$step" "this tick produced no new scheduled backup (before=$scheduled_before after=$scheduled_after) — the set was not due, or the scheduler no longer dispatches: $out"

    local pcount scount
    pcount="$(primary_snapshot_count)"
    scount="$(secondary_snapshot_count_at "$SECONDARY_REPO")"
    [[ "$pcount" -le 2 ]] || fail "$step" "expected primary snapshots <= 2 after retention, got $pcount"
    [[ "$scount" -le 2 ]] || fail "$step" "expected secondary snapshots <= 2 after retention, got $scount"

    local prune_primary_after prune_secondary_after
    prune_primary_after="$(idx_count prune success "$SET_ID" "$PRIMARY_DEST_ID" "")"
    prune_secondary_after="$(idx_count prune success "$SET_ID" "$SECONDARY_DEST_ID" "")"
    [[ "$prune_primary_after" -eq $((prune_primary_before + 1)) ]] \
        || fail "$step" "expected exactly one new successful prune record for the primary, before=$prune_primary_before after=$prune_primary_after"
    # The mirror's copy in this very run succeeded, which is the scheduled
    # path's own gate for pruning a secondary — a live proof, not the stored
    # timestamp the contained manual path relied on.
    [[ "$prune_secondary_after" -eq $((prune_secondary_before + 1)) ]] \
        || fail "$step" "expected the freshly-synced secondary to also be pruned, before=$prune_secondary_before after=$prune_secondary_after"

    log "$step OK (manual apply refused; scheduled path pruned primary=$pcount, secondary=$scount snapshots)"
}

# A repository whose purge rule has already been applied, whose watermark is
# then lost (state rebuilt, restored from an older copy, a fresh machine),
# must SELF-HEAL: the next scheduled run re-runs the rewrite, restic reports a
# real no-op, and the watermark is re-established. That self-heal is the whole
# reason a lost watermark is merely wasteful rather than dangerous.
#
# It only works if the no-op transcript parses. restic words the zero case as
# `no snapshots were modified` — never `modified 0 snapshots` (docs/restic-cli.md
# §rewrite) — so a parser matching only the counted form turns this successful
# rewrite into a permanent infrastructure failure that never heals. Unit
# fixtures pin the parser; this pins the path, against real restic, because the
# bug originally shipped green behind a scripted transcript restic never emits.
assert_purge_noop_self_heals() {
    local step="purge no-op self-heal (already applied, watermark lost)"
    log "$step"

    mkdir -p "$SOURCE_DIR/purgeable"
    echo "payload that must leave history" > "$SOURCE_DIR/purgeable/drop-me.txt"
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "seed run-set exited $BACKUP_RC: $BACKUP_OUT"

    # purgeExcludes is a v3 key; assert_migration has already upgraded config.
    # RESTIC_HOST: 0.20 refuses it next to the ids a purge names (#240), so
    # the preview, the apply and the scheduled purge below all run with it set.
    local patch_out purge_host
    purge_host="$(restic_primary snapshots --json | jq -r '.[-1].hostname')"
    [[ -n "$purge_host" ]] || fail "$step" "the seed snapshot has no hostname"
    if ! patch_out="$(python3 - "$DATA_DIR/config.json" "$SET_ID" "$purge_host" 2>&1 <<'PATCH'
import json, sys
path, set_id, host = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as handle:
    config = json.load(handle)
for entry in config.get("sets", []):
    if entry.get("id") == set_id:
        entry["purgeExcludes"] = ["*/purgeable/*"]
        for destination in entry["destinations"]:
            destination.setdefault("nonSecretEnv", {})["RESTIC_HOST"] = host
        break
else:
    sys.exit(f"set {set_id} not found in config")
with open(path, "w") as handle:
    json.dump(config, handle)
PATCH
    )"; then
        fail "$step" "could not add purgeExcludes: ${patch_out:-python3 failed with no output}"
    fi

    # --- apply the rule for real ------------------------------------------
    local preview token changed rc
    set +e
    preview="$("$HELPER" purge preview --set "$SET_ID" --dest "$PRIMARY_DEST_ID" --json 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "purge preview exited $rc: $preview"
    changed="$(printf '%s' "$preview" | jq -r '[.data[].changed[]] | length')"
    [[ "$changed" -ge 1 ]] || fail "$step" "preview changed nothing; purgeExcludes did not match: $preview"
    token="$(printf '%s' "$preview" | jq -r '[.data[].previewToken] | map(select(. != null)) | first // ""')"
    [[ -n "$token" ]] || fail "$step" "preview minted no token: $preview"

    local apply_out
    set +e
    apply_out="$(printf '%s' "$token" | "$HELPER" purge apply --set "$SET_ID" --preview-token-stdin --json 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "purge apply exited $rc: $apply_out"

    local watermark
    watermark="$(jq -r --arg s "$SET_ID" '.sets[$s].appliedPurgeExcludes | tostring' "$DATA_DIR/state/schedule-state.json")"
    case "$watermark" in
        *purgeable*) : ;;
        *) fail "$step" "apply did not record a purge watermark: $watermark" ;;
    esac

    # A second apply is refused before touching the repository: the preview it
    # was minted from no longer matches the plan. Pin that, so the self-heal
    # below is unambiguously the *scheduled* path and not a stray apply.
    local reapply
    set +e
    reapply="$(printf '%s' "$token" | "$HELPER" purge apply --set "$SET_ID" --preview-token-stdin --json 2>&1)"
    rc=$?
    set -e
    [[ $rc -ne 0 ]] || fail "$step" "re-applying a spent preview token must be refused: $reapply"

    # --- lose the watermark, then let the scheduled path heal it -----------
    local clear_out
    if ! clear_out="$(python3 - "$DATA_DIR/state/schedule-state.json" "$SET_ID" 2>&1 <<'CLEAR'
import json, sys
path, set_id = sys.argv[1], sys.argv[2]
with open(path) as handle:
    state = json.load(handle)
entry = state.get("sets", {}).get(set_id)
if entry is None:
    sys.exit(f"no schedule-state entry for {set_id}")
if not entry.get("appliedPurgeExcludes"):
    sys.exit("expected a recorded watermark to clear")
entry["appliedPurgeExcludes"] = {}
with open(path, "w") as handle:
    json.dump(state, handle)
CLEAR
    )"; then
        fail "$step" "could not clear the watermark: ${clear_out:-python3 failed with no output}"
    fi
    # Drops version/checksum and the migration marker, and makes the set due.
    wind_schedule_back "$SET_ID" "$step"

    local tick_out
    set +e
    tick_out="$("$HELPER" tick 2>&1)"
    rc=$?
    set -e
    case "$tick_out" in
        *"could not read the purge output generation"*)
            fail "$step" "the no-op rewrite transcript was treated as unreadable: $tick_out" ;;
        *) : ;;
    esac
    [[ $rc -eq 0 ]] || fail "$step" "scheduled tick exited $rc — a no-op rewrite must self-heal: $tick_out"

    local purge_line healed
    purge_line="$(idx_select purge success "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    [[ -n "$purge_line" ]] || fail "$step" "no successful purge record after the healing tick: $tick_out"
    healed="$(jq -r --arg s "$SET_ID" '.sets[$s].appliedPurgeExcludes | tostring' "$DATA_DIR/state/schedule-state.json")"
    case "$healed" in
        *purgeable*) : ;;
        *) fail "$step" "the watermark was not re-established by the healing tick: $healed" ;;
    esac

    # --- a mirror whose snapshots RESTIC_HOST hides (#242) -----------------
    # restic lists none, which is not an empty repository: the new rule must
    # stay due there, and be applied once the snapshots are visible again.
    # Meanwhile the primary's rewritten snapshots must not land next to the
    # unpurged originals: retention would count both.
    local seen rules mirror_before mirror_ids distinct left
    mkdir -p "$SOURCE_DIR/hidden-rule"
    echo "more payload that must leave history" > "$SOURCE_DIR/hidden-rule/drop-me.txt"
    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "second seed run-set exited $BACKUP_RC: $BACKUP_OUT"
    mirror_before="$(restic_secondary_at "$SECONDARY_REPO" list snapshots | sort)"
    cp "$DATA_DIR/config.json" "$WORK/config-visible.json"
    rules='["*/purgeable/*", "*/hidden-rule/*"]'
    for seen in hidden visible; do
        jq --argjson rules "$rules" --arg primary "$PRIMARY_DEST_ID" --arg seen "$seen" \
            '.sets[0].purgeExcludes = $rules
             | if $seen == "hidden" then
                 (.sets[0].destinations[] | select((.id | ascii_downcase) != ($primary | ascii_downcase))
                     | .nonSecretEnv.RESTIC_HOST) = "nobody"
               else . end' \
            "$WORK/config-visible.json" > "$DATA_DIR/config.json" || fail "$step" "could not write the $seen config"
        mutate_source
        run_backup
        healed="$(jq -r --arg s "$SET_ID" --arg d "$SECONDARY_DEST_ID" \
            '.sets[$s].appliedPurgeExcludes | to_entries | map(select((.key | tostring | ascii_downcase) == ($d | ascii_downcase))) | tostring' \
            "$DATA_DIR/state/schedule-state.json")"
        mirror_ids="$(restic_secondary_at "$SECONDARY_REPO" list snapshots | sort)"
        if [[ "$seen" == hidden ]]; then
            [[ $BACKUP_RC -eq 1 ]] || fail "$step" "a mirror that may take nothing must fail its copy, got $BACKUP_RC: $BACKUP_OUT"
            [[ "$healed" != *hidden-rule* ]] || fail "$step" "a purge the mirror never had was recorded as applied: $healed"
            [[ "$mirror_ids" == "$mirror_before" ]] || fail "$step" "the copy ignored the mirror's RESTIC_HOST"
        else
            [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set with the mirror's snapshots visible exited $BACKUP_RC: $BACKUP_OUT"
            [[ "$healed" == *hidden-rule* ]] || fail "$step" "the purge was not applied once the snapshots were visible: $healed"
        fi
    done
    distinct="$(restic_secondary_at "$SECONDARY_REPO" snapshots --json | jq '[.[] | .time + .tree] | unique | length')"
    [[ "$(printf '%s\n' "$mirror_ids" | wc -l)" -eq "$distinct" ]] \
        || fail "$step" "the mirror holds duplicates: $distinct different snapshots in $mirror_ids"
    left="$(restic_secondary_at "$SECONDARY_REPO" find --json drop-me.txt)"
    [[ "$left" != *drop-me.txt* ]] || fail "$step" "a purged file is still in the mirror's history: $left"

    jq 'del(.sets[].destinations[].nonSecretEnv.RESTIC_HOST)' "$DATA_DIR/config.json" > "$WORK/config-no-host.json" \
        || fail "$step" "could not remove RESTIC_HOST from the config"
    cp "$WORK/config-no-host.json" "$DATA_DIR/config.json"

    log "$step OK (applied $changed, watermark lost and self-healed via a no-op rewrite)"
}

# The global exclusion catalogue, against **real restic** and a source tree
# shaped like a home directory (`docs/data-model.md` §global-excludes.json).
#
# Unit tests can pin the catalogue's shape and the argv it produces; only
# real restic can answer "does it interpret these patterns the way we think"
# — and the answers are not obvious. An unanchored pattern matches
# components *above* the source (`--exclude tmp` under `/tmp/...` empties
# the snapshot), `*` works inside a component while `**` spans them, and
# `--iexclude` is what makes `Library/Caches` also catch `library/caches`.
#
# So this asserts both directions on one backup: every decoy that must
# survive does, and every file the catalogue promises to skip is absent.
# The keep list is the load-bearing half — a catalogue that quietly ate
# `.git`, `Cargo.lock` or a user's own `.sqlite` would pass every
# success-only check.
assert_global_excludes() {
    local step="global excludes (real restic, realistic tree)"
    log "$step"

    local tree="$SOURCE_DIR/exclusion-probe"
    rm -rf "$tree"

    # Must survive. Each one is a real near-miss for some pattern in the
    # catalogue: `Cargo.lock` for a `*.lock` rule we deliberately do not
    # have, `model.obj` for a bare `obj`, `target-audience` for a bare
    # `target`, `settings.json` for `.vscode/extensions`, the Photos
    # `originals`/`database` for the derivatives rule, and `.vmx` for the
    # disk-image rule.
    local keep=(
        "proj/.git/config"
        "proj/Cargo.lock"
        "proj/yarn.lock"
        "proj/src/main.rs"
        "proj/obj/model.obj"
        "proj/bin/run.sh"
        "work/target-audience/plan.md"
        "Documents/my-records.sqlite"
        "Documents/tmp/draft.txt"
        ".vscode/settings.json"
        "Library/Keychains/login.keychain-db"
        "Library/Safari/Bookmarks.plist"
        "Pictures/My Library.photoslibrary/originals/0/IMG_1.heic"
        "Pictures/My Library.photoslibrary/database/Photos.sqlite"
        "VMs/ubuntu.vmx"
        # `container-engines` is off by default: these roots hold named
        # volumes and writable container state, not just registry images,
        # so a database living in a volume would have no other copy.
        ".docker/desktop/settings.json"
        # `game-and-media-libraries` is off by default for the same reason:
        # a hand-installed mod beside the executable, and a poster uploaded
        # through Plex, come back from no re-download or re-scan. The caches
        # beside them are still skipped, below.
        "Games/Steam/steamapps/common/Skyrim/Data/mod.esp"
        "Plex Media Server/Metadata/Movies/a/poster.jpg"
    )
    # Must be skipped. `notes.TMP` is the case variant only `--iexclude`
    # catches; `Render Files` is the `**` case.
    local skip=(
        "Documents/notes.TMP"
        "proj/node_modules/left-pad/index.js"
        "proj/target/debug/app"
        "proj/obj/Release/app.dll"
        "proj/__pycache__/mod.pyc"
        ".cargo/registry/cache/x.crate"
        ".Trash/deleted.txt"
        "Documents/draft.tmp"
        "Library/Application Support/Slack/GPUCache/x"
        "Pictures/My Library.photoslibrary/resources/derivatives/1/x.jpg"
        "Movies/Proj.imovielibrary/Event1/Render Files/clip.mov"
        ".vscode/extensions/ms-python/x.js"
        "Documents/report.docx.icloud"
        # `game-and-media-caches` stays on: staging for a download and a
        # transcoder cache, neither of which is anyone's only copy.
        "Games/Steam/steamapps/downloading/12345/chunk.bin"
        "Plex Media Server/Cache/Transcode/x.ts"
    )

    # The catalogue is platform-scoped (`docs/data-model.md` §Platform
    # scoping), so the same decoy belongs on opposite lists per host: a
    # Linux box must NOT apply `Library/Caches`, and a Mac must not apply
    # the XDG `.cache`. Asserting both directions on whichever host runs is
    # what makes this a real check rather than one that passes vacuously.
    if [[ "$OS_NAME" == "Darwin" ]]; then
        skip+=("Library/Caches/Google/Chrome/x.bin")
        keep+=(".cache/generic/keep-me.bin")
    else
        keep+=("Library/Caches/Google/Chrome/x.bin")
        skip+=(".cache/generic/drop-me.bin")
    fi

    local rel
    for rel in "${keep[@]}" "${skip[@]}"; do
        mkdir -p "$tree/$(dirname "$rel")"
        printf 'probe\n' > "$tree/$rel"
    done

    run_backup
    [[ $BACKUP_RC -eq 0 ]] || fail "$step" "run-set exited $BACKUP_RC: $BACKUP_OUT"

    local listing
    listing="$(restic_primary ls latest 2>/dev/null)" \
        || fail "$step" "could not list the snapshot just written"

    local missing=() leaked=()
    for rel in "${keep[@]}"; do
        grep -qxF "$tree/$rel" <<< "$listing" || missing+=("$rel")
    done
    for rel in "${skip[@]}"; do
        grep -qxF "$tree/$rel" <<< "$listing" && leaked+=("$rel")
    done

    # The backup log must also say what it applied, so a surprised user can
    # answer "why is this file missing?" without reading this script.
    local logged
    logged="$(grep -rl "global excludes:" "$DATA_DIR/runs" 2>/dev/null | head -1)"
    [[ -n "$logged" ]] || fail "$step" "no run log recorded which global excludes applied"

    [[ ${#missing[@]} -eq 0 ]] \
        || fail "$step" "the catalogue excluded files it must keep: ${missing[*]}"
    [[ ${#leaked[@]} -eq 0 ]] \
        || fail "$step" "the catalogue failed to exclude: ${leaked[*]}"

    rm -rf "$tree"
    log "$step OK (${#keep[@]} kept, ${#skip[@]} skipped on $OS_NAME, as the catalogue promises)"
}

assert_tick_noop() {
    local step="tick (nothing due)"
    log "$step"

    local before after
    before="$(idx_count backup "" "$SET_ID" "" "")"

    local out rc
    set +e
    out="$("$HELPER" tick 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "tick exited $rc: $out"

    after="$(idx_count backup "" "$SET_ID" "" "")"
    [[ "$after" -eq "$before" ]] || fail "$step" "expected no new backup records (everyMinutes 5 not due), before=$before after=$after"

    log "$step OK (backup record count unchanged at $after)"
}

assert_abandoned_run_is_not_healthy() {
    local step="abandoned run (killed process leaves current-run behind)"
    log "$step"

    # A SIGKILL/OOM/power-cut skips the `defer` that deletes
    # state/current-run-<setId>.json. That file is what "a run is in flight"
    # means to every reader, and `.running` outranks `.warning` — so one dead
    # run used to make this host report healthy forever, with `status`
    # exiting 0 and the menu bar staying blue.
    #
    # `updatedAt` is deliberately *now*: the point of deciding liveness from
    # the run's recorded pid rather than from a timestamp is that neither a
    # fresh-looking file from a dead process nor a very stale one from a live
    # `check --read-data` can fool it.
    mkdir -p "$DATA_DIR/state"
    local wreckage="$DATA_DIR/state/current-run-${SET_ID}.json"
    cat >"$wreckage" <<JSON
{
  "runId" : "20260101T000000Z-backup-deadbeef",
  "kind" : "backup",
  "phase" : "backing-up-primary",
  "percentDone" : 0.5,
  "bytesDone" : 1,
  "totalBytes" : 2,
  "filesDone" : 1,
  "totalFiles" : 2,
  "currentFiles" : [],
  "updatedAt" : "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON

    local out rc
    set +e
    out="$("$HELPER" status --json 2>&1)"
    rc=$?
    set -e

    [[ $rc -eq 1 ]] || fail "$step" "expected status --json to exit 1 with an abandoned run, got $rc: $out"
    local health is_running abandoned
    health="$(printf '%s' "$out" | jq -r '.data | .health')"
    is_running="$(printf '%s' "$out" | jq -r --arg id "$SET_ID" '.data | .sets[] | select(.id == $id) | .isRunning')"
    abandoned="$(printf '%s' "$out" | jq -r --arg id "$SET_ID" '.data | .sets[] | select(.id == $id) | .abandonedRun.runId')"
    [[ "$health" == "warning" ]] || fail "$step" "expected health=warning, got '$health'"
    [[ "$is_running" == "false" ]] || fail "$step" "expected isRunning=false, got '$is_running'"
    [[ "$abandoned" == "20260101T000000Z-backup-deadbeef" ]] \
        || fail "$step" "expected the abandoned run to be named, got '$abandoned'"

    rm -f "$wreckage"
    log "$step OK (warning, not running; the abandoned run is named)"
}

assert_tick_clears_wreckage_whose_metadata_is_already_terminal() {
    local step="tick clears abandoned progress whose run is already marked failed"
    log "$step"

    # The case `recoverInterrupted()` cannot see. It only returns runs *it*
    # transitioned from `running` to `failed`, so a current-run file whose
    # metadata is already terminal was returned by nothing and cleared by
    # nothing — leaving `status` to exit 1 until the set next runs, and
    # forever if the set is deleted from the config first.
    #
    # This is not a contrived state: it is what every host upgrading from the
    # previous release looks like. There, the first post-kill tick already
    # rewrote metadata to `failed` while nothing deleted the current-run file.
    local run_id="20260101T000000Z-backup-cafebabe"
    local run_dir="$DATA_DIR/runs/$run_id"
    mkdir -p "$run_dir" "$DATA_DIR/state"

    # pid 999999 is above the default pid_max on both platforms, so
    # `kill(pid, 0)` reports ESRCH — dead, without depending on what happens
    # to be running on the test host.
    cat >"$run_dir/metadata.json" <<JSON
{
  "runId" : "$run_id",
  "kind" : "backup",
  "setId" : "$SET_ID",
  "destId" : "$PRIMARY_DEST_ID",
  "groupId" : "$run_id",
  "status" : "failed",
  "trigger" : "scheduled",
  "start" : "2026-01-01T00:00:00Z",
  "end" : "2026-01-01T00:05:00Z",
  "pid" : 999999,
  "argvRedacted" : [],
  "errorSummary" : "interrupted"
}
JSON

    local wreckage="$DATA_DIR/state/current-run-${SET_ID}.json"
    cat >"$wreckage" <<JSON
{
  "runId" : "$run_id",
  "kind" : "backup",
  "phase" : "backing-up-primary",
  "percentDone" : 0.5,
  "bytesDone" : 1,
  "totalBytes" : 2,
  "filesDone" : 1,
  "totalFiles" : 2,
  "currentFiles" : [],
  "updatedAt" : "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON

    # Asserted on the abandoned-run field rather than on status's exit code,
    # deliberately. This environment has no installed timer, so `status`
    # exits 1 here for scheduler reasons whether or not any wreckage exists —
    # an exit-code assertion would have passed before the tick for the wrong
    # reason and been unreachable after it. The field isolates the one thing
    # this step is about.
    local out rc abandoned
    set +e
    out="$("$HELPER" status --json 2>&1)"
    set -e
    abandoned="$(printf '%s' "$out" | jq -r --arg id "$SET_ID" '.data | .sets[] | select(.id == $id) | .abandonedRun.runId')"
    [[ "$abandoned" == "$run_id" ]] \
        || fail "$step" "precondition: expected the abandoned run to be named before the tick, got '$abandoned'"

    set +e
    out="$("$HELPER" tick 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "tick exited $rc: $out"

    [[ ! -f "$wreckage" ]] || fail "$step" "tick left the abandoned progress file behind: $out"

    set +e
    out="$("$HELPER" status --json 2>&1)"
    set -e
    abandoned="$(printf '%s' "$out" | jq -r --arg id "$SET_ID" '.data | .sets[] | select(.id == $id) | .abandonedRun')"
    [[ "$abandoned" == "null" ]] \
        || fail "$step" "expected no abandoned run after the tick, got '$abandoned': $out"

    rm -rf "$run_dir"
    log "$step OK (cleared, and status stops reporting an abandoned run)"
}

assert_unreadable_run_index_fails_loudly() {
    local step="unreadable runs index (status must not report healthy)"
    log "$step"

    # `(try? runStore.recentRuns(…)) ?? []` turned an unreadable index into
    # "no runs recorded", which derives to idle, which exits 0 — `status`
    # reporting healthy precisely because it could not read the evidence.
    # A corrupt *line* is survivable and stays survivable (recentRuns skips
    # it with a warning); this is the file being unreadable outright.
    if [[ "$(id -u)" -eq 0 ]]; then
        log "$step SKIPPED (running as root: chmod 000 does not deny root, so this would pass for the wrong reason)"
        return
    fi

    local index="$DATA_DIR/runs/index.jsonl"
    [[ -f "$index" ]] || fail "$step" "expected an index to exist by now: $index"
    # `stat` is not portable here, and the usual `stat -f … || stat -c …`
    # idiom is actively wrong: on GNU coreutils `-f` means "file system
    # status", so it *succeeds* on Linux, prints a block of filesystem
    # information, and the `||` fallback never runs — which is exactly how
    # this line reached CI, passing on macOS and feeding `chmod` a paragraph
    # about ext4 on Linux. Branch on the platform explicitly instead.
    local saved_mode
    if [[ "$OS_NAME" == "Darwin" ]]; then
        saved_mode="$(stat -f '%Lp' "$index")"
    else
        saved_mode="$(stat -c '%a' "$index")"
    fi
    [[ "$saved_mode" =~ ^[0-7]{3,4}$ ]] || fail "$step" "could not read the index file's mode: '$saved_mode'"
    chmod 000 "$index"

    # stdout and stderr are captured separately: since issue #81 a failing
    # `--json` command puts an error envelope on stdout, and `status` may
    # also log a discovery `info:` line to stderr — merging the two would
    # feed `jq` something that is not JSON.
    local out err rc
    local err_file="$DATA_DIR/../unreadable-index-stderr"
    set +e
    out="$("$HELPER" status --json 2>"$err_file")"
    rc=$?
    set -e
    err="$(cat "$err_file")"
    rm -f "$err_file"
    chmod "$saved_mode" "$index"

    [[ $rc -ne 0 ]] || fail "$step" "status exited 0 with an unreadable run index: $out"

    # Read through `jq` rather than grepping the raw bytes: the encoder
    # escapes forward slashes, so the file path is spelled `\/var\/…` on the
    # wire and a literal substring match for it silently fails. A caller
    # decodes the JSON and sees the real path, which is what this asserts.
    local code message
    code="$(jq -r '.error.code' <<<"$out")" \
        || fail "$step" "status --json did not emit a parseable envelope. stdout: $out stderr: $err"
    message="$(jq -r '.error.message' <<<"$out")"

    [[ "$code" == "internal_error" ]] \
        || fail "$step" "expected internal_error for an unreadable index, got: $code"
    [[ "$message" == *"could not read the run history"* ]] \
        || fail "$step" "expected the message to name the run history, got: $message"
    [[ "$message" == *"$index"* ]] || fail "$step" "expected the message to name the file, got: $message"

    log "$step OK (exit $rc, code=$code, and it names the file)"
}

assert_lock_busy() {
    local step="lock-busy (run-set while the set lock is held)"
    log "$step"

    mkdir -p "$DATA_DIR/locks"
    local lock_file="$DATA_DIR/locks/set-${SET_ID}.lock"

    python3 - "$lock_file" <<'PY' &
import fcntl, sys, time
f = open(sys.argv[1], "a+")
fcntl.flock(f.fileno(), fcntl.LOCK_EX)
time.sleep(20)
PY
    LOCK_HOLDER_PID=$!

    # Give the background holder a moment to actually acquire the lock
    # before we race it.
    sleep 1

    local out rc
    set +e
    out="$("$HELPER" run-set --set "$SET_ID" --kind backup 2>&1)"
    rc=$?
    set -e

    kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
    LOCK_HOLDER_PID=""

    [[ $rc -eq 2 ]] || fail "$step" "expected exit 2 (busy), got $rc: $out"

    local skipped_line summary
    skipped_line="$(idx_select backup skipped "$SET_ID" "$PRIMARY_DEST_ID" "" | tail -n1)"
    [[ -n "$skipped_line" ]] || fail "$step" "expected a skipped backup index record"
    summary="$(field_of "$skipped_line" errorSummary)"
    [[ "$summary" == *"already running"* ]] || fail "$step" "unexpected skipped-record errorSummary: '$summary'"

    log "$step OK (exit 2, skipped record recorded)"
}

# =========================================================================
# M5 story (docs/tasks/T29 / issue #31 "Linux integration test"): import a
# config exported from macOS (checked-in fixture — scripts/fixtures/
# mac-exported-config.json), `secret set` via stdin, a real backup against a
# local repo, a second destination as a mirror (restic copy), `config
# validate` reporting the effective plan and correctly *excluding* a set
# disabled for this machine, and `status --json` reflecting the run.
#
# Runs on every platform this script runs on (not gated to Linux): the whole
# point of extending this script rather than adding a Linux sibling is that
# macOS and Linux cannot silently drift in what they cover. Always forces
# the FILE secret backend regardless of host, matching
# scripts/headless-cli-test.sh's convention — this scenario is specifically
# about the Linux-default secrets path and the cross-machine config story,
# neither of which involves the keychain.
#
# Entirely separate identifiers, repos and data directory from the
# runs-1-4 scenario above — nothing here can collide with or depend on it.
# =========================================================================

assert_fixture_flow() {
    local step="fixture (mac-exported config import)"
    log "$step"

    command -v jq >/dev/null 2>&1 || fail "$step" "jq is required for this scenario (status --json assertions)"
    [[ -f "$FIXTURE_FILE" ]] || fail "$step" "checked-in fixture missing: $FIXTURE_FILE"

    local fixture_root="$WORK/fixture"
    local fixture_data_dir="$fixture_root/data"
    local fixture_source="$fixture_root/source"
    local fixture_primary_repo="$fixture_root/repo-primary"
    local fixture_mirror_repo="$fixture_root/repo-mirror"
    mkdir -p "$fixture_data_dir" "$fixture_source"
    echo "fixture file one" > "$fixture_source/a.txt"
    echo "fixture file two" > "$fixture_source/b.txt"

    # Repoint the shared dump-on-failure globals (fail()/idx_select/
    # idx_count/json_field all read $DATA_DIR/$INDEX_FILE) at this
    # scenario's data directory. Safe because this is the LAST scenario
    # main() runs — nothing downstream still needs the runs-1-4 values.
    DATA_DIR="$fixture_data_dir"
    INDEX_FILE="$fixture_data_dir/runs/index.jsonl"

    local rendered="$fixture_root/imported-config.json"
    sed \
        -e "s#__SOURCE_DIR__#$fixture_source#g" \
        -e "s#__PRIMARY_REPO__#$fixture_primary_repo#g" \
        -e "s#__MIRROR_REPO__#$fixture_mirror_repo#g" \
        -e "s#__MACHINE_ID__#$FIXTURE_MACHINE_ID#g" \
        "$FIXTURE_FILE" > "$rendered"

    fx_helper() {
        RESTIC_STATION_DATA_DIR="$fixture_data_dir" \
            RESTIC_STATION_MACHINE_ID="$FIXTURE_MACHINE_ID" \
            RESTIC_STATION_SECRET_BACKEND=file \
            "$HELPER" "$@"
    }

    local out rc
    set +e
    out="$(fx_helper config import "$rendered" 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "config import exited $rc: $out"
    [[ -f "$fixture_data_dir/config.json" ]] || fail "$step" "config import did not install config.json"
    log "$step OK — imported a config authored (in shape) exactly as macOS's \`config export\` would produce it"

    # ── secret set via stdin (T23), for both real destinations ──────────
    step="fixture (secret set via stdin)"
    printf '%s' "$FIXTURE_PASSWORD" | fx_helper secret set --dest "$FIXTURE_PRIMARY_ID" >/dev/null \
        || fail "$step" "secret set (primary) failed"
    printf '%s' "$FIXTURE_PASSWORD" | fx_helper secret set --dest "$FIXTURE_MIRROR_ID" >/dev/null \
        || fail "$step" "secret set (mirror) failed"
    log "$step OK"

    # ── init both repos: primary directly via restic (proves the fixture's
    #    freshly-stored password authenticates it), mirror via the helper's
    #    own init-secondary ────────────────────────────────────────────────
    step="fixture (init primary + mirror)"
    local primary_id_lower mirror_id_lower pwcmd_primary pwcmd_mirror
    primary_id_lower="$(printf '%s' "$FIXTURE_PRIMARY_ID" | tr '[:upper:]' '[:lower:]')"
    mirror_id_lower="$(printf '%s' "$FIXTURE_MIRROR_ID" | tr '[:upper:]' '[:lower:]')"
    # Quoting rule: double-quote $HELPER only when it contains a character
    # outside [A-Za-z0-9/._+=:,@-] (restic runs RESTIC_PASSWORD_COMMAND
    # through a shell) — same rule scripts/secret-cli-test.sh step 7 applies.
    if [[ "$HELPER" =~ ^[A-Za-z0-9/._+=:,@-]+$ ]]; then
        pwcmd_primary="$HELPER print-password --dest $primary_id_lower"
        pwcmd_mirror="$HELPER print-password --dest $mirror_id_lower"
    else
        pwcmd_primary="\"$HELPER\" print-password --dest $primary_id_lower"
        pwcmd_mirror="\"$HELPER\" print-password --dest $mirror_id_lower"
    fi
    RESTIC_STATION_DATA_DIR="$fixture_data_dir" RESTIC_STATION_MACHINE_ID="$FIXTURE_MACHINE_ID" \
        RESTIC_STATION_SECRET_BACKEND=file RESTIC_PASSWORD_COMMAND="$pwcmd_primary" \
        restic -r "$fixture_primary_repo" init --json >/dev/null \
        || fail "$step" "restic init (primary) failed"

    set +e
    out="$(fx_helper init-secondary --set "$FIXTURE_SET_ID" --dest "$FIXTURE_MIRROR_ID" 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "init-secondary (mirror) exited $rc: $out"
    log "$step OK"

    # Both must forward RESTIC_STATION_DATA_DIR + RESTIC_STATION_SECRET_BACKEND,
    # not just RESTIC_PASSWORD_COMMAND: restic runs the password command as a
    # child of *itself*, inheriting restic's own environment, not this
    # script's ambient one (nothing here exports those two globally — see
    # fx_helper). Without them, print-password falls back to the default
    # data directory and the default (keychain, on macOS) backend — silently
    # the wrong store — which is exactly the bug this comment is pinned
    # against (caught by the red-check noted in the PR description).
    fixture_restic_primary() {
        RESTIC_STATION_DATA_DIR="$fixture_data_dir" RESTIC_STATION_SECRET_BACKEND=file \
            RESTIC_PASSWORD_COMMAND="$pwcmd_primary" restic -r "$fixture_primary_repo" "$@"
    }
    fixture_restic_mirror() {
        RESTIC_STATION_DATA_DIR="$fixture_data_dir" RESTIC_STATION_SECRET_BACKEND=file \
            RESTIC_PASSWORD_COMMAND="$pwcmd_mirror" restic -r "$fixture_mirror_repo" "$@"
    }

    # ── a real backup, plus the mirror destination via restic copy ───────
    step="fixture (real backup + mirror via restic copy)"
    set +e
    out="$(fx_helper run-set --set "$FIXTURE_SET_ID" --kind backup 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "run-set exited $rc: $out"

    local pcount mcount
    pcount="$(fixture_restic_primary snapshots --json | jlen)"
    mcount="$(fixture_restic_mirror snapshots --json | jlen)"
    [[ "$pcount" -eq 1 ]] || fail "$step" "expected 1 primary snapshot, got $pcount"
    [[ "$mcount" -eq 1 ]] || fail "$step" "expected 1 mirror snapshot (restic copy), got $mcount"

    local copy_line
    copy_line="$(idx_select copy success "$FIXTURE_SET_ID" "$FIXTURE_MIRROR_ID" "" | tail -n1)"
    [[ -n "$copy_line" ]] || fail "$step" "no successful copy index record for the mirror destination"
    log "$step OK (primary=$pcount, mirror=$mcount snapshot(s), restic copy record present)"

    # ── config validate: effective plan for this machine, correctly
    #    excluding the Mac-only set disabled here ─────────────────────────
    step="fixture (config validate excludes the set disabled for this machine)"
    set +e
    out="$(fx_helper config validate 2>&1)"
    rc=$?
    set -e
    [[ $rc -eq 0 ]] || fail "$step" "config validate exited $rc: $out"
    echo "$out" | grep "RUNS HERE" >/dev/null \
        || fail "$step" "did not report the \"Projects\" set as RUNS HERE: $out"
    echo "$out" | grep "does not run here" >/dev/null \
        || fail "$step" "did not report the Mac-only \"Mac Photos Library\" set as excluded: $out"
    echo "$out" | grep "disabled on this machine" >/dev/null \
        || fail "$step" "did not explain WHY the Mac-only set is excluded: $out"
    # Only one of the two sets is disabled here — "nothing will run" is the
    # ALL-disabled message (headless-cli-test.sh covers that case) and must
    # NOT appear for this config.
    if echo "$out" | grep "nothing will run on this machine" >/dev/null; then
        fail "$step" "wrongly reported nothing running, when the \"Projects\" set is enabled here: $out"
    fi
    log "$step OK"

    # ── status --json, piped through jq, reflects the run — and the
    #    exclusion (anti-silent-failure guarantee, asserted on real output) ──
    step="fixture (status --json reflects the run and the exclusion)"
    local status_json status_rc
    set +e
    status_json="$(fx_helper status --json)"
    status_rc=$?
    set -e
    # Nothing has installed a timer for this data directory, so on Linux
    # `status` correctly reports the scheduler as unhealthy and exits 1 —
    # that is issues #46/#48 working, not a failure of this scenario. On
    # macOS probes the LaunchAgent directly. Its state belongs to the host,
    # not this fixture: a developer may have the real app enabled while CI
    # will not. Assert the answer is internally consistent in either state.
    if [[ "$OS_NAME" == "Linux" ]]; then
        [[ $status_rc -eq 1 ]] || fail "$step" "expected exit 1 with no timer installed, got $status_rc"
        echo "$status_json" | jq -e '.data | .scheduler.healthy == false' >/dev/null \
            || fail "$step" "expected scheduler.healthy=false with no timer installed: $status_json"
        echo "$status_json" | jq -e '.data | .scheduler.problems | index("unitsMissing")' >/dev/null \
            || fail "$step" "expected scheduler.problems to name unitsMissing: $status_json"
    else
        echo "$status_json" | jq -e '.data | .scheduler.kind == "launchd-agent"' >/dev/null \
            || fail "$step" "expected a launchd-agent scheduler probe on macOS: $status_json"
        local scheduler_health
        scheduler_health="$(echo "$status_json" | jq -r '.data | .scheduler.healthy')"
        case "$scheduler_health" in
            true)
                [[ $status_rc -eq 0 ]] || fail "$step" "healthy LaunchAgent should exit 0, got $status_rc: $status_json"
                ;;
            false)
                [[ $status_rc -eq 1 ]] || fail "$step" "missing LaunchAgent should exit 1, got $status_rc: $status_json"
                echo "$status_json" | jq -e '.data | .scheduler.problems | index("agentNotLoaded")' >/dev/null \
                    || fail "$step" "missing LaunchAgent did not name agentNotLoaded: $status_json"
                ;;
            null)
                [[ $status_rc -eq 0 ]] || fail "$step" "unknown LaunchAgent state should not fail status: $status_json"
                echo "$status_json" | jq -e '.data | .scheduler.problems | index("launchctlProbeFailed")' >/dev/null \
                    || fail "$step" "unknown LaunchAgent state did not name launchctlProbeFailed: $status_json"
                ;;
            *) fail "$step" "unexpected LaunchAgent health '$scheduler_health': $status_json" ;;
        esac
    fi
    echo "$status_json" | jq -e '.data | .sets | length == 1' >/dev/null \
        || fail "$step" "expected exactly one set in status --json (the disabled-here set must not appear): $status_json"
    echo "$status_json" | jq -e '.data | .sets[0].name == "Projects"' >/dev/null \
        || fail "$step" "status --json did not report the \"Projects\" set: $status_json"
    echo "$status_json" | jq -e '.data | .sets[0].lastBackup.status == "success"' >/dev/null \
        || fail "$step" "status --json did not reflect the successful backup: $status_json"
    echo "$status_json" | jq -e '.data | .excludedHere | length == 1' >/dev/null \
        || fail "$step" "expected exactly one exclusion in status --json: $status_json"
    echo "$status_json" | jq -e '.data | .excludedHere[0].reason == "disabledForMachine"' >/dev/null \
        || fail "$step" "status --json's exclusion reason was not disabledForMachine: $status_json"
    echo "$status_json" | jq -e --arg id "$FIXTURE_DISABLED_SET_ID" '.data | .excludedHere[0].id == $id' >/dev/null \
        || fail "$step" "status --json's exclusion named the wrong set (expected $FIXTURE_DISABLED_SET_ID): $status_json"
    log "$step OK"

    log "fixture flow OK — mac-exported config imported, secret set via stdin, real backup + mirror " \
        "via restic copy, config validate and status --json both correctly excluded the set disabled " \
        "for this machine"
}

# =========================================================================
# Main
# =========================================================================

main() {
    preflight_restic
    preflight_jq
    log "Platform: $OS_NAME"
    setup_workspace
    build_helper
    # write_config BEFORE setup_secret_backend: the Linux path seeds through
    # `secret set --dest <id>`, which refuses an id that is not a configured
    # destination. macOS seeds with `security add-generic-password`, which has
    # no such check, so this ordering only ever mattered on Linux.
    write_config "null"
    setup_secret_backend
    init_primary
    init_secondary

    assert_run1
    assert_migration
    assert_run2
    assert_run3
    assert_run4
    assert_backup_dry_run
    assert_mirror_reclaim_evidence
    assert_retention
    assert_purge_noop_self_heals
    assert_global_excludes
    assert_tick_noop
    assert_abandoned_run_is_not_healthy
    assert_tick_clears_wreckage_whose_metadata_is_already_terminal
    assert_unreadable_run_index_fails_loudly
    assert_lock_busy

    assert_fixture_flow

    log "ALL ASSERTIONS PASSED (${SECONDS}s)"
}

main "$@"
