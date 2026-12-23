// swift-tools-version: 6.0
// Union's on-device anisette: Apple's Mac CoreADI under Unicorn, as a small
// C-callable dynamic library that Union loads on demand.
import PackageDescription

let package = Package(
    name: "UnionAnisette",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "UnionAnisette", type: .dynamic, targets: ["UnionAnisette"])
    ],
    targets: [
        // Built by .github/build_unicorn.sh (x86 guest, interpreter only: no JIT).
        .binaryTarget(name: "Unicorn", path: "Unicorn.xcframework"),
        .target(name: "MacADI", dependencies: ["Unicorn"], path: "Native"),
        .target(name: "UnionAnisette", dependencies: ["MacADI"], swiftSettings: [.swiftLanguageMode(.v5)])
    ],
    cxxLanguageStandard: .cxx17
)
