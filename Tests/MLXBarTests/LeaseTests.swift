// SPDX-License-Identifier: Apache-2.0
//
// One owner of an engine at a time (plan §1, §5; §11, R27): first come,
// first served; every wait has a time limit; a waiter whose client leaves
// gives up its place.

import Foundation
import XCTest
@testable import MLXBarCore

final class LeaseTests: XCTestCase {
    private func waitForQueue(_ lease: EngineLease, _ n: Int) async {
        let ok = await ServingTestSupport.waitFor(5) { await lease.queueLength == n }
        XCTAssertTrue(ok, "queue never reached \(n)")
    }

    func testFreeLeaseIsTakenAtOnce() async throws {
        let lease = EngineLease(engine: .optiq)
        let token = try await lease.acquire(timeout: .seconds(1))
        let held = await lease.isHeld
        XCTAssertTrue(held)
        await lease.release(token)
        let after = await lease.isHeld
        XCTAssertFalse(after)
    }

    func testWaitersAreServedInArrivalOrder() async throws {
        let lease = EngineLease(engine: .optiq)
        let first = try await lease.acquire()
        let order = Box<[Int]>([])
        var tasks: [Task<Void, Error>] = []
        for i in 1...5 {
            tasks.append(Task {
                let t = try await lease.acquire(timeout: .seconds(20))
                order.value.append(i)
                try await Task.sleep(for: .milliseconds(20))
                await lease.release(t)
            })
            // Each one is queued before the next arrives.
            await waitForQueue(lease, i)
        }
        await lease.release(first)
        for t in tasks { try await t.value }
        XCTAssertEqual(order.value, [1, 2, 3, 4, 5])
        let held = await lease.isHeld
        XCTAssertFalse(held)
    }

    func testAWaitTimesOutAndLeavesTheQueue() async throws {
        let lease = EngineLease(engine: .optiq)
        let holder = try await lease.acquire()
        let start = ContinuousClock.now
        do {
            _ = try await lease.acquire(timeout: .milliseconds(300))
            XCTFail("the wait should have timed out")
        } catch let error as LeaseError {
            if case .timedOut = error {} else { XCTFail("\(error)") }
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        let queued = await lease.queueLength
        XCTAssertEqual(queued, 0)
        // The holder is unaffected, and the lease frees normally.
        await lease.release(holder)
        let t = try await lease.acquire(timeout: .seconds(1))
        await lease.release(t)
    }

    /// A cancelled waiter (its client left) gives up its place: the lease
    /// goes to the one behind it, never to the cancelled one.
    func testCancellationGivesUpThePlace() async throws {
        let lease = EngineLease(engine: .optiq)
        let holder = try await lease.acquire()
        let gotIt = Box<[String]>([])
        let leaving = Task {
            let t = try await lease.acquire(timeout: .seconds(20))
            gotIt.value.append("leaving")
            await lease.release(t)
        }
        await waitForQueue(lease, 1)
        let staying = Task {
            let t = try await lease.acquire(timeout: .seconds(20))
            gotIt.value.append("staying")
            await lease.release(t)
        }
        await waitForQueue(lease, 2)

        leaving.cancel()
        do {
            try await leaving.value
            XCTFail("a cancelled waiter got the lease")
        } catch is CancellationError {}
        await waitForQueue(lease, 1)

        await lease.release(holder)
        try await staying.value
        XCTAssertEqual(gotIt.value, ["staying"])
    }

    func testAStaleTokenReleasesNothing() async throws {
        let lease = EngineLease(engine: .optiq)
        let a = try await lease.acquire()
        await lease.release(a)
        let b = try await lease.acquire()
        await lease.release(a)   // stale
        let held = await lease.isHeld
        XCTAssertTrue(held, "an old token released someone else's lease")
        await lease.release(b)
    }
}
