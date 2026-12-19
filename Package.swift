// swift-tools-version: 6.0
import PackageDescription

// The desktop companion and its tests share the app sources with the native
// visionOS target. Xcode supplies the device-only provider, assets and scene.
let package = Package(
    name: "FieldAnchor",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "FieldAnchor",
            path: "BoxFieldLab",
            exclude: ["Assets.xcassets", "Docs", "Info.plist", "Resources",
                      "Core/Tracking/ReferenceObjectCatalog.swift",
                      "Core/Tracking/TrackingCoordinator.swift", "App/ImmersiveTrackingView.swift"]
        ),
        .testTarget(name: "FieldAnchorTests", dependencies: ["FieldAnchor"])
    ]
)
