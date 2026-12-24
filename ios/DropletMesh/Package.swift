// swift-tools-version:5.9
// DropletMesh: lets an iPhone app join Droplet's mesh as a full peer (docs/mesh.md).
import PackageDescription

let package = Package(
    name: "DropletMesh",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "DropletMesh", targets: ["DropletMesh"]),
    ],
    targets: [
        .target(name: "DropletMesh", path: "Sources/DropletMesh"),
        .testTarget(name: "DropletMeshTests", dependencies: ["DropletMesh"], path: "Tests/DropletMeshTests"),
    ]
)
