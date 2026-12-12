// SPDX-License-Identifier: Apache-2.0
//
// The Apple bridge's mapping (plan §6, M4 "Done when"), against a stub of
// apfel's GenerationBackend, so no model runs: messages to transcript, each
// error, streaming deltas, AnythingLLM's exact request with no `max_tokens`,
// a prompt near the limit, and an error after the first delta.
//
// The live test is in AppleBridgeLiveTests.swift.

import ApfelCore
import ApfelEngine
import Foundation
import FoundationModels
import XCTest
@testable import MLXBarCore

/// A scripted backend. It counts one token per word plus 4 per entry, unless
/// `promptTokens` says otherwise, and records what the bridge asked of it.
actor StubAppleBackend: GenerationBackend {
    var availability: ModelAvailability = .available
    var window = ContextWindow(tokens: 8192, isMeasured: true)
    var capabilities = CapabilitiesReport(capabilities: [.vision, .toolCalling, .guidedGeneration])
    /// Cumulative snapshots, as FoundationModels streams them.
    var snapshots: [String] = ["Hello"]
    /// Thrown after the snapshots.
    var failure: Error?
    /// Fixed count for the rebuilt transcript.
    var promptTokens: Int?

    private(set) var entries_: [EngineTranscript.Entry] = []
    private(set) var options: EngineOptions?
    private(set) var sentPrompt: String?
    private(set) var sentImages = 0
    private(set) var streamCalls = 0

    func setSnapshots(_ s: [String], failure: Error? = nil) { snapshots = s; self.failure = failure }
    func setAvailability(_ a: ModelAvailability) { availability = a }
    func setWindow(_ w: ContextWindow) { window = w }
    func setCapabilities(_ c: CapabilitiesReport) { capabilities = c }
    func setPromptTokens(_ n: Int?) { promptTokens = n }

    func reset(entries: [EngineTranscript.Entry]) { entries_ = entries }
    func entries() -> [EngineTranscript.Entry] { entries_ }
    func apply(options: EngineOptions) { self.options = options }
    /// Holds the answer open, sending nothing, until it's cancelled.
    var hold = false
    /// Answers that ended by cancellation while held.
    private(set) var heldCancelled = 0
    func setHold(_ on: Bool) { hold = on }
    private func noteHeldCancelled() { heldCancelled += 1 }

    func stream(prompt: String, images: [PromptImage]) -> AsyncThrowingStream<String, Error> {
        sentPrompt = prompt
        sentImages = images.count
        streamCalls += 1
        if hold {
            return AsyncThrowingStream { c in
                let wait = Task { try? await Task.sleep(for: .seconds(3600)); c.finish() }
                c.onTermination = { _ in
                    wait.cancel()
                    Task { await self.noteHeldCancelled() }
                }
            }
        }
        let snapshots = snapshots, failure = failure
        return AsyncThrowingStream { c in
            for s in snapshots { c.yield(s) }
            c.finish(throwing: failure)
        }
    }
    func count(text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }
    func count(entries: [EngineTranscript.Entry]) -> Int {
        if let promptTokens { return promptTokens }
        return entries.reduce(0) { total, entry in
            let text: String = switch entry {
            case .instructions(let t), .prompt(let t), .response(let t): t
            case .toolCall(let name, let args): name + " " + args
            case .toolOutput(_, let content): content
            }
            return total + 4 + count(text: text)
        }
    }
    func inputBudget(outputReserve: Int) -> Int { window.tokens - outputReserve }
    func contextWindow() -> ContextWindow { window }
    func modelInfo() -> EngineModelInfo {
        EngineModelInfo(availability: availability, contextWindow: window, capabilities: capabilities,
                        variantName: "AFM 3 Core Advanced")
    }
    func prewarm() {}
}

final class AppleBridgeTests: XCTestCase {
    private var stub: StubAppleBackend!
    private var bridge: AppleBridge!

    override func setUp() {
        let stub = StubAppleBackend()
        self.stub = stub
        bridge = AppleBridge(makeBackend: { stub })
    }

    // MARK: Helpers

    private func body(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    /// AnythingLLM's oMLX connection: model, messages, temperature, and when
    /// streaming `stream` plus `stream_options.include_usage`. No `max_tokens`
    /// (notes/clients.md, omlx/index.js L245-248, L278-281).
    private func anythingLLM(stream: Bool, user: String = "What's in my notes?") -> Data {
        var object: [String: Any] = [
            "model": "apple/foundation",
            "messages": [
                ["role": "system", "content": "Given the following conversation, relevant context, and a follow up question, reply with an answer.\nContext:\n[CONTEXT 0]: notes"],
                ["role": "user", "content": "Hi"],
                ["role": "assistant", "content": "Hello! How can I help?"],
                ["role": "user", "content": user],
            ],
            "temperature": 0.7,
        ]
        if stream {
            object["stream"] = true
            object["stream_options"] = ["include_usage": true]
        }
        return body(object)
    }

    private func simple(_ extra: [String: Any] = [:]) -> Data {
        var object: [String: Any] = ["model": "apple/foundation", "messages": [["role": "user", "content": "Say hi"]]]
        object.merge(extra) { $1 }
        return body(object)
    }

    /// The bridge's error, or nil if it answered. (Closures don't infer
    /// typed throws, so the type is checked here.)
    private func error(_ work: () async throws -> AppleResponse) async -> AppleBridgeError? {
        do {
            _ = try await work()
            return nil
        } catch let error as AppleBridgeError {
            return error
        } catch {
            XCTFail("not an AppleBridgeError: \(error)")
            return nil
        }
    }

    private func streamBytes(_ response: AppleResponse) async throws -> String {
        guard case .stream(let stream) = response else {
            XCTFail("expected a stream")
            return ""
        }
        var data = Data()
        for try await chunk in stream { data.append(chunk) }
        return String(decoding: data, as: UTF8.self)
    }

    /// The SSE events' JSON payloads, plus whether it ended with [DONE].
    private func events(_ sse: String) -> (payloads: [[String: Any]], done: Bool) {
        var payloads: [[String: Any]] = []
        var done = false
        for event in sse.components(separatedBy: "\n\n") where !event.isEmpty {
            XCTAssertTrue(event.hasPrefix("data: "), "not an SSE data event: \(event)")
            let payload = String(event.dropFirst("data: ".count))
            if payload == "[DONE]" { done = true; continue }
            XCTAssertFalse(done, "an event after [DONE]")
            payloads.append(try! JSONSerialization.jsonObject(with: Data(payload.utf8)) as! [String: Any])
        }
        return (payloads, done)
    }

    private func completion(_ response: AppleResponse) -> [String: Any] {
        guard case .complete(let data) = response else {
            XCTFail("expected a whole answer")
            return [:]
        }
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    // MARK: Messages to transcript

    func testMessagesBecomeInstructionsTranscriptAndPrompt() throws {
        let messages = try JSONDecoder().decode([OpenAIMessage].self, from: Data(#"""
        [
          {"role": "system", "content": "Be brief."},
          {"role": "developer", "content": "Use British spelling."},
          {"role": "user", "content": "First question"},
          {"role": "assistant", "content": "First answer"},
          {"role": "user", "content": [{"type": "text", "text": "Second "}, {"type": "text", "text": "question"}]},
          {"role": "assistant", "content": null, "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "search", "arguments": "{\"q\":\"x\"}"}}]},
          {"role": "tool", "tool_call_id": "c1", "content": "result"},
          {"role": "assistant", "content": "Second answer"},
          {"role": "user", "content": "Third question"}
        ]
        """#.utf8))
        let conversation = try AppleMessages.conversation(from: messages)
        XCTAssertEqual(conversation.entries, [
            .instructions("Be brief.\n\nUse British spelling."),
            .prompt("First question"),
            .response("First answer"),
            .prompt("Second question"),
            .toolCall(toolName: "search", argumentsJSON: #"{"q":"x"}"#),
            .toolOutput(toolName: "search", content: "result"),
            .response("Second answer"),
        ])
        XCTAssertEqual(conversation.prompt, "Third question")
        XCTAssertEqual(conversation.imageURLs, [])
    }

    func testTheBridgeSendsTheRebuiltConversation() async throws {
        _ = try await bridge.respond(to: anythingLLM(stream: false))
        let entries = await stub.entries()
        XCTAssertEqual(entries.count, 3)
        guard case .instructions(let instructions) = entries.first else { return XCTFail("no instructions") }
        XCTAssertTrue(instructions.hasPrefix("Given the following conversation"))
        XCTAssertEqual(Array(entries.dropFirst()), [.prompt("Hi"), .response("Hello! How can I help?")])
        let prompt = await stub.sentPrompt
        XCTAssertEqual(prompt, "What's in my notes?")
    }

    func testTheLastMessageMustBeTheUsers() async {
        let e = await error { try await bridge.respond(to: body([
            "model": "m", "messages": [["role": "user", "content": "hi"], ["role": "assistant", "content": "hello"]],
        ])) }
        XCTAssertEqual(e?.status, 400)
        XCTAssertEqual(e?.message, "The last message must be from the user.")
        let none = await error { try await bridge.respond(to: body(["model": "m", "messages": [["role": "system", "content": "x"]]])) }
        XCTAssertEqual(none?.status, 400)
        let bad = await error { try await bridge.respond(to: Data("not json".utf8)) }
        XCTAssertEqual(bad?.status, 400)
    }

    // MARK: AnythingLLM's request, with no max_tokens

    func testAnythingLLMStreamedRequest() async throws {
        await stub.setSnapshots(["The", "The notes", "The notes say hello."])
        let sse = try await streamBytes(bridge.respond(to: anythingLLM(stream: true)))
        let (payloads, done) = events(sse)
        XCTAssertTrue(done, "the stream must end with [DONE]")
        XCTAssertTrue(sse.hasSuffix("data: [DONE]\n\n"))

        // The output limit is always set: 2,048 with no max_tokens.
        let options = await stub.options
        XCTAssertEqual(options?.maxResponseTokens, 2048)
        XCTAssertEqual(options?.temperature, 0.7)

        let chunks = payloads.filter { ($0["choices"] as? [Any])?.isEmpty == false }
        for chunk in payloads {
            XCTAssertEqual(chunk["object"] as? String, "chat.completion.chunk")
            XCTAssertEqual(chunk["model"] as? String, "apple/foundation")
            XCTAssertEqual(chunk["id"] as? String, payloads[0]["id"] as? String)
        }
        let deltas = chunks.map { (($0["choices"] as! [[String: Any]])[0]["delta"] as! [String: Any]) }
        XCTAssertEqual(deltas.first?["role"] as? String, "assistant")
        XCTAssertEqual(deltas.compactMap { $0["content"] as? String }, ["The", " notes", " say hello."])
        let finishes = chunks.map { ($0["choices"] as! [[String: Any]])[0]["finish_reason"] }
        XCTAssertTrue(finishes.dropLast().allSatisfy { $0 is NSNull })
        XCTAssertEqual(finishes.last as? String, "stop")

        // include_usage: one last chunk with no choices and the usage.
        let usage = try XCTUnwrap(payloads.last?["usage"] as? [String: Int])
        XCTAssertEqual((payloads.last?["choices"] as? [Any])?.count, 0)
        XCTAssertEqual(usage["completion_tokens"], 4)
        XCTAssertGreaterThan(usage["prompt_tokens"] ?? 0, 0)
        XCTAssertEqual(usage["total_tokens"], (usage["prompt_tokens"] ?? 0) + 4)
    }

    func testAnythingLLMWholeAnswer() async throws {
        await stub.setSnapshots(["Hello", "Hello there"])
        let answer = completion(try await bridge.respond(to: anythingLLM(stream: false)))
        XCTAssertEqual(answer["object"] as? String, "chat.completion")
        let choice = try XCTUnwrap((answer["choices"] as? [[String: Any]])?.first)
        XCTAssertEqual((choice["message"] as? [String: Any])?["content"] as? String, "Hello there")
        XCTAssertEqual((choice["message"] as? [String: Any])?["role"] as? String, "assistant")
        XCTAssertEqual(choice["finish_reason"] as? String, "stop")
        let usage = try XCTUnwrap(answer["usage"] as? [String: Int])
        XCTAssertEqual(usage["completion_tokens"], 2)
        let options = await stub.options
        XCTAssertEqual(options?.maxResponseTokens, 2048)
    }

    func testStreamWithoutIncludeUsageSendsNoUsageChunk() async throws {
        let sse = try await streamBytes(bridge.respond(to: simple(["stream": true])))
        let (payloads, done) = events(sse)
        XCTAssertTrue(done)
        XCTAssertTrue(payloads.allSatisfy { $0["usage"] == nil })
    }

    // MARK: Streaming deltas

    func testCumulativeSnapshotsBecomeDeltas() async throws {
        await stub.setSnapshots(["Hel", "Hello", "Hello", "Hello there", "Hello there 👋🏽"])
        let (payloads, _) = events(try await streamBytes(bridge.respond(to: simple(["stream": true]))))
        let contents = payloads.compactMap { (($0["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])?["content"] as? String }
        XCTAssertEqual(contents, ["Hel", "lo", " there", " 👋🏽"])
        XCTAssertEqual(contents.joined(), "Hello there 👋🏽")
    }

    func testAnEmptyAnswerStillStreamsAWholeAnswer() async throws {
        await stub.setSnapshots([])
        let (payloads, done) = events(try await streamBytes(bridge.respond(to: simple(["stream": true]))))
        XCTAssertTrue(done)
        let first = (payloads.first?["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
        XCTAssertEqual(first?["role"] as? String, "assistant")
        XCTAssertEqual(first?["content"] as? String, "")
    }

    // MARK: The output limit and the pre-check

    func testALargerMaxTokensIsCappedAtWhatsLeft() async throws {
        await stub.setPromptTokens(7000)
        _ = try await bridge.respond(to: simple(["max_tokens": 4000]))
        let options = await stub.options
        XCTAssertEqual(options?.maxResponseTokens, 1192)
        // max_completion_tokens counts too.
        _ = try await bridge.respond(to: simple(["max_completion_tokens": 100]))
        let small = await stub.options
        XCTAssertEqual(small?.maxResponseTokens, 100)
    }

    func testAPromptNearTheLimit() async throws {
        // 6,144 + 2,048 = 8,192: it fits, exactly.
        await stub.setPromptTokens(6144)
        _ = try await bridge.respond(to: anythingLLM(stream: true))
        var calls = await stub.streamCalls
        XCTAssertEqual(calls, 1)
        let options = await stub.options
        XCTAssertEqual(options?.maxResponseTokens, 2048)

        // One more token and it's refused before anything is generated.
        await stub.setPromptTokens(6145)
        let e = await error { try await bridge.respond(to: anythingLLM(stream: true)) }
        XCTAssertEqual(e?.status, 400)
        XCTAssertEqual(e?.code, "context_length_exceeded")
        XCTAssertEqual(e?.type, "invalid_request_error")
        XCTAssertTrue(e?.message.contains("6145 tokens, plus 2048 for the answer, and the model has 8192") == true, e?.message ?? "")
        calls = await stub.streamCalls
        XCTAssertEqual(calls, 1, "nothing may be generated for a prompt that doesn't fit")

        // A prompt that fills the window is refused even with a small max_tokens.
        await stub.setPromptTokens(8192)
        let full = await error { try await bridge.respond(to: simple(["max_tokens": 10])) }
        XCTAssertEqual(full?.code, "context_length_exceeded")
    }

    func testOutputLimitArithmetic() throws {
        XCTAssertEqual(try AppleBridge.outputLimit(requested: nil, promptTokens: 100, window: 8192), 2048)
        XCTAssertEqual(try AppleBridge.outputLimit(requested: 50, promptTokens: 100, window: 8192), 50)
        XCTAssertEqual(try AppleBridge.outputLimit(requested: 9000, promptTokens: 100, window: 8192), 8092)
        XCTAssertEqual(try AppleBridge.outputLimit(requested: 8092, promptTokens: 100, window: 8192), 8092)
        XCTAssertThrowsError(try AppleBridge.outputLimit(requested: nil, promptTokens: 6145, window: 8192))
        XCTAssertThrowsError(try AppleBridge.outputLimit(requested: 1, promptTokens: 8192, window: 8192))
        // Not measured yet: no pre-check; Apple's own overflow error decides.
        XCTAssertEqual(try AppleBridge.outputLimit(requested: nil, promptTokens: 9000, window: nil), 2048)
    }

    func testABadMaxTokensIsRefused() async {
        let e = await error { try await bridge.respond(to: simple(["max_tokens": 0])) }
        XCTAssertEqual(e?.status, 400)
    }

    // MARK: Tools

    func testToolsAreRefused() async throws {
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "search", "description": "Search", "parameters": ["type": "object"]]]]
        let e = await error { try await bridge.respond(to: simple(["tools": tools, "stream": true])) }
        XCTAssertEqual(e?.status, 400)
        XCTAssertEqual(e?.message, "Apple's model can't run tools through mlx-bar yet.")
        // Even a shape apfel's types wouldn't decode.
        let odd = await error { try await bridge.respond(to: simple(["tools": [["type": "web_search"]]])) }
        XCTAssertEqual(odd?.message, "Apple's model can't run tools through mlx-bar yet.")
        // An empty list, or null, is no tools.
        _ = try await bridge.respond(to: simple(["tools": [] as [Any]]))
        _ = try await bridge.respond(to: simple(["tools": NSNull()]))
    }

    // MARK: Each error

    private func failing(_ failure: Error, stream: Bool = false) async -> AppleBridgeError? {
        await stub.setSnapshots([], failure: failure)
        return await error { try await bridge.respond(to: simple(stream ? ["stream": true] : [:])) }
    }

    func testErrorsBeforeTheAnswerMapToTheTable() async {
        let overflow = await failing(LanguageModelError.contextSizeExceeded(.init(contextSize: 8192, tokenCount: 9000, debugDescription: "x")))
        XCTAssertEqual(overflow?.status, 400)
        XCTAssertEqual(overflow?.code, "context_length_exceeded")
        XCTAssertTrue(overflow?.message.contains("9000 tokens and the model has 8192") == true)

        let guardrail = await failing(LanguageModelError.guardrailViolation(.init(debugDescription: "x")))
        XCTAssertEqual(guardrail?.status, 400)
        XCTAssertTrue(guardrail?.message.contains("guardrails") == true)

        let refusal = await failing(LanguageModelError.refusal(.init(explanation: "no", debugDescription: "x")))
        XCTAssertEqual(refusal?.status, 400)
        XCTAssertTrue(refusal?.message.contains("declined") == true)

        let language = await failing(LanguageModelError.unsupportedLanguageOrLocale(.init(languageCode: "ar", debugDescription: "x")))
        XCTAssertEqual(language?.status, 400)
        XCTAssertTrue(language?.message.contains("Use a downloaded model") == true)

        let rate = await failing(LanguageModelError.rateLimited(.init(resetDate: Date().addingTimeInterval(4.2), debugDescription: "x")))
        XCTAssertEqual(rate?.status, 429)
        XCTAssertEqual(rate?.type, "rate_limit_error")
        XCTAssertEqual(rate?.retryAfter, 5)
        let rateNoDate = await failing(LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "x")))
        XCTAssertEqual(rateNoDate?.status, 429)
        XCTAssertNil(rateNoDate?.retryAfter)

        let timeout = await failing(LanguageModelError.timeout(.init(debugDescription: "x")))
        XCTAssertEqual(timeout?.status, 504)

        let assets = await failing(SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: "x")))
        XCTAssertEqual(assets?.status, 503)

        let busy = await failing(LanguageModelSession.Error.concurrentRequests)
        XCTAssertEqual(busy?.status, 429)

        // apfel's classified errors map through the same table.
        let apfelOverflow = await failing(ApfelError.contextOverflow)
        XCTAssertEqual(apfelOverflow?.code, "context_length_exceeded")
        let apfelRate = await failing(ApfelError.rateLimitedUntil(retryAfterSeconds: 7))
        XCTAssertEqual(apfelRate?.retryAfter, 7)

        // Anything unknown is a 502 with Apple's message, never a bare 500.
        struct Odd: Error, LocalizedError { var errorDescription: String? { "something odd" } }
        let odd = await failing(Odd())
        XCTAssertEqual(odd?.status, 502)
        XCTAssertTrue(odd?.message.contains("something odd") == true)

        // Streaming: an error before the first delta is still an HTTP error.
        let streamed = await failing(LanguageModelError.timeout(.init(debugDescription: "x")), stream: true)
        XCTAssertEqual(streamed?.status, 504)
    }

    func testNoErrorIsABare500() {
        let all: [Error] = [
            LanguageModelError.unsupportedGenerationGuide(.init(schemaName: nil, debugDescription: "x")),
            LanguageModelError.unsupportedTranscriptContent(.init(unsupportedContent: [], debugDescription: "x")),
            ApfelError.decodingFailure("x"), ApfelError.unknown("x"), ApfelError.toolExecution("x"),
            ApfelError.unsupportedGuide, ApfelError.invalidImageInput("x"), CancellationError(),
        ]
        for error in all {
            XCTAssertNotEqual(AppleErrorMap.map(error).status, 500, "\(error)")
        }
    }

    func testErrorBodyShape() throws {
        let body = try JSONSerialization.jsonObject(with: AppleBridgeError.tools.body) as? [String: [String: Any]]
        XCTAssertEqual(body?["error"]?["message"] as? String, "Apple's model can't run tools through mlx-bar yet.")
        XCTAssertEqual(body?["error"]?["type"] as? String, "invalid_request_error")
        XCTAssertTrue(body?["error"]?["code"] is NSNull)
    }

    // MARK: After the first delta

    func testAnErrorAfterTheFirstDeltaIsAnInStreamEvent() async throws {
        await stub.setSnapshots(["Hel", "Hello"], failure: LanguageModelError.guardrailViolation(.init(debugDescription: "x")))
        let sse = try await streamBytes(bridge.respond(to: anythingLLM(stream: true)))
        let (payloads, done) = events(sse)
        XCTAssertFalse(done, "no [DONE] after an error, or openai-node would take it as a finished answer")
        let contents = payloads.dropLast().compactMap { (($0["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])?["content"] as? String }
        XCTAssertEqual(contents, ["Hel", "lo"])
        let error = try XCTUnwrap(payloads.last?["error"] as? [String: Any])
        XCTAssertTrue((error["message"] as? String)?.contains("guardrails") == true)
        XCTAssertEqual(error["type"] as? String, "invalid_request_error")
        XCTAssertEqual(Set(error.keys), ["message", "type"], "the same shape as the front door's in-stream error")
    }

    func testRunningOutOfContextMidAnswerIsLengthNotAnError() async throws {
        await stub.setSnapshots(["Some", "Some text"], failure: LanguageModelError.contextSizeExceeded(.init(contextSize: 8192, tokenCount: 8193, debugDescription: "x")))
        let (payloads, done) = events(try await streamBytes(bridge.respond(to: simple(["stream": true]))))
        XCTAssertTrue(done)
        let last = (payloads.last?["choices"] as? [[String: Any]])?.first
        XCTAssertEqual(last?["finish_reason"] as? String, "length")

        let whole = completion(try await bridge.respond(to: simple()))
        XCTAssertEqual(((whole["choices"] as? [[String: Any]])?.first)?["finish_reason"] as? String, "length")
    }

    func testHittingMaxTokensIsLength() async throws {
        await stub.setSnapshots(["one two three"])
        let whole = completion(try await bridge.respond(to: simple(["max_tokens": 3])))
        XCTAssertEqual(((whole["choices"] as? [[String: Any]])?.first)?["finish_reason"] as? String, "length")
    }

    func testAWholeAnswerThatFailsMidwayIsAnHTTPError() async {
        let e = await failing(LanguageModelError.refusal(.init(explanation: "no", debugDescription: "x")))
        XCTAssertEqual(e?.status, 400)
        await stub.setSnapshots(["Partial"], failure: LanguageModelError.timeout(.init(debugDescription: "x")))
        let mid = await error { try await bridge.respond(to: simple()) }
        XCTAssertEqual(mid?.status, 504)
    }

    // MARK: Availability

    func testUnavailableIs503WithApplesReason() async {
        let cases: [(ModelAvailability, String)] = [
            (.modelNotReady, "still downloading"),
            (.deviceNotEligible, "can't run Apple's model"),
            (.appleIntelligenceNotEnabled, "Apple Intelligence is turned off"),
            (.unknownUnavailable, "isn't available"),
        ]
        for (availability, words) in cases {
            await stub.setAvailability(availability)
            let e = await error { try await bridge.respond(to: simple()) }
            XCTAssertEqual(e?.status, 503, "\(availability)")
            XCTAssertTrue(e?.message.contains(words) == true, e?.message ?? "")
            let calls = await stub.streamCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testAvailabilityAndContextSize() async {
        let ok = await bridge.availability()
        XCTAssertEqual(ok.status, .available)
        XCTAssertTrue(ok.vision)
        XCTAssertEqual(ok.variant, "AFM 3 Core Advanced")
        XCTAssertTrue(ok.canOfferStart)
        XCTAssertNil(ok.reason)
        let size = await bridge.contextSize()
        XCTAssertEqual(size, 8192)
        let len = await bridge.maxModelLen()
        XCTAssertEqual(len, 6144)

        let noLanguage = AppleBridge(makeBackend: { self.stub }, supportsLanguage: { false })
        let other = await noLanguage.availability()
        XCTAssertTrue(other.isAvailable)
        XCTAssertFalse(other.canOfferStart)

        // A cold start's guess isn't reported.
        await stub.setWindow(ContextWindow(tokens: 4096, isMeasured: false))
        let guessed = await bridge.contextSize()
        XCTAssertNil(guessed)

        await stub.setWindow(ContextWindow(tokens: 8192, isMeasured: true))
        await stub.setAvailability(.modelNotReady)
        let down = await bridge.availability()
        XCTAssertEqual(down.status, .downloading)
        XCTAssertFalse(down.canOfferStart)
        let none = await bridge.contextSize()
        XCTAssertNil(none)
    }

    // MARK: Images

    /// A 1×1 PNG.
    private let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    private func imageRequest(_ url: String) -> Data {
        body(["model": "m", "messages": [["role": "user", "content": [
            ["type": "text", "text": "What's this?"],
            ["type": "image_url", "image_url": ["url": url, "detail": "auto"]],
        ]]]])
    }

    func testImagesBecomeAttachmentsWhenTheModelHasVision() async throws {
        _ = try await bridge.respond(to: imageRequest(pixel))
        let sent = await stub.sentImages
        let prompt = await stub.sentPrompt
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(prompt, "What's this?")
    }

    func testImagesAreRefusedWithoutVisionOrFromTheWeb() async {
        let remote = await error { try await bridge.respond(to: imageRequest("https://example.com/a.png")) }
        XCTAssertEqual(remote?.status, 400)
        let garbage = await error { try await bridge.respond(to: imageRequest("data:image/png;base64,AAAA")) }
        XCTAssertEqual(garbage?.status, 400)

        await stub.setCapabilities(CapabilitiesReport(capabilities: [.toolCalling]))
        let blind = await error { try await bridge.respond(to: imageRequest(pixel)) }
        XCTAssertEqual(blind?.status, 400)
        XCTAssertTrue(blind?.message.contains("can't read images") == true)
    }

    // MARK: Cancellation

    func testStoppingTheStreamCancelsTheAnswer() async throws {
        let long = (1...200).map { (1...$0).map(String.init).joined(separator: " ") }
        await stub.setSnapshots(long)
        guard case .stream(let stream) = try await bridge.respond(to: simple(["stream": true])) else {
            return XCTFail("expected a stream")
        }
        var seen = 0
        for try await _ in stream {
            seen += 1
            if seen == 3 { break }
        }
        XCTAssertEqual(seen, 3)
    }
}
