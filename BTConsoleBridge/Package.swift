// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BTConsoleBridge",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BTConsoleBridge", targets: ["BTConsoleBridge"]),
        .executable(name: "BTConsoleAgent", targets: ["BTConsoleAgent"])
    ],
    targets: [
        .target(name: "BridgeShared", path: "Packages/BridgeShared"),
        .target(name: "ConfigurationCore", dependencies: ["BridgeShared"], path: "Packages/ConfigurationCore"),
        .target(name: "DiagnosticsCore", dependencies: ["BridgeShared"], path: "Packages/DiagnosticsCore"),
        .target(name: "BluetoothCore", path: "Packages/BluetoothCore", linkerSettings: [.linkedFramework("IOBluetooth")]),
        .testTarget(name: "BluetoothCoreTests", dependencies: ["BluetoothCore"], path: "Tests/BluetoothCoreTests"),
        .target(name: "BridgeCore", path: "Packages/BridgeCore", linkerSettings: [.linkedFramework("Network")]),
        .target(name: "SessionCore", dependencies: ["BridgeShared", "ConfigurationCore", "DiagnosticsCore", "BluetoothCore", "BridgeCore"], path: "Packages/SessionCore"),
        .target(name: "InstallerCore", path: "Packages/InstallerCore"),
        .testTarget(name: "InstallerCoreTests", dependencies: ["InstallerCore"], path: "Tests/InstallerCoreTests"),
        .executableTarget(name: "BTConsoleBridge", dependencies: ["BridgeShared", "InstallerCore"], path: "App"),
        .executableTarget(name: "BTConsoleAgent", dependencies: ["SessionCore", "BridgeShared"], path: "Agent"),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore"], path: "Tests/BridgeCoreTests"),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "BridgeShared", "ConfigurationCore", "DiagnosticsCore", "BridgeCore", "BluetoothCore"], path: "Tests/SessionCoreTests")
    ],
    swiftLanguageVersions: [.v5]
)
