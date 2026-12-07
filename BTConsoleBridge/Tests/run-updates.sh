#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
swiftc -swift-version 5 -enable-testing -emit-module -emit-library -module-name InstallerCore \
  -emit-module-path "$temp/InstallerCore.swiftmodule" -o "$temp/libInstallerCore.dylib" Packages/InstallerCore/*.swift
swiftc -parse-as-library -swift-version 5 -I "$temp" -L "$temp" -lInstallerCore \
  App/Updates/GitHubUpdates.swift App/Updates/UpdateArchive.swift Tests/ReleaseUpdateChecks.swift -o "$temp/update-checks"
"$temp/update-checks" "$@"
