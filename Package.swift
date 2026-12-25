// swift-tools-version: 5.10
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let smb2Include = "\(packageRoot)/Vendor/libsmb2/include"
let smb2Lib = "\(packageRoot)/Vendor/libsmb2/lib"

let package = Package(
    name: "Lumina",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Lumina", targets: ["Lumina"])
    ],
    targets: [
        .systemLibrary(
            name: "CLibSMB2",
            path: "Sources/CLibSMB2"
        ),
        .systemLibrary(
            name: "CLibMPV",
            path: "Sources/CLibMPV"
        ),
        .systemLibrary(
            name: "CLibNFS",
            path: "Sources/CLibNFS"
        ),
        .systemLibrary(
            name: "CLibCURL",
            path: "Sources/CLibCURL"
        ),
        .systemLibrary(
            name: "CLibAV",
            path: "Sources/CLibAV"
        ),
        .executableTarget(
            name: "Lumina",
            dependencies: ["CLibSMB2", "CLibMPV", "CLibNFS", "CLibCURL", "CLibAV"],
            path: "Sources/Lumina",
            resources: [
                .copy("Resources/Web")
            ],
            cSettings: [
                .unsafeFlags(["-I\(smb2Include)", "-I/opt/homebrew/include"])
            ],
            swiftSettings: [
                .unsafeFlags([
                    "-Xcc", "-I\(smb2Include)",
                    "-Xcc", "-I/opt/homebrew/include"
                ])
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("curl"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("IOKit"),
                .linkedFramework("OpenGL"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Accelerate"),
                .linkedFramework("GSS"),
                .linkedFramework("Kerberos"),
                .unsafeFlags([
                    "-L\(smb2Lib)",
                    "-lsmb2",
                    "-L/opt/homebrew/lib",
                    "-lmpv",
                    "-lnfs",
                    "-lavformat",
                    "-lavcodec",
                    "-lswscale",
                    "-lavutil",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/lib"
                ])
            ]
        ),
        .testTarget(
            name: "LuminaTests",
            dependencies: ["Lumina"],
            path: "Tests/LuminaTests",
            swiftSettings: [
                .unsafeFlags([
                    "-Xcc", "-I\(smb2Include)",
                    "-Xcc", "-I/opt/homebrew/include"
                ])
            ]
        )
    ]
)
