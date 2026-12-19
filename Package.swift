// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FieldAnchor",
    platforms: [.macOS(.v15), .visionOS(.v2)],
    targets: [
        .target(
            name: "FieldAnchor",
            path: "BoxFieldLab/Core",
            exclude: ["Rendering/FieldRenderer.swift", "Tracking/ReferenceObjectCatalog.swift", "Tracking/TrackingCoordinator.swift", "Tracking/ManualTrackingDriver.swift"]
        ),
        .testTarget(name: "FieldAnchorTests", dependencies: ["FieldAnchor"])
    ]
)
