// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "ArrifyCore", platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "ArrifyCore", targets: ["ArrifyCore"])],
    targets: [.target(name: "ArrifyDSP", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("m")]),
              .target(name: "ArrifyCore", dependencies: ["ArrifyDSP"]),
              .testTarget(name: "ArrifyCoreTests", dependencies: ["ArrifyCore"])], cLanguageStandard: .c11)
