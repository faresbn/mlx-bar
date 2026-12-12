// SPDX-License-Identifier: Apache-2.0
//
// The front door with oMLX behind it (plan §7, M5; §11 R9, R15): the folder
// name upstream, unloads that never cut an answer off, base64 embeddings
// byte for byte, one lease for embeddings and chat, the context cap enforced
// by oMLX, a sources change waiting for the running answer, and stalls.
// Starts processes, so it runs as its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class OmlxFrontDoorTests: XCTestCase {
    var world: FakeOmlxWorld!
    var doors: [RunningDoor] = []
    var cores: [ServingCore] = []

    override func setUpWithError() throws {
        world = try FakeOmlxWorld()
    }

    override func tearDown() async throws {
        for d in doors { await d.stop() }
        for c in cores { await c.stopEverything() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.allEnginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func open(_ models: [ServableModel], limits: UpstreamCall.Limits? = nil) async throws -> (RunningDoor, FakeOmlxWorld.Core) {
        let c = world.core(models: models)
        cores.append(c.core)
        let door = try await RunningDoor.start(c.core, logsDir: world.logs, limits: limits.map { l in { _ in l } })
        doors.append(door)
        return (door, c)
    }

    private func oid(_ m: ServableModel) -> String { m.omlxID! }

    // MARK: The relay

    /// A chat for an oMLX model carries its folder name upstream (oMLX's
    /// only name for it) and comes back exactly as oMLX sent it.
    func testAChatCarriesTheFolderNameUpstreamAndIsRelayedByteForByte() async throws {
        let m = try world.model(publisher: "someone")
        XCTAssertNotEqual(m.id, oid(m))
        let (door, _) = try await open([m])
        let streamed = try await door.chat(m.id, stream: true)
        XCTAssertEqual(streamed.status, 200, streamed.text)
        XCTAssertTrue(streamed.text.hasSuffix("data: [DONE]\n\n"))
        XCTAssertEqual(streamed.body, try XCTUnwrap(world.sent.last), "the relay changed the stream")
        let plain = try await door.chat(m.id, stream: false)
        XCTAssertEqual(plain.status, 200, plain.text)
        XCTAssertEqual(plain.body, try XCTUnwrap(world.sent.last))
        XCTAssertEqual(world.events("request", oid(m)).count, 2, "oMLX didn't get the folder name: \(world.events)")
        XCTAssertTrue(world.events("autoload").isEmpty, "oMLX loaded a model mlx-bar didn't")
    }

    /// base64 replies are passed through untouched, and decode to the same
    /// vectors as the float reply.
    func testBase64EmbeddingsPassThroughByteForByte() async throws {
        let e = try world.model(embedding: true)
        try world.behave(["dims": 16])
        let (door, _) = try await open([e])
        let inputs = ["first chunk", "second chunk", "ثالث"]
        let b64 = try await door.embeddings(["model": e.id, "input": inputs, "encoding_format": "base64"])
        XCTAssertEqual(b64.status, 200, String(decoding: b64.body, as: UTF8.self))
        XCTAssertEqual(b64.body, try XCTUnwrap(world.sent.last), "the base64 reply was changed")
        let floats = try await door.embeddings(["model": e.id, "input": inputs])
        XCTAssertEqual(floats.status, 200)
        XCTAssertEqual(floats.body, try XCTUnwrap(world.sent.last))

        let b64Data = try XCTUnwrap(b64.json?["data"] as? [[String: Any]])
        let floatData = try XCTUnwrap(floats.json?["data"] as? [[String: Any]])
        XCTAssertEqual(b64Data.count, 3)
        for (encoded, plain) in zip(b64Data, floatData) {
            let decoded = try XCTUnwrap(decodeBase64Floats(try XCTUnwrap(encoded["embedding"] as? String)))
            let numbers = try XCTUnwrap(plain["embedding"] as? [Double]).map(Float.init)
            XCTAssertEqual(decoded, numbers)
            XCTAssertEqual(decoded.count, 16)
        }
        XCTAssertEqual(world.events("request", oid(e)).first, "request \(oid(e)) embeddings n=3 enc=base64")
    }

    /// 500 inputs, AnythingLLM's batch, pass.
    func testAFullBatchOf500Passes() async throws {
        let e = try world.model(embedding: true)
        let (door, _) = try await open([e])
        let reply = try await door.embeddings(["model": e.id, "input": (0..<500).map { "chunk \($0)" }, "encoding_format": "base64"])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual((reply.json?["data"] as? [Any])?.count, 500)
    }

    // MARK: Unloading never cuts off an answer

    /// An unload from the menu waits for every running oMLX request, on that
    /// model or another, and oMLX aborts none.
    func testAnUnloadWaitsForRunningRequestsAndAbortsNone() async throws {
        try world.behave(["chunk_delay": 0.1, "pieces": 20])   // about 2 s
        let a = try world.model(), b = try world.model()
        let (door, c) = try await open([a, b])
        for m in [a, b] { let r = try await door.chat(m.id, stream: false); XCTAssertEqual(r.status, 200) }

        for (streamOn, unloading) in [(b, a), (a, a)] {
            let streaming = Box(false)
            let chatTask = Task { try await door.chat(streamOn.id, stream: true, onFirstByte: { streaming.value = true }) }
            let started = await ServingTestSupport.waitFor(10) { streaming.value }
            XCTAssertTrue(started)
            let core = c.core
            let unloadTask = Task { await core.unload(unloading.id); return ContinuousClock.now }
            let chat = try await chatTask.value
            let chatDone = ContinuousClock.now
            let unloaded = await unloadTask.value
            XCTAssertEqual(chat.status, 200)
            XCTAssertTrue(chat.hasDone, "the answer was cut off: \(chat.text)")
            XCTAssertTrue(chat.streamErrors.isEmpty, chat.text)
            XCTAssertGreaterThan(unloaded, chatDone - .milliseconds(200), "the unload didn't wait")
            let done = try XCTUnwrap(world.events.lastIndex { $0 == "done \(oid(streamOn))" })
            let unload = try XCTUnwrap(world.events.lastIndex { $0 == "unload \(oid(unloading))" }, "\(world.events)")
            XCTAssertLessThan(done, unload, "the unload went out while an answer was running")
        }
        XCTAssertTrue(world.events("abort").isEmpty, "oMLX aborted a request: \(world.events)")
        let ids = await c.core.snapshot.resident.map(\.id)
        XCTAssertEqual(ids, [b.id])
    }

    // MARK: One lease for all of oMLX

    /// An embedding batch and a chat on oMLX queue behind each other, and
    /// both are answered in full.
    func testAnEmbeddingBatchAndAChatQueueBehindEachOther() async throws {
        try world.behave(["embed_delay": 1.5, "chunk_delay": 0.05, "pieces": 10])
        let e = try world.model(embedding: true), chat = try world.model()
        let (door, _) = try await open([e, chat])
        // Both loaded first, so only the requests themselves queue.
        _ = try await door.embeddings(["model": e.id, "input": "warm"])
        _ = try await door.chat(chat.id, stream: false)
        let before = world.events.count

        let batch = Task { try await door.embeddings(["model": e.id, "input": (0..<500).map { "chunk \($0)" }]) }
        let embedding = await ServingTestSupport.waitFor(10) {
            self.world.events.dropFirst(before).contains { $0.hasPrefix("request \(self.oid(e)) embeddings n=500") }
        }
        XCTAssertTrue(embedding)
        let talk = Task { try await door.chat(chat.id, stream: true) }
        let reply = try await batch.value
        let answer = try await talk.value

        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual((reply.json?["data"] as? [Any])?.count, 500, "the batch lost inputs")
        XCTAssertEqual(answer.status, 200)
        XCTAssertTrue(answer.hasDone, answer.text)
        let tail = Array(world.events.dropFirst(before))
        let doneE = try XCTUnwrap(tail.firstIndex { $0 == "done \(oid(e))" })
        let requestChat = try XCTUnwrap(tail.firstIndex { $0.hasPrefix("request \(oid(chat)) chat") })
        XCTAssertLessThan(doneE, requestChat, "the chat reached oMLX while the batch was running: \(tail)")
        XCTAssertTrue(tail.contains("done \(oid(chat))"))
    }

    // MARK: The context cap

    /// A prompt over the cap mlx-bar set is refused by oMLX, rather than
    /// growing past the reservation.
    func testAPromptOverTheCapIsRefusedByOmlx() async throws {
        let m = try world.model()
        let (door, c) = try await open([m])
        let ok = try await door.chat(m.id, stream: false)
        XCTAssertEqual(ok.status, 200)
        let residentCap = await c.core.snapshot.resident.first?.contextCap
        let cap = try XCTUnwrap(residentCap)
        let long = Array(repeating: "word", count: cap + 10).joined(separator: " ")
        let refused = try await door.chat(m.id, stream: true, text: long)
        XCTAssertEqual(refused.status, 400, refused.text)
        XCTAssertTrue(refused.text.contains("max_context_window"), refused.text)
        XCTAssertEqual(world.events("too-long", oid(m)).count, 1)
        let within = try await door.chat(m.id, stream: false, text: Array(repeating: "word", count: cap - 10).joined(separator: " "))
        XCTAssertEqual(within.status, 200)
    }

    // MARK: Sources

    /// Folders that change while an answer runs: the restart waits for it,
    /// nothing is aborted, and the next model loads on the new folders.
    func testASourcesChangeWaitsForTheRunningAnswer() async throws {
        try world.behave(["chunk_delay": 0.1, "pieces": 20])
        let a = try world.model(in: world.sourceA), b = try world.model(in: world.sourceB)
        let (door, c) = try await open([a, b])
        let warm = try await door.chat(a.id, stream: false)
        XCTAssertEqual(warm.status, 200)

        let streaming = Box(false)
        let chatA = Task { try await door.chat(a.id, stream: true, onFirstByte: { streaming.value = true }) }
        let started = await ServingTestSupport.waitFor(10) { streaming.value }
        XCTAssertTrue(started)
        world.folders.value = OmlxFolders(modelDirs: [world.ownModels, world.sourceA, world.sourceB], hfCache: nil)
        let chatB = try await door.chat(b.id, stream: false)
        let answerA = try await chatA.value

        XCTAssertTrue(answerA.hasDone, "the restart cut off the running answer: \(answerA.text)")
        XCTAssertEqual(chatB.status, 200, chatB.text)
        XCTAssertTrue(world.events("abort").isEmpty)
        XCTAssertEqual(world.starts.count, 2)
        let doneA = try XCTUnwrap(world.events.lastIndex { $0 == "done \(oid(a))" })
        let restart = try XCTUnwrap(world.events.lastIndex { $0.hasPrefix("start ") })
        XCTAssertLessThan(doneA, restart, "oMLX restarted while an answer was running")
        let ids = await c.core.snapshot.resident.map(\.id)
        XCTAssertEqual(ids, [b.id])
    }

    // MARK: R15 on oMLX

    /// oMLX going silent mid-answer: an in-stream error, oMLX is stopped,
    /// and its models leave the ledger.
    func testAStallOnOmlxEndsWithAnErrorAndStopsIt() async throws {
        let m = try world.model(), other = try world.model(embedding: true)
        let (door, c) = try await open([m, other], limits: UpstreamCall.Limits(firstData: .seconds(10), betweenData: .seconds(2)))
        _ = try await door.embeddings(["model": other.id, "input": "x"])
        try world.behave(["stall": true])
        let start = ContinuousClock.now
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
        XCTAssertEqual(chat.status, 200)
        XCTAssertEqual(chat.streamErrors.count, 1, chat.text)
        XCTAssertEqual(chat.streamErrors.first?["type"] as? String, "timeout")
        XCTAssertFalse(chat.hasDone)
        let stopped = await ServingTestSupport.waitFor(15) { await !c.omlx.isRunning && self.world.enginePIDs.isEmpty }
        XCTAssertTrue(stopped, "the stalled oMLX was left running")
        let resident = await c.core.snapshot.resident
        XCTAssertTrue(resident.isEmpty, "\(resident)")

        // The next request starts it again.
        try world.behave([:])
        let next = try await door.chat(m.id, stream: false)
        XCTAssertEqual(next.status, 200)
        XCTAssertEqual(world.starts.count, 2)
    }

    // MARK: R9 on oMLX

    /// Neither a chat's text nor an embedding's input reaches any log, and
    /// neither does oMLX's key.
    func testRequestTextNeverReachesALog() async throws {
        let m = try world.model(), e = try world.model(embedding: true)
        let (door, _) = try await open([m, e])
        let marker = "okapi-quince-\(UUID().uuidString)"
        _ = try await door.chat(m.id, stream: true, text: marker)
        _ = try await door.chat(m.id, stream: false, text: marker)
        _ = try await door.embeddings(["model": e.id, "input": [marker, marker + " again"], "encoding_format": "base64"])
        _ = try await door.embeddings(["model": e.id, "input": marker])
        try await Task.sleep(for: .milliseconds(500))
        let logs = world.logs
        let text = world.optiq.logText
        XCTAssertTrue(text.contains("model=\(e.id)"), "the request log is missing")
        XCTAssertTrue(text.contains("fake omlx serving"), "oMLX's log is missing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logs.appendingPathComponent("omlx.log").path))
        XCTAssertFalse(text.contains(marker), "a request's text reached a log")
        XCTAssertFalse(text.contains(world.key.value), "oMLX's key reached a log")
        let events = world.events.joined(separator: "\n")
        XCTAssertFalse(events.contains(marker))
    }

    // MARK: Clients that leave, on oMLX

    /// oMLX keeps computing after a client disconnects, so mlx-bar holds
    /// oMLX's lease until oMLX has finished: the next oMLX request doesn't
    /// reach oMLX before the abandoned one is done, mid-embedding or
    /// mid-stream.
    func testAClientThatLeavesHoldsOmlxsLeaseUntilOmlxFinishes() async throws {
        try world.behave(["embed_delay": 2, "chunk_delay": 0.1, "pieces": 20])
        let e = try world.model(embedding: true), chat = try world.model()
        let (door, _) = try await open([e, chat])
        _ = try await door.embeddings(["model": e.id, "input": "warm"])
        _ = try await door.chat(chat.id, stream: false)

        // Mid-embedding.
        var before = world.events.count
        let leaving = Task {
            try await ServingTestSupport.session.data(for: door.request(
                "v1/embeddings", body: try JSONSerialization.data(withJSONObject: ["model": e.id, "input": ["a", "b"]])))
        }
        var sent = await ServingTestSupport.waitFor(10) {
            self.world.events.dropFirst(before).contains { $0.hasPrefix("request \(self.oid(e)) embeddings") }
        }
        XCTAssertTrue(sent)
        leaving.cancel()
        _ = await leaving.result
        let next = try await door.chat(chat.id, stream: false)
        XCTAssertEqual(next.status, 200)
        var tail = Array(world.events.dropFirst(before))
        let doneE = try XCTUnwrap(tail.firstIndex { $0 == "done \(oid(e))" }, "the abandoned batch never finished: \(tail)")
        let nextChat = try XCTUnwrap(tail.firstIndex { $0.hasPrefix("request \(oid(chat)) chat") })
        XCTAssertLessThan(doneE, nextChat, "the next request reached oMLX while the abandoned batch was running: \(tail)")

        // Mid-stream.
        before = world.events.count
        let got = Box(0)
        let reader = Task {
            let (bytes, _) = try await ServingTestSupport.session.bytes(for: door.request(
                "v1/chat/completions", body: RunningDoor.chatBody(chat.id, stream: true)))
            for try await _ in bytes { got.value += 1 }
        }
        sent = await ServingTestSupport.waitFor(10) { got.value > 50 }
        XCTAssertTrue(sent)
        reader.cancel()
        _ = await reader.result
        let afterStream = try await door.embeddings(["model": e.id, "input": "next"])
        XCTAssertEqual(afterStream.status, 200)
        tail = Array(world.events.dropFirst(before))
        // Drained, not cut: oMLX finished the answer for a client that left.
        let streamEnd = try XCTUnwrap(tail.firstIndex { $0 == "done \(oid(chat))" },
                                      "the abandoned stream wasn't drained: \(tail)")
        let nextEmbed = try XCTUnwrap(tail.firstIndex { $0.hasPrefix("request \(oid(e)) embeddings") })
        XCTAssertLessThan(streamEnd, nextEmbed, "the next request reached oMLX while the abandoned stream was running: \(tail)")
        XCTAssertTrue(world.events("abort").isEmpty)
    }

    // MARK: An error after 200

    /// oMLX can commit 200 and then send an error object: that's a 502 to
    /// the client, not a result with no vectors, and no peak is taken.
    func testAnErrorEnvelopeAfter200IsA502() async throws {
        let e = try world.model(embedding: true)
        let (door, c) = try await open([e])
        try world.behave(["error_envelope": true])
        let reply = try await door.embeddings(["model": e.id, "input": (0..<500).map { "c\($0)" }])
        XCTAssertEqual(reply.status, 502, String(decoding: reply.body, as: UTF8.self))
        XCTAssertEqual(reply.body, try XCTUnwrap(world.sent.last), "the error body was changed")
        XCTAssertNotNil(reply.json?["error"])
        try world.behave([:])
        let ok = try await door.embeddings(["model": e.id, "input": "fine"])
        XCTAssertEqual(ok.status, 200, "the lease wasn't released")
        _ = c
    }
}
