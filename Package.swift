// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacCharge",
    platforms: [.macOS(.v13)],
    dependencies: [
        // Große Ganzzahlen für die SRP-Kopplung (HomeKit). MIT-Lizenz.
        .package(url: "https://github.com/attaswift/BigInt.git", from: "5.3.0"),
    ],
    targets: [
        .executableTarget(
            name: "MacCharge",
            dependencies: [.product(name: "BigInt", package: "BigInt")],
            path: "Sources/MacCharge",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement"),
            ]
        )
    ]
)
