// SPDX-License-Identifier: Apache-2.0
//
// R27: no deadlocks. 50 mixed requests at once, across two models on optiq
// (so most of them swap), streaming and not, with unloads from the menu in
// between, all finish or fail cleanly within a time limit. Only optiq runs
// in M3; oMLX and Apple's model join this test in M4 and M5.
//
// Starts processes, so it runs as its own class in Scripts/test.sh.

import Foundation
import XCTest
@testable import MLXBarCore

final class FrontDoorLoadTests: XCTestCase {
    func testFiftyMixedRequestsAllFinishOrFailCleanly() async throws {
        let world = try FakeOptiqWorld()
        let a = try world.model(params: ["chunk_delay": 0.01, "pieces": 4, "load_delay": 0.05])
        let b = try world.model(params: ["chunk_delay": 0.01, "pieces": 4, "load_delay": 0.05])
        let c = world.core(models: [a, b])
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)
        let core = c.core

        enum Outcome { case answered, failedCleanly(Int), broken(String) }
        let begin = ContinuousClock.now
        let outcomes: [Outcome] = try await withThrowingTaskGroup(of: Outcome.self) { group in
            for i in 0..<50 {
                let model = (i % 3 == 0 || i % 7 == 0) ? b : a
                let stream = i % 2 == 0
                group.addTask {
                    try await Task.sleep(for: .milliseconds(Int.random(in: 0...300)))
                    let chat = try await door.chat(model.id, stream: stream)
                    if chat.status == 200 {
                        if stream {
                            return chat.hasDone && chat.streamErrors.isEmpty ? .answered : .broken("stream \(i): \(chat.text.suffix(200))")
                        }
                        return chat.json?["choices"] != nil ? .answered : .broken("json \(i): \(chat.text.prefix(200))")
                    }
                    return chat.errorMessage != nil ? .failedCleanly(chat.status) : .broken("\(chat.status) \(i): \(chat.text.prefix(200))")
                }
            }
            for i in 0..<5 {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(200 + 400 * i))
                    await core.unload(i % 2 == 0 ? a.id : b.id)
                    return .answered
                }
            }
            // The time limit: past it, the test fails rather than hangs.
            group.addTask {
                try await Task.sleep(for: .seconds(180))
                return .broken("still running after 180 s")
            }
            var all: [Outcome] = []
            while all.count < 55, let next = try await group.next() {
                if case .broken(let why) = next, why.hasPrefix("still running") { group.cancelAll(); all.append(next); break }
                all.append(next)
            }
            group.cancelAll()
            return all
        }
        let elapsed = ContinuousClock.now - begin
        let broken = outcomes.compactMap { if case .broken(let why) = $0 { why } else { nil } }
        XCTAssertTrue(broken.isEmpty, broken.joined(separator: "\n"))
        XCTAssertEqual(outcomes.count, 55)
        let answered = outcomes.filter { if case .answered = $0 { true } else { false } }.count
        print("R27: \(answered) of 55 answered (5 are unloads), \(outcomes.count - answered) failed cleanly, in \(elapsed); \(world.events("start").count) engine starts")

        // Nothing is left holding the lease or marked busy: one more request
        // goes straight through.
        let start = ContinuousClock.now
        let last = try await door.chat(a.id, stream: false)
        XCTAssertEqual(last.status, 200)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        let resident = await core.snapshot.resident
        XCTAssertLessThanOrEqual(resident.count, 1, "optiq holds one model")
        XCTAssertLessThanOrEqual(world.enginePIDs.count, 2, "more than one engine running (helper + engine)")

        await door.stop()
        await core.stopEverything()
        let gone = await ServingTestSupport.waitFor(15) { world.enginePIDs.isEmpty }
        XCTAssertTrue(gone)
    }
}
