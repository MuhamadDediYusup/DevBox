// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DevBox",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "DevBoxCore"),
        .executableTarget(
            name: "devboxctl",
            dependencies: ["DevBoxCore"]
        ),
        .executableTarget(
            name: "DevBoxApp",
            dependencies: ["DevBoxCore"],
            resources: [
                .copy("Resources/logo.svg"),
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/mysql.svg"),
                .copy("Resources/postgresql.svg"),
                .copy("Resources/redis.svg"),
                .copy("Resources/nginx.svg"),
            ],
            linkerSettings: []
        ),
        // Privileged supervisor for nginx + dnsmasq (binds :80/:443/:53).
        .executableTarget(
            name: "devboxd",
            dependencies: ["DevBoxCore"]
        ),
        // CLT-only machines have no XCTest, so tests are a plain executable:
        //   swift run DevBoxTests
        .executableTarget(
            name: "DevBoxTests",
            dependencies: ["DevBoxCore"]
        ),
    ]
)
