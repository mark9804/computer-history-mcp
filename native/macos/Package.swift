// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ComputerHistoryMacOS",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HistoryContract", targets: ["HistoryContract"]),
        .library(name: "CollectorCore", targets: ["CollectorCore"]),
        .library(name: "HostCore", targets: ["HostCore"]),
        .executable(name: "contract-check", targets: ["ContractCheck"]),
        .executable(name: "computer-history-collector", targets: ["ComputerHistoryCollector"]),
        .executable(name: "computer-history-key-store", targets: ["ComputerHistoryKeyStore"]),
        .executable(name: "ComputerHistoryHost", targets: ["ComputerHistoryHost"]),
    ],
    targets: [
        .target(name: "HistoryContract"),
        .executableTarget(
            name: "ContractCheck",
            dependencies: ["HistoryContract"]
        ),
        .target(name: "KeyStoreRequest"),
        .executableTarget(
            name: "ComputerHistoryKeyStore",
            dependencies: ["KeyStoreRequest"],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("LocalAuthentication"),
            ]
        ),
        .target(
            name: "CollectorCore",
            dependencies: ["HistoryContract"]
        ),
        .target(
            name: "CCollectorSupport",
            linkerSettings: [.linkedLibrary("bsm")]
        ),
        .target(
            name: "CollectorRuntime",
            dependencies: ["CollectorCore", "CCollectorSupport", "HistoryContract"],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
            ]
        ),
        .executableTarget(
            name: "ComputerHistoryCollector",
            dependencies: ["CollectorRuntime"]
        ),
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"
        ),
        .target(
            name: "HostCore",
            linkerSettings: [
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "ComputerHistoryHost",
            dependencies: ["HostCore", "Sparkle"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Security"),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(
            name: "HistoryContractTests",
            dependencies: ["HistoryContract"]
        ),
        .testTarget(
            name: "KeyStoreRequestTests",
            dependencies: ["KeyStoreRequest"]
        ),
        .testTarget(
            name: "CollectorCoreTests",
            dependencies: ["CollectorCore", "HistoryContract"]
        ),
        .testTarget(
            name: "CollectorRuntimeTests",
            dependencies: ["CollectorRuntime", "CollectorCore", "CCollectorSupport"]
        ),
        .testTarget(
            name: "HostCoreTests",
            dependencies: ["HostCore"]
        ),
    ]
)
