// SPDX-License-Identifier: Apache-2.0
//
// The Apple bridge against Apple's real model. Runs only with
// MLXBAR_LIVE_APPLE=1; otherwise it skips, saying how to run it. Once set, it's
// honest: an unavailable model fails the test rather than skipping it.
//
// Apple's model is part of macOS. It takes about 2.2 GB of wired memory while
// warm and gives it back about 10 seconds after the last answer
// (notes/apple-fm-memory.md).

import Foundation
import XCTest
@testable import MLXBarCore

final class AppleBridgeLiveTests: XCTestCase {
    func testStreamsARealAnswer() async throws {
        guard ProcessInfo.processInfo.environment["MLXBAR_LIVE_APPLE"] == "1" else {
            throw XCTSkip("live test: set MLXBAR_LIVE_APPLE=1 to stream an answer from Apple's model")
        }
        let bridge = AppleBridge()

        let availability = await bridge.availability()
        let contextSize = await bridge.contextSize()
        let maxModelLen = await bridge.maxModelLen()
        print("live apple: availability \(availability.status), language supported \(availability.supportsLanguage), variant \(availability.variant ?? "nil"), vision \(availability.vision)")
        print("live apple: context size \(contextSize.map(String.init) ?? "nil"), max_model_len \(maxModelLen.map(String.init) ?? "nil")")
        XCTAssertTrue(availability.isAvailable, availability.reason ?? "")
        let window = try XCTUnwrap(contextSize, "Apple reported no context size")
        XCTAssertEqual(maxModelLen, window - AppleBridge.outputReserve)

        // AnythingLLM's streamed shape, with no max_tokens.
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "apple/foundation",
            "messages": [
                ["role": "system", "content": "You are a helpful assistant. Answer briefly."],
                ["role": "user", "content": "In two sentences, what is a menu-bar app on a Mac?"],
            ],
            "temperature": 0.7,
            "stream": true,
            "stream_options": ["include_usage": true],
        ] as [String: Any])

        let start = ContinuousClock.now
        let response = try await bridge.respond(to: body)
        let firstDelta = ContinuousClock.now - start
        guard case .stream(let stream) = response else { return XCTFail("expected a stream") }
        var sse = Data()
        var events = 0
        for try await chunk in stream {
            sse.append(chunk)
            events += 1
        }
        let total = ContinuousClock.now - start
        let text = String(decoding: sse, as: UTF8.self)
        XCTAssertTrue(text.hasSuffix("data: [DONE]\n\n"), String(text.suffix(300)))

        var answer = ""
        var usage: [String: Int] = [:]
        for event in text.components(separatedBy: "\n\n") where event.hasPrefix("data: {") {
            let object = try JSONSerialization.jsonObject(with: Data(event.dropFirst(6).utf8)) as? [String: Any]
            XCTAssertNil(object?["error"], event)
            if let u = object?["usage"] as? [String: Int] { usage = u }
            if let delta = ((object?["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])?["content"] as? String {
                answer += delta
            }
        }
        XCTAssertFalse(answer.isEmpty)
        XCTAssertGreaterThan(usage["completion_tokens"] ?? 0, 0)
        print("live apple: first delta after \(firstDelta), whole answer \(total), \(events) SSE writes, usage \(usage)")
        print("live apple: answer: \(answer)")
    }
}
