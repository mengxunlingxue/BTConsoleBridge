#!/bin/bash
# Optionally use two real, already-built app bundles as read-only inputs.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 5 -D INSTALLER_STANDALONE "$root"/Packages/InstallerCore/*.swift \
    "$root"/Tests/InstallerCoreTests/*.swift -o "$scratch/installer-checks"
"$scratch/installer-checks" "$@"
