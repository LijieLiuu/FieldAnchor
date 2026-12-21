import Foundation
import Synchronization
import Testing
@testable import FieldAnchor

@Suite("Shared movie readers")
struct MovieReaderPoolTests {
    private func wait(until ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await ready()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func cancellingOneWaiterDoesNotDisplaceAnotherWindow() async throws {
        let pool = MovieReaderPool(capacity: 2)
        let a = AsyncStream<Void>.makeStream()
        let b = AsyncStream<Void>.makeStream()
        defer { a.continuation.finish(); b.continuation.finish() }
        let active = Mutex(0), entered = Mutex([Int]())
        func hold(_ stream: AsyncStream<Void>) -> Task<Void, Error> {
            Task {
                try await pool.read {
                    active.withLock { $0 += 1 }
                    for await _ in stream {}
                }
            }
        }
        let first = hold(a.stream), second = hold(b.stream)
        try await wait { active.withLock { $0 == 2 } }
        let failed = Task {
            try await pool.read { () throws -> Void in
                entered.withLock { $0.append(1) }
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        try await wait { await pool.queued == 1 }
        let cancelled = Task { try await pool.read { entered.withLock { $0.append(2) } } }
        try await wait { await pool.queued == 2 }
        let next = Task { try await pool.read { entered.withLock { $0.append(3) } } }
        try await wait { await pool.queued == 3 }
        cancelled.cancel()
        try await wait { await pool.queued == 2 }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(entered.withLock { $0.isEmpty })
        a.continuation.finish()
        try await first.value
        await #expect(throws: CocoaError.self) { try await failed.value }
        try await next.value
        #expect(entered.withLock { $0 } == [1, 3])
        second.cancel()
        b.continuation.finish()
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(await pool.queued == 0)
    }

    @Test func cancellationDuringHandoffCannotLeakOrDuplicateASlot() async throws {
        let pool = MovieReaderPool(capacity: 1)
        let busy = Mutex(false)
        for _ in 0..<30 {
            let jobs = (0..<16).map { _ in
                Task {
                    try await pool.read {
                        busy.withLock { inUse in
                            #expect(!inUse)
                            inUse = true
                        }
                        defer { busy.withLock { $0 = false } }
                        await Task.yield()
                    }
                }
            }
            for i in jobs.indices where i.isMultiple(of: 2) { jobs[i].cancel() }
            for (i, job) in jobs.enumerated() {
                do { try await job.value }
                catch is CancellationError { #expect(i.isMultiple(of: 2)) }
            }
        }
        #expect(try await pool.read { 7 } == 7)
        #expect(await pool.queued == 0)
    }
}
