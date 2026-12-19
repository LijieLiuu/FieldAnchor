import ARKit
import Foundation

struct ReferenceObjectCatalog {
    struct Selection: Sendable {
        let objects: [TrackedObjectKind: ReferenceObject]
        let skipped: [String]
    }

    enum Problem: LocalizedError {
        case missing(TrackedObjectKind)
        case incompatible([String])
        case duplicate

        var errorDescription: String? {
            switch self {
            case .missing(let kind): "Missing \(kind.label).referenceObject in the app bundle."
            case .incompatible(let details): "No usable references. " + details.joined(separator: " ")
            case .duplicate: "Two reference objects have the same identifier."
            }
        }
    }

    static func load(kind: TrackedObjectKind?, highRate: Bool) async throws -> Selection {
        let kinds = kind.map { [$0] } ?? TrackedObjectKind.allCases
        var objects: [TrackedObjectKind: ReferenceObject] = [:]
        var skipped: [String] = []
        for candidate in kinds {
            try Task.checkCancellation()
            do {
                guard let url = Bundle.main.url(forResource: candidate.label, withExtension: "referenceObject",
                                                subdirectory: "ReferenceObjects") else {
                    throw Problem.missing(candidate)
                }
                #if compiler(>=6.4)
                if #available(visionOS 27.0, *), highRate, kind != nil {
                    var options = ReferenceObject.Configuration()
                    options.highFrameRateTrackingEnabled = true
                    objects[candidate] = try await ReferenceObject(from: url, configuration: options)
                    continue
                }
                #endif
                objects[candidate] = try await ReferenceObject(from: url)
            } catch {
                try Task.checkCancellation()
                // For a specific selection, never fall back to a different object.
                guard kind == nil else { throw error }
                skipped.append("\(candidate.label) unavailable. \(error.localizedDescription)")
            }
        }
        guard !objects.isEmpty else { throw Problem.incompatible(skipped) }
        guard Set(objects.values.map(\.id)).count == objects.count else { throw Problem.duplicate }
        return Selection(objects: objects, skipped: skipped)
    }
}
