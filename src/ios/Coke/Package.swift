// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CokeCore",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "CokeCore", targets: ["CokeCore"]),
        .executable(name: "CokeCoreChecks", targets: ["CokeCoreChecks"])
    ],
    targets: [
        .target(
            name: "CokeCore",
            path: "Core",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "CokeCoreChecks",
            dependencies: ["CokeCore"],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v5]
)
