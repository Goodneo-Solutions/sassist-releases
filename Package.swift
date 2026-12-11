// swift-tools-version: 5.9
import PackageDescription

// sAssist for iOS, release 0.1.0: live help in an app with the service provider's support staff - chat,
// files, voice and the app's screen, end to end encrypted. Written by sAssist's release workflow; do not edit by
// hand. Licensed under the Superroute SDK License (LICENSE). Documentation: https://open.superroute.ca/developer/sassist
let release = "https://github.com/Goodneo-Solutions/sassist-releases/releases/download/0.1.0"

let package = Package(
    name: "SAssist",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "SAssist", targets: ["SAssist"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Goodneo-Solutions/sapp-releases", from: "0.2.7"),
    ],
    targets: [
        .binaryTarget(
            name: "SAssistCore",
            url: "\(release)/SAssistCore.xcframework.zip",
            checksum: "b0d915a11554beba1bc95bea9d43c757e9c6d2d161d19becfbdeff2f6925f8ef"
        ),
        .target(
            name: "SAssist",
            dependencies: ["SAssistCore", .product(name: "SApp", package: "sapp-releases")],
            path: "Sources/SAssist"
        ),
    ]
)
