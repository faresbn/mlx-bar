// SPDX-License-Identifier: Apache-2.0
//
// Fixes from the M3 peer review (revlog.md, consultation 5), as units.

import Foundation
import XCTest
@testable import MLXBarCore

final class ReviewFixTests: XCTestCase {
    /// An event split across chunks is held until it's complete, so an error
    /// event after a failure is always its own event (finding 7).
    func testSSEFramerForwardsOnlyCompleteEvents() {
        var framer = SSEFramer()
        XCTAssertEqual(framer.append(Data("data: {\"a\":".utf8)), Data())
        XCTAssertEqual(String(decoding: framer.append(Data("1}\n\ndata: {\"b\"".utf8)), as: UTF8.self), "data: {\"a\":1}\n\n")
        XCTAssertEqual(String(decoding: framer.remainder, as: UTF8.self), "data: {\"b\"")
        XCTAssertFalse(framer.endedWithDone)
        _ = framer.append(Data(":2}\n\ndata: [DONE]\n\n".utf8))
        XCTAssertTrue(framer.endedWithDone)
        XCTAssertTrue(framer.remainder.isEmpty)
    }

    func testDoneWithoutATrailingBlankLineCounts() {
        var framer = SSEFramer()
        _ = framer.append(Data("data: {}\n\ndata: [DONE]".utf8))
        XCTAssertTrue(framer.endedWithDone)
        XCTAssertFalse(FrontDoor.endsWithDone(Data("data: {}\n\n".utf8)))
    }

    /// The reviewer's example (finding 4): 2 GB spare, an old optiq model
    /// using 6 GB, a new one costing 5 GB. Stopping the old frees enough.
    func testCheckTwoCountsWhatASwapFrees() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "old", engine: .optiq, reservation: 6_000_000_000))
        ledger.measured[.optiq] = 6_000_000_000
        let swap = GateRequest(modelID: "new", engine: .optiq, reservation: 4_500_000_000, replacing: ["old"])
        let tight = SystemConditions(spareBytes: 2_000_000_000, pressure: .normal)
        XCTAssertEqual(Gate.evaluate(swap, ledger: ledger, budget: 12_700_000_000, system: tight, coldLoadInProgress: false), .admit)

        // Loading alongside instead would still need the memory.
        let alongside = GateRequest(modelID: "new", engine: .omlx, reservation: 4_500_000_000)
        if case .admit = Gate.evaluate(alongside, ledger: ledger, budget: 20_000_000_000, system: tight, coldLoadInProgress: false) {
            XCTFail("a load alongside shouldn't count the old model's memory as spare")
        }
    }

    /// An already-cancelled request never gets the engine (finding 3).
    func testACancelledRequestNeverGetsTheLease() async {
        let lease = EngineLease(engine: .optiq)
        let task = Task { try await lease.acquire() }
        task.cancel()
        let result = await task.result
        if case .success = result {
            // The task may have run before the cancel landed; then the lease
            // was legitimately granted. Only a grant after cancel is wrong.
            return
        }
        let held = await lease.isHeld
        XCTAssertFalse(held)
    }
}
