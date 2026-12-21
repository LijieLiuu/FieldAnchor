// Deliberately small, single-provider ARKit surface. No Apple sensor or API calls.
import Foundation
import simd

@MainActor enum Host {
    static var now = 100.0
    static var sessions: [ARKitSession] = []
    static var next = Plan()
    struct Plan {
        var denied = false
        var holdAuthorization = false
        var holdRun = false
    }
}
@MainActor func CACurrentMediaTime() -> Double { Host.now }

// One consumer. A producer sends only after next() is waiting. The coordinator
// must protect itself against a continuation that returns after cancellation.
struct Feed<Item: Sendable>: AsyncSequence {
    typealias Element = Item
    @MainActor final class Channel {
        private var pending: CheckedContinuation<Item?, Never>?
        private var closed = false
        var ready: Bool { pending != nil }
        func read() async -> Item? {
            guard !closed, !Task.isCancelled else { return nil }
            precondition(pending == nil)
            return await withCheckedContinuation { pending = $0 }
        }
        func send(_ item: Item) {
            guard let waiter = pending else { preconditionFailure("unpaired delivery") }
            pending = nil
            waiter.resume(returning: item)
        }
        func finish() {
            closed = true
            pending?.resume(returning: nil)
            pending = nil
        }
    }
    struct Iterator: AsyncIteratorProtocol {
        let channel: Channel
        mutating func next() async -> Item? { await channel.read() }
    }
    let channel: Channel
    @MainActor init() { channel = Channel() }
    func makeAsyncIterator() -> Iterator { Iterator(channel: channel) }
}

enum Permission: Hashable { case sensing }
enum Access: String, CustomStringConvertible {
    case allowed, denied
    var description: String { rawValue }
}
enum State: String, CustomStringConvertible {
    case initialized, running, paused, stopped
    var description: String { rawValue }
}
enum Event: Sendable {
    case authorizationChanged(Permission, Access)
    case dataProviderStateChanged([Int], State, (any Error)?)
}
struct ReferenceObject: Identifiable {
    let id: Int
    let usdzFile: URL? = nil
}
struct ReferenceObjectCatalog {
    let objects: [TrackedObjectKind: ReferenceObject]
    let skipped: [String] = []
    static func load(kind: TrackedObjectKind?, highRate: Bool) async throws -> Self {
        Self(objects: [kind ?? .box: ReferenceObject(id: 7)])
    }
}
struct ObjectAnchor: Sendable {
    let id: UUID
    let referenceObject = ReferenceObject(id: 7)
    let originFromAnchorTransform = simd_float4x4.worldUp(position: [0,1,-1], yaw: 0)
    let isTracked = true
    struct Box {
        let center = SIMD3<Float>(0,0.06,0)
        let extent = SIMD3<Float>(0.18,0.12,0.18)
    }
    let boundingBox = Box()
    enum Correction { case rendered, none }
    struct Coordinates {
        let matrix: simd_float4x4
        func ancestorFromSpaceTransformFloat() -> Self { self }
    }
    func coordinateSpace(correction: Correction) -> Coordinates { Coordinates(matrix: originFromAnchorTransform) }
}
struct Change: Sendable {
    enum Action { case updated, removed }
    let event: Action
    let anchor: ObjectAnchor
    let timestamp: Double
    init(_ id: UUID, _ time: Double, _ event: Action = .updated) {
        self.event = event
        anchor = ObjectAnchor(id: id)
        timestamp = time
    }
}
@MainActor final class ObjectTrackingProvider {
    static let isSupported = true
    static let requiredAuthorizations: [Permission] = [.sensing]
    var state = State.initialized
    let anchorUpdates = Feed<Change>()
    init(referenceObjects: [ReferenceObject]) { precondition(referenceObjects.count == 1) }
}
@MainActor final class ARKitSession {
    let events = Feed<Event>()
    let plan = Host.next
    var provider: ObjectTrackingProvider?
    var authorizationGate: CheckedContinuation<Void,Never>?
    var runGate: CheckedContinuation<Void,Never>?
    private(set) var stopped = false
    init() {
        Host.sessions.append(self)
        Host.next = .init()
    }
    func requestAuthorization(for required: [Permission]) async -> [Permission:Access] {
        if plan.holdAuthorization {
            await withCheckedContinuation { authorizationGate = $0 }
            authorizationGate = nil
        }
        return [.sensing:plan.denied ? .denied : .allowed]
    }
    func run(_ providers: [ObjectTrackingProvider]) async throws {
        precondition(providers.count == 1)
        provider = providers[0]
        if plan.holdRun {
            await withCheckedContinuation { runGate = $0 }
            runGate = nil
        }
        if !stopped { provider?.state = .running }
    }
    func stop() {
        stopped = true
        provider?.state = .stopped
        events.channel.finish()
        provider?.anchorUpdates.channel.finish()
    }
}
