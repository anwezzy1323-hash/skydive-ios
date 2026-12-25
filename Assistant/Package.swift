// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Assistant",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "AssistantCore", targets: ["AssistantCore"])],
    targets: [
        .target(name: "AssistantCore"),
        .testTarget(name: "AssistantCoreTests", dependencies: ["AssistantCore"])
    ]
)
#if os(macOS)
package.products.append(.executable(name: "SkydiveCompanion", targets: ["SkydiveCompanion"]))
package.targets.append(.executableTarget(name: "SkydiveCompanion", dependencies: ["AssistantCore"]))
#endif
