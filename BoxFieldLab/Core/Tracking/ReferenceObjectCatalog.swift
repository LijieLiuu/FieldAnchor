import ARKit
import Foundation

struct ReferenceObjectCatalog {
    enum Problem: LocalizedError {
        case missing(TrackedObjectKind)
        case duplicate
        var errorDescription: String? {
            switch self {
            case .missing(let kind): "Missing \(kind.label).referenceObject in the app bundle."
            case .duplicate: "Two reference objects have the same identifier."
            }
        }
    }

    static func load(kind: TrackedObjectKind?, highRate: Bool) async throws -> [TrackedObjectKind: ReferenceObject] {
        let kinds = kind.map { [$0] } ?? TrackedObjectKind.allCases
        var objects: [TrackedObjectKind: ReferenceObject] = [:]
        for kind in kinds {
            try Task.checkCancellation()
            guard let url = Bundle.main.url(forResource: kind.label, withExtension: "referenceObject",
                                            subdirectory: "ReferenceObjects") else {
                if kinds.count > 1 { continue }
                throw Problem.missing(kind)
            }
            #if compiler(>=6.4)
            if #available(visionOS 27.0, *), highRate {
                var options = ReferenceObject.Configuration()
                options.highFrameRateTrackingEnabled = true
                objects[kind] = try await ReferenceObject(from: url, configuration: options)
                continue
            }
            #endif
            objects[kind] = try await ReferenceObject(from: url)
        }
        guard !objects.isEmpty else { throw Problem.missing(kind ?? .box) }
        guard Set(objects.values.map(\.id)).count == objects.count else { throw Problem.duplicate }
        return objects
    }
}
