#!/bin/bash
# Run using Command Line Tools or full Xcode without launching an app, querying a radio or publishing a Bluetooth service.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
swiftc -swift-version 5 -D BRIDGE_STANDALONE_TEST Packages/BridgeCore/*.swift \
  Tests/BridgeCoreTests/*.swift -o "$temp/bridge-checks"
"$temp/bridge-checks"

# Emit testable modules to a private directory so this works on SwiftPM's different build layouts.
build_module() {
    local module="$1"
    swiftc -swift-version 5 -g -enable-testing -emit-module -emit-library -module-name "$module" \
      -I "$temp" -L "$temp" -emit-module-path "$temp/$module.swiftmodule" \
      -o "$temp/lib$module.dylib" Packages/"$module"/*.swift "${@:2}"
}
build_module BridgeShared
swiftc -parse-as-library -swift-version 5 -I "$temp" -L "$temp" -lBridgeShared \
  App/TerminalLauncher.swift Tests/TerminalLauncherChecks.swift -o "$temp/terminal-launcher-checks"
"$temp/terminal-launcher-checks"
python3 Tests/TerminalTCPChecks.py "$temp/terminal-launcher-checks"
swiftc -parse-as-library -swift-version 5 -I "$temp" -L "$temp" -lBridgeShared \
  App/ConnectionManager/*.swift Tests/UpdateRecoveryChecks.swift -o "$temp/update-recovery-checks"
"$temp/update-recovery-checks"
swiftc -parse-as-library -swift-version 5 -I "$temp" -L "$temp" -lBridgeShared \
  App/DeviceManager/DiscoveryInventory.swift Tests/DiscoveryInventoryChecks.swift -o "$temp/inventory-checks"
"$temp/inventory-checks"
build_module ConfigurationCore -lBridgeShared
swiftc -parse-as-library -swift-version 5 -I "$temp" -L "$temp" -lBridgeShared -lConfigurationCore \
  App/ConnectionManager/*.swift App/DeviceManager/DeviceEditor.swift App/DeviceManager/DiscoveryInventory.swift \
  Tests/DeviceEditorChecks.swift -o "$temp/editor-checks"
"$temp/editor-checks"
build_module DiagnosticsCore -lBridgeShared
build_module BridgeCore
build_module BluetoothCore
swiftc -parse-as-library -swift-version 5 -D SDP_STANDALONE -I "$temp" -L "$temp" -lBluetoothCore \
  Tests/BluetoothCoreTests/*.swift -o "$temp/sdp-checks"
"$temp/sdp-checks"
build_module SessionCore -lBridgeShared -lConfigurationCore -lDiagnosticsCore -lBridgeCore -lBluetoothCore
swiftc -parse-as-library -swift-version 5 -D SESSION_STANDALONE -I "$temp" -L "$temp" \
  -lBridgeShared -lConfigurationCore -lDiagnosticsCore -lBridgeCore -lBluetoothCore -lSessionCore \
  Tests/SessionCoreTests/*.swift -o "$temp/session-checks"
"$temp/session-checks"

./Tests/run-updates.sh
