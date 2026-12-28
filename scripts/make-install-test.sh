#!/bin/bash
# Exercise the public install command in isolation, including a second
# invocation when a different app or symlink already occupies the path.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export INSTALL_DIR="$root/Folder with spaces"
if [[ $(uname -s) == Darwin ]]; then
    target="$INSTALL_DIR/Restic Station.app"
    helper="$target/Contents/MacOS/restic-station-helper"
else
    target="$INSTALL_DIR/restic-station-helper"
    helper="$target"
fi
make install DRY_RUN=1
test ! -e "$INSTALL_DIR"
make install
"$helper" version
mv "$target" "$root/original"
mkdir "$target"
touch "$target/keep"
refuse() {
    if scripts/install-local.sh; then
        echo "Unexpectedly accepted an occupied destination" >&2
        exit 1
    fi
}
refuse
test -f "$target/keep"
test ! -e "$target/Contents"
rm "$target/keep"
rmdir "$target"
ln -s "$root/missing" "$target"
refuse
test -L "$target"
test ! -e "$root/missing"
