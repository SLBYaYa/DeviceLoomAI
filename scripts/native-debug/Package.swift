// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DeviceLoomDebug",
    platforms: [.iOS(.v15)],
    products: [.library(name: "DeviceLoomDebug", type: .dynamic, targets: ["DeviceLoomDebug"])],
    dependencies: [
        .package(url: "https://github.com/johnno1962/InjectionLite.git", revision: "6deabedc623793c611275bf7ff5be7a1e27b4979"),
    ],
    targets: [
        .target(name: "DeviceLoomDebug", dependencies: [
            "DeviceLoomBootstrap", .product(name: "InjectionLite", package: "injectionlite"),
        ]),
        .target(name: "DeviceLoomBootstrap"),
    ]
)
