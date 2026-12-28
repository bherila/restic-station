#!/bin/bash
# First install only. Replacing a signed app with an ad hoc build can break
# the Full Disk Access grant of a scheduled helper.
set -euo pipefail
cd "$(dirname "$0")/.."
case "$(uname -s)" in
    Darwin)
        dir=${INSTALL_DIR:-/Applications}
        name='Restic Station.app'
        source_path="build.noindex/Build/Products/Release/$name"
        ;;
    Linux)
        dir=${INSTALL_DIR:-"$HOME/.local/bin"}
        name=restic-station-helper
        source_path=".build/release/$name"
        ;;
    *) echo "Expected macOS or Linux" >&2; exit 1 ;;
esac
[[ "$dir" = /* ]] || { echo "INSTALL_DIR must be an absolute path" >&2; exit 1; }
target="$dir/$name"
if [[ -n "${DRY_RUN:-}" ]]; then
    echo "Preview only. Install $source_path at $target if absent."
    exit 0
fi
if [[ -e "$target" || -L "$target" ]]; then
    echo "Already present at $target. Leaving it untouched. See README.md for updates." >&2
    exit 1
fi
mkdir -p "$dir"
stage=$(mktemp -d "$dir/.restic-station.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
# Publish only a complete copy. A competing installer or a dangling symlink
# at the final path must never cause a merge or overwrite.
if [[ "$name" == *.app ]]; then
    ditto "$source_path" "$stage/$name"
    test -x "$stage/$name/Contents/MacOS/restic-station-helper"
    codesign --verify --deep --strict "$stage/$name"
    swift - "$stage/$name" "$target" <<'SWIFT'
import Darwin
if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_EXCL)) != 0 {
    perror("Could not install Restic Station")
    exit(1)
}
SWIFT
else
    install -m 755 "$source_path" "$stage/$name"
    ln -T "$stage/$name" "$target"
fi
echo "Installed $target"
