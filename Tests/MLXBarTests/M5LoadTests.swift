// SPDX-License-Identifier: Apache-2.0
//
// R27 across all three engines (plan §11): 50 mixed requests at once, on two
// optiq models (so most of them swap), a chat model and an embedding model on
// oMLX, and Apple's model (a stub backend), streaming and not, with unloads
// from the menu in between. All finish or fail cleanly within a time limit,
// and nothing is left holding a lease. Lock order is lease, then gate, on
// every engine.
//
// Starts processes, so it runs as its own class in Scripts/test.sh.

import Foundation
import XCTest
@testable import MLXBarCore

final class M5LoadTests: XCTestCase {
    func testFiftyMixedRequestsAcrossThreeEnginesAllFinishOrFailCleanly() async throws {
        let world = try FakeOmlxWorld()
        try world.behave(["chunk_delay": 0.01, "pieces": 4, "load_delay": 0.05, "unload_delay": 0.05, "embed_delay": 0.05])
        let a = try world.optiq.model(params: ["chunk_delay": 0.01, "pieces": 4, "load_delay": 0.05])
        let b = try world.optiq.model(params: ["chunk_delay": 0.01, "pieces": 4, "load_delay": 0.05])
        let chat = try world.model()
        let embed = try world.model(embedding: true)
        let stub = StubAppleBackend()
        let c = world.core(models: [a, b, chat, embed], apple: AppleBridge(makeBackend: { stub }))
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)
        let core = c.core

        enum Outcome { case answered, failedCleanly(Int), broken(String) }
        @Sendable func judge(_ i: Int, _ r: RunningDoor.Chat, stream: Bool) -> Outcome {
            if r.status == 200 {
                if stream {
                    return r.hasDone && r.streamErrors.isEmpty ? .answered : .broken("stream \(i): \(r.text.suffix(200))")
                }
                return r.json?["choices"] != nil ? .answered : .broken("json \(i): \(r.text.prefix(200))")
            }
            return r.errorMessage != nil ? .failedCleanly(r.status) : .broken("\(r.status) \(i): \(r.text.prefix(200))")
        }

        let begin = ContinuousClock.now
        let outcomes: [Outcome] = try await withThrowingTaskGroup(of: Outcome.self) { group in
            for i in 0..<50 {
                let stream = i % 2 == 0
                group.addTask {
                    try await Task.sleep(for: .milliseconds(Int.random(in: 0...300)))
                    switch i % 5 {
                    case 0, 1:
                        return judge(i, try await door.chat((i % 5 == 0 ? a : b).id, stream: stream), stream: stream)
                    case 2:
                        return judge(i, try await door.chat(chat.id, stream: stream), stream: stream)
                    case 3:
                        let r = try await door.embeddings(["model": embed.id, "input": (0..<50).map { "chunk \(i)-\($0)" },
                                                           "encoding_format": "base64"])
                        if r.status == 200 {
                            return (r.json?["data"] as? [Any])?.count == 50 ? .answered : .broken("embeddings \(i): lost inputs")
                        }
                        return r.errorMessage != nil ? .failedCleanly(r.status) : .broken("embeddings \(r.status) \(i)")
                    default:
                        return judge(i, try await door.chat(ServingCore.appleID, stream: stream), stream: stream)
                    }
                }
            }
            for i in 0..<6 {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(200 + 350 * i))
                    await core.unload([a.id, chat.id, embed.id, b.id, chat.id, embed.id][i])
                    return .answered
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(180))
                return .broken("still running after 180 s")
            }
            var all: [Outcome] = []
            while all.count < 56, let next = try await group.next() {
                if case .broken(let why) = next, why.hasPrefix("still running") { group.cancelAll(); all.append(next); break }
                all.append(next)
            }
            group.cancelAll()
            return all
        }
        let elapsed = ContinuousClock.now - begin
        let broken = outcomes.compactMap { if case .broken(let why) = $0 { why } else { nil } }
        XCTAssertTrue(broken.isEmpty, broken.joined(separator: "\n"))
        XCTAssertEqual(outcomes.count, 56)
        let answered = outcomes.filter { if case .answered = $0 { true } else { false } }.count
        print("R27 (M5): \(answered) of 56 answered (6 are unloads), \(outcomes.count - answered) failed cleanly, in \(elapsed); \(world.optiq.events("start").count) optiq starts, \(world.starts.count) oMLX starts")
        XCTAssertTrue(world.events("abort").isEmpty, "oMLX aborted a request: \(world.events("abort"))")
        XCTAssertTrue(world.events("autoload").isEmpty, "oMLX loaded a model by itself")

        // Nothing is left holding a lease or marked busy: one more request on
        // each engine goes straight through.
        let start = ContinuousClock.now
        let last = try await door.chat(a.id, stream: false)
        XCTAssertEqual(last.status, 200)
        let lastChat = try await door.chat(chat.id, stream: true)
        XCTAssertTrue(lastChat.hasDone, lastChat.text)
        let lastEmbed = try await door.embeddings(["model": embed.id, "input": "last"])
        XCTAssertEqual(lastEmbed.status, 200)
        let lastApple = try await door.chat(ServingCore.appleID, stream: false)
        XCTAssertEqual(lastApple.status, 200, lastApple.text)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
        let resident = await core.snapshot.resident
        XCTAssertLessThanOrEqual(resident.filter { $0.engine == .optiq }.count, 1, "optiq holds one model")
        XCTAssertFalse(resident.contains { $0.engine == .omlx && $0.reservation <= 0 })

        await door.stop()
        await core.stopEverything()
        let gone = await ServingTestSupport.waitFor(15) { world.allEnginePIDs.isEmpty }
        XCTAssertTrue(gone)
    }
}
