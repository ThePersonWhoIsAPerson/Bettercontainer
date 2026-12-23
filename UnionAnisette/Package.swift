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
        .package(url: "https://github.com/mahee96/AnisetteKit.git", revision: "db8b41022697b6c19be8a5f01a1ce834145a2a26")
    ],
    targets: [
        .target(name: "UnionAnisette", dependencies: ["AnisetteKit"], swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
