// SPDX-License-Identifier: Apache-2.0
//
// One owner of an engine at a time (plan §1, §5).
//
// Every request takes its engine's lease before anything is decided
// (admission, loading, a swap, generation) and holds it until its answer has
// finished, failed or been cancelled. Swaps and idle unloads take the lease
// too, so a request for model B never stops optiq while model A is still
// answering. Waiters are served first come, first served.
//
// Every wait has a time limit, and a waiter whose task is cancelled (its
// client left) gives up its place (plan §11, R27). Lock order is always
// lease first, then the gate.

import Foundation

public enum LeaseError: Error, Equatable, CustomStringConvertible {
    case timedOut(seconds: Int)

    public var description: String {
        switch self {
        case .timedOut(let s): "Waited \(s) seconds for the engine and gave up."
        }
    }
}

public actor EngineLease {
    public let engine: EngineID
    private var held: UInt64?
    private var nextID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []

    public init(engine: EngineID) { self.engine = engine }

    public var isHeld: Bool { held != nil }
    public var queueLength: Int { waiters.count }

    /// Waits for the lease. Returns a token to release it with.
    public func acquire(timeout: Duration = .seconds(600)) async throws -> UInt64 {
        // An already-cancelled request never gets the engine.
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        if held == nil, waiters.isEmpty {
            held = id
            return id
        }
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.expire(id, seconds: Int(timeout.components.seconds))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        return id
    }

    /// The lease now if it's free, else nil; never waits. Used to unload a
    /// model on another engine without holding one lease while waiting for
    /// another, which could deadlock (M5 review).
    public func tryAcquire() -> UInt64? {
        guard held == nil, waiters.isEmpty else { return nil }
        nextID += 1
        held = nextID
        return nextID
    }

    /// Hands the lease to the next waiter. A stale token does nothing.
    public func release(_ token: UInt64) {
        guard held == token else { return }
        held = nil
        guard !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        held = next.id
        next.continuation.resume()
    }

    private func expire(_ id: UInt64, seconds: Int) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(throwing: LeaseError.timedOut(seconds: seconds))
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(throwing: CancellationError())
    }
}
