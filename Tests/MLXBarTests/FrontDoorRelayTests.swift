// SPDX-License-Identifier: Apache-2.0
//
// The front door against a fake optiq (plan §5, M3, "Done when"; §11 R9,
// R14, R15): the relay byte for byte, the queue, clients that leave, errors
// after the answer has started, and stalls. Starts processes, so it runs as
// its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class FrontDoorRelayTests: XCTestCase {
    var world: FakeOptiqWorld!
    var doors: [RunningDoor] = []
    var cores: [ServingCore] = []

    override func setUpWithError() throws {
        world = try FakeOptiqWorld()
    }

    override func tearDown() async throws {
        for d in doors { await d.stop() }
        for c in cores { await c.stopEverything() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func open(_ models: [ServableModel], engine: OptiqEngine? = nil, asker: ScriptedAsker = ScriptedAsker(),
                      limits: UpstreamCall.Limits? = nil) async throws -> (RunningDoor, FakeOptiqWorld.Core) {
        let c = world.core(models: models, asker: asker, engine: engine)
        cores.append(c.core)
        let door = try await RunningDoor.start(c.core, logsDir: world.logs, limits: limits.map { l in { _ in l } })
        doors.append(door)
        return (door, c)
    }

    // MARK: The relay

    /// The stream arrives exactly as the engine sent it: every event,
    /// reasoning_content and usage included, then [DONE].
    func testStreamedRelayIsByteForByte() async throws {
        let m = try world.model()
        let (door, _) = try await open([m])
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.status, 200)
        let sent = try XCTUnwrap(world.sent.last)
        XCTAssertEqual(chat.body, sent, "the relay changed the stream")
        XCTAssertTrue(chat.text.contains("reasoning_content"))
        XCTAssertTrue(chat.text.contains("\"usage\""))
        XCTAssertTrue(chat.text.hasSuffix("data: [DONE]\n\n"))
    }

    func testNonStreamingRelayIsByteForByte() async throws {
        let m = try world.model()
        let (door, _) = try await open([m])
        let chat = try await door.chat(m.id, stream: false)
        XCTAssertEqual(chat.status, 200)
        XCTAssertEqual(chat.body, try XCTUnwrap(world.sent.last))
        let message = ((chat.json?["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any]
        XCTAssertEqual(message?["reasoning_content"] as? String, "Thinking.")
    }

    // MARK: The queue

    /// A request for B while A is answering waits for A to finish: A's
    /// answer is never cut off by the swap.
    func testBWaitsForAToFinish() async throws {
        let a = try world.model(params: ["chunk_delay": 0.25, "pieces": 8])
        let b = try world.model()
        let (door, _) = try await open([a, b])
        let aStarted = Box(false)
        let aTask = Task { try await door.chat(a.id, stream: true, onFirstByte: { aStarted.value = true }) }
        let started = await ServingTestSupport.waitFor(20) { aStarted.value }
        XCTAssertTrue(started)
        let bFirst = Box<ContinuousClock.Instant?>(nil)
        let bTask = Task { try await door.chat(b.id, stream: true, onFirstByte: { bFirst.value = .now }) }
        let aChat = try await aTask.value
        let aDone = ContinuousClock.now
        let bChat = try await bTask.value

        XCTAssertEqual(aChat.status, 200)
        XCTAssertTrue(aChat.hasDone, "A was cut off")
        XCTAssertTrue(aChat.streamErrors.isEmpty)
        XCTAssertEqual(bChat.status, 200)
        XCTAssertTrue(bChat.hasDone)
        let bAt = try XCTUnwrap(bFirst.value)
        XCTAssertGreaterThan(bAt, aDone - .milliseconds(100), "B answered before A finished")
        // What the engine saw: A all the way through, then B started.
        let lines = world.events
        let aDoneAt = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("done \(a.facts.name)") })
        let bStartAt = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("start \(b.facts.name)") })
        XCTAssertLessThan(aDoneAt, bStartAt)
    }

    /// Two requests racing to load the same model load it once.
    func testTwoRequestsRacingToLoadTheSameModelLoadItOnce() async throws {
        let m = try world.model(params: ["load_delay": 1.0])
        let (door, _) = try await open([m])
        async let one = door.chat(m.id, stream: true)
        async let two = door.chat(m.id, stream: false)
        let (r1, r2) = try await (one, two)
        XCTAssertEqual(r1.status, 200)
        XCTAssertTrue(r1.hasDone)
        XCTAssertEqual(r2.status, 200)
        XCTAssertEqual(world.events("start").count, 1, "the model loaded twice")
        XCTAssertEqual(world.events("request").count, 2)
    }

    // MARK: Clients that leave

    /// A client that cancels mid-stream releases the lease and cancels the
    /// engine's request.
    func testAClientThatCancelsMidStreamReleasesAndCancelsUpstream() async throws {
        let m = try world.model(params: ["chunk_delay": 0.1, "pieces": 300])   // about 30 s
        let (door, c) = try await open([m])
        let got = Box(0)
        let reader = Task {
            let (bytes, _) = try await ServingTestSupport.session.bytes(for: door.request(
                "v1/chat/completions", body: RunningDoor.chatBody(m.id, stream: true)))
            for try await _ in bytes { got.value += 1 }
        }
        let flowing = await ServingTestSupport.waitFor(20) { got.value > 300 }
        XCTAssertTrue(flowing)
        reader.cancel()
        _ = await reader.result

        let cancelled = await ServingTestSupport.waitFor(10) { !self.world.events("client-gone", m).isEmpty }
        XCTAssertTrue(cancelled, "the engine kept generating for a client that left")
        XCTAssertTrue(world.events("done", m).isEmpty)

        // The lease is free: the next request is answered at once, not after
        // the abandoned 30-second stream.
        let start = ContinuousClock.now
        let next = try await door.chat(m.id, stream: false)
        XCTAssertEqual(next.status, 200)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        let busy = await c.core.snapshot.resident.count
        XCTAssertEqual(busy, 1)
    }

    /// A client that leaves while queued gives up its place: it's never
    /// sent to the engine, and the request behind it goes next.
    func testAClientThatLeavesWhileQueuedGivesUpItsPlace() async throws {
        let m = try world.model(params: ["chunk_delay": 0.1, "pieces": 30])   // about 3 s
        let (door, _) = try await open([m])
        let firstStarted = Box(false)
        let first = Task { try await door.chat(m.id, stream: true, onFirstByte: { firstStarted.value = true }) }
        let started = await ServingTestSupport.waitFor(20) { firstStarted.value }
        XCTAssertTrue(started)
        let leaver = Task { try await door.chat(m.id, stream: false) }
        try await Task.sleep(for: .milliseconds(400))
        leaver.cancel()
        _ = await leaver.result
        try await Task.sleep(for: .milliseconds(300))
        let third = Task { try await door.chat(m.id, stream: false) }

        let r1 = try await first.value
        let r3 = try await third.value
        XCTAssertTrue(r1.hasDone)
        XCTAssertEqual(r3.status, 200)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(world.events("request", m).count, 2, "the request whose client left was still sent to the engine")
        let log = (try? String(contentsOf: door.log.url, encoding: .utf8)) ?? ""
        XCTAssertTrue(log.contains("client left while waiting"), log)
    }

    // MARK: Errors after the answer starts

    /// One `data: {"error": …}` event, then the stream closes without
    /// [DONE], so openai-node raises instead of treating it as finished.
    func testAnErrorAfterTheFirstChunkSendsOneErrorEventWithoutDone() async throws {
        let m = try world.model("errmid")
        let (door, _) = try await open([m])
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.status, 200)
        XCTAssertTrue(chat.text.hasPrefix("data: {\"id\": \"chatcmpl-fake\""), "the first chunk wasn't relayed: \(chat.text)")
        XCTAssertEqual(chat.streamErrors.count, 1, chat.text + "\n" + world.logText)
        XCTAssertNotNil(chat.streamErrors.first?["message"] as? String)
        XCTAssertEqual(chat.streamErrors.first?["type"] as? String, "server_error")
        XCTAssertFalse(chat.hasDone)
        XCTAssertTrue(chat.text.hasSuffix("\n\n"))
        XCTAssertFalse(world.events("aborted", m).isEmpty)
    }

    /// optiq dying mid-answer (exit 3): an in-stream error, and the next
    /// request loads it again.
    func testAnEngineThatDiesMidStreamIsReloadedOnTheNextRequest() async throws {
        let m = try world.model("exit3")
        let (door, c) = try await open([m])
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.streamErrors.count, 1, chat.text)
        XCTAssertFalse(chat.hasDone)
        let recorded = await ServingTestSupport.waitFor(10) { await c.engine.status.lastExit != nil }
        XCTAssertTrue(recorded)
        let next = try await door.chat(m.id, stream: false)
        XCTAssertEqual(next.status, 200)
        XCTAssertEqual(world.events("start", m).count, 2)
    }

    // MARK: R15

    /// An engine that goes silent mid-answer: the client gets an in-stream
    /// error, and the engine is stopped.
    func testAMidStreamStallEndsWithAnErrorAndStopsTheEngine() async throws {
        let m = try world.model("stall")
        let (door, c) = try await open([m], limits: UpstreamCall.Limits(firstData: .seconds(10), betweenData: .seconds(2)))
        let start = ContinuousClock.now
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
        XCTAssertEqual(chat.status, 200)
        XCTAssertEqual(chat.streamErrors.count, 1, chat.text)
        XCTAssertEqual(chat.streamErrors.first?["type"] as? String, "timeout")
        XCTAssertFalse(chat.hasDone)
        let stopped = await ServingTestSupport.waitFor(15) { await !c.engine.isRunning && self.world.enginePIDs.isEmpty }
        XCTAssertTrue(stopped, "the stalled engine was left running")
        let resident = await c.core.snapshot.resident
        XCTAssertTrue(resident.isEmpty)
        let notice = await c.core.snapshot.lastNotice
        XCTAssertTrue(notice?.contains("stopped answering") ?? false)
    }

    /// A slow start within its limit (a long prefill) isn't mistaken for a
    /// stall.
    func testASlowFirstTokenWithinItsLimitIsNotCutOff() async throws {
        let m = try world.model("slowfirst", params: ["first_delay": 4])
        let (door, _) = try await open([m], limits: UpstreamCall.Limits(firstData: .seconds(7), betweenData: .seconds(2)))
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.status, 200)
        XCTAssertTrue(chat.streamErrors.isEmpty, chat.text)
        XCTAssertTrue(chat.hasDone)
        XCTAssertEqual(chat.body, try XCTUnwrap(world.sent.last))
    }

    /// The first-token limit grows with the prompt: 60 s plus 5 per 1,000
    /// tokens (about 4 bytes each); 120 s between chunks.
    func testStallLimitsScaleWithThePrompt() {
        let small = UpstreamCall.Limits.forPrompt(bytes: 400)
        XCTAssertEqual(small.firstData, .seconds(60))
        XCTAssertEqual(small.betweenData, .seconds(120))
        let long = UpstreamCall.Limits.forPrompt(bytes: 4 * 100_000)
        XCTAssertEqual(long.firstData, .seconds(60 + 500))
    }

    // MARK: Errors before the answer starts

    /// R14 through the front door: an engine that never comes up is a 502
    /// with its last lines.
    func testAnEngineThatNeverComesUpIs502() async throws {
        let m = try world.model("neverhealthy")
        let (door, _) = try await open([m], engine: world.engine(startupLimit: .seconds(2)))
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.status, 502)
        XCTAssertTrue(chat.errorMessage?.contains("didn't become ready within 2 seconds") ?? false, chat.text)
    }

    /// A declined load is a 503 with the reason, before anything streams.
    func testADeclinedLoadIs503WithTheReason() async throws {
        let m = try world.model()
        let (door, c) = try await open([m], asker: ScriptedAsker([.reply(LoadReply(.cancel))]))
        c.spare.value = 100_000_000
        let chat = try await door.chat(m.id, stream: true)
        XCTAssertEqual(chat.status, 503)
        XCTAssertTrue(chat.errorMessage?.contains("Other apps are using memory") ?? false, chat.text)
        XCTAssertTrue(world.events("start").isEmpty)
    }

    // MARK: R9

    /// A request's text never appears in any log, whatever happens to it.
    func testARequestsTextNeverReachesALog() async throws {
        let ok = try world.model(), broken = try world.model("errmid")
        let (door, _) = try await open([ok, broken])
        let marker = "zebra-marmalade-\(UUID().uuidString)"
        _ = try await door.chat(ok.id, stream: true, text: marker)
        _ = try await door.chat(ok.id, stream: false, text: marker)
        _ = try await door.chat(broken.id, stream: true, text: marker)
        _ = try await door.chat("nobody/nothing", stream: true, text: marker)
        try await Task.sleep(for: .milliseconds(500))
        let logs = world.logText
        XCTAssertTrue(logs.contains("model=\(ok.id)"), "the request log is missing")
        XCTAssertTrue(logs.contains("fake optiq serving"), "the engine log is missing")
        XCTAssertFalse(logs.contains(marker), "a prompt reached a log")
        XCTAssertFalse(logs.contains(world.key.value), "the engine key reached a log")
        let events = world.events.joined(separator: "\n")
        XCTAssertFalse(events.contains(marker))
    }
}
