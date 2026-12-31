// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Cutboard",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0")
    ],
    targets: [
        .target(
            name: "CTinyASR",
            path: "Sources/CTinyASR",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Cutboard",
            dependencies: [
                "CTinyASR",
                .product(name: "WhisperKit", package: "WhisperKit")
            ],
            path: "Sources/Cutboard",
            linkerSettings: [
                .unsafeFlags([
                    "-LVendor/TinyASR",
                    "-ltinyasr",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "Vendor/TinyASR",
                    "-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../../Vendor/TinyASR",
                ])
            ]
        ),
        .testTarget(
            name: "CutboardTests",
            dependencies: ["Cutboard"],
            path: "Tests/CutboardTests"
        )
    ]
)
