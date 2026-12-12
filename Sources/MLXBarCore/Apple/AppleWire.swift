// SPDX-License-Identifier: Apache-2.0
//
// The OpenAI shapes the Apple bridge answers in (plan §6, M4):
// `chat.completion` for a whole answer, `chat.completion.chunk` deltas over
// SSE ending in `data: [DONE]`, and `usage` counted with Apple's tokenizer.

import ApfelCore
import Foundation

struct AppleWire: Sendable {
    let id: String
    let created: Int
    /// The request's own `model`, echoed back as OpenAI does.
    let model: String

    init(model: String, id: String = "chatcmpl-" + UUID().uuidString.prefix(12).lowercased(),
         created: Int = Int(Date().timeIntervalSince1970)) {
        self.model = model
        self.id = id
        self.created = created
    }

    static let done = Data("data: [DONE]\n\n".utf8)

    static func usage(_ usage: TokenUsage) -> [String: Any] {
        ["prompt_tokens": usage.promptTokens, "completion_tokens": usage.completionTokens,
         "total_tokens": usage.totalTokens]
    }

    /// One whole answer.
    func completion(text: String, finish: FinishReason, usage: TokenUsage) -> Data {
        Self.encode([
            "id": id, "object": "chat.completion", "created": created, "model": model,
            "choices": [[
                "index": 0,
                "message": ["role": "assistant", "content": text],
                "finish_reason": finish.openAIValue,
            ]],
            "usage": Self.usage(usage),
        ])
    }

    /// The first chunk carries the role, as OpenAI's does.
    func firstChunk(_ content: String) -> Data {
        chunk(delta: ["role": "assistant", "content": content], finish: nil)
    }

    func deltaChunk(_ content: String) -> Data {
        chunk(delta: ["content": content], finish: nil)
    }

    func finishChunk(_ finish: FinishReason) -> Data {
        chunk(delta: [:], finish: finish.openAIValue)
    }

    /// Sent last, before [DONE], when the client asked for
    /// `stream_options.include_usage` (AnythingLLM does).
    func usageChunk(_ usage: TokenUsage) -> Data {
        Self.event([
            "id": id, "object": "chat.completion.chunk", "created": created, "model": model,
            "choices": [] as [Any], "usage": Self.usage(usage),
        ])
    }

    private func chunk(delta: [String: Any], finish: String?) -> Data {
        Self.event([
            "id": id, "object": "chat.completion.chunk", "created": created, "model": model,
            "choices": [["index": 0, "delta": delta, "finish_reason": finish.map { $0 as Any } ?? NSNull()]],
        ])
    }

    static func event(_ object: [String: Any]) -> Data {
        Data("data: ".utf8) + encode(object) + Data("\n\n".utf8)
    }

    static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}
