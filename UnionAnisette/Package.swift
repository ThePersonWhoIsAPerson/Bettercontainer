// swift-tools-version: 6.0
// Union's on-device anisette: AnisetteKit (AGPL-3.0, by Magesh K) wrapped in a
// small C-callable dynamic library that Union loads on demand.
import PackageDescription

let package = Package(
    name: "UnionAnisette",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "UnionAnisette", type: .dynamic, targets: ["UnionAnisette"])
    ],
    dependencies: [
        // A copy of AnisetteKit with one fix (see AnisetteKit/UNION-CHANGES.md).
        .package(path: "AnisetteKit")
    ],
    targets: [
        .target(name: "UnionAnisette", dependencies: ["AnisetteKit"], swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
