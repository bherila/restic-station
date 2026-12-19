#!/bin/sh
# Use a Spotlight-excluded parent. Never attach exclusion metadata to the
# bundle itself: copying it to Applications should make it discoverable.
set -eu
cd "$(dirname "$0")/.."
./scripts/bootstrap.sh
exec xcodebuild -scheme "Restic Station" -derivedDataPath build.noindex "$@"
