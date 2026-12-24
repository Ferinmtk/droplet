// swift-tools-version:5.9
// droplet's protocol, without WebRTC or UI: identity, pairing, messages, files, the store.
// docs/iphone.md is the protocol; site/app/proto.js and crypto.js are what this ports.
import PackageDescription

let package = Package(
    name: "DropletKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "DropletKit", targets: ["DropletKit"])],
    targets: [
        .target(name: "DropletKit"),
        .testTarget(name: "DropletKitTests", dependencies: ["DropletKit"], resources: [.copy("vectors.json")]),
    ]
)
