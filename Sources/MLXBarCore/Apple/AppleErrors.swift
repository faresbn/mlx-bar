// SPDX-License-Identifier: Apache-2.0
//
// The Apple bridge's errors (plan §6, M4), never a bare 500:
//
//   overflow                 → 400 context_length_exceeded
//   guardrail or refusal     → 400, a plain message
//   unsupported language     → 400, use a downloaded model
//   rate limit               → 429, with Retry-After when Apple gives one
//   timeout                  → 504
//   model unavailable        → 503, with Apple's reason
//   `tools`                  → 400, not until M6
//   anything else from Apple → 502, with Apple's message
//
// Where this differs from apfel's own mapping (ApfelError), this table wins,
// because it was reviewed against AnythingLLM. The differences: apfel sends
// a refusal as 200 with finish_reason "content_filter", maps a timeout and
// an unsupported capability to a 500, and an unknown error to a 500.
//
// The raw error is mapped here rather than apfel's classified one, because
// apfel's classifier (`classifyModelError`) folds `timeout` into `unknown`.

import ApfelCore
import Foundation
import FoundationModels

public struct AppleBridgeError: Error, Equatable, Sendable, CustomStringConvertible {
    public let status: Int
    /// OpenAI's `error.type`.
    public let type: String
    /// OpenAI's `error.code`, when there's a standard one.
    public let code: String?
    public let message: String
    /// Seconds, for a 429's `Retry-After` header.
    public let retryAfter: Int?

    public init(status: Int, type: String, code: String? = nil, message: String, retryAfter: Int? = nil) {
        self.status = status
        self.type = type
        self.code = code
        self.message = message
        self.retryAfter = retryAfter
    }

    public var description: String { message }

    /// The OpenAI error body for an HTTP error before anything is sent.
    public var body: Data {
        let error: [String: Any] = ["message": message, "type": type, "code": code.map { $0 as Any } ?? NSNull()]
        return (try? JSONSerialization.data(withJSONObject: ["error": error], options: [.sortedKeys])) ?? Data()
    }

    /// The in-stream error event for an error after the first delta: the same
    /// shape as the front door's (`data: {"error": {"message", "type"}}`),
    /// sent without [DONE] so openai-node raises it.
    public var streamEvent: Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["error": ["message": message, "type": type]],
                                                   options: [.sortedKeys])) ?? Data()
        return Data("data: ".utf8) + payload + Data("\n\n".utf8)
    }

    // MARK: The cases

    static func badRequest(_ message: String) -> AppleBridgeError {
        AppleBridgeError(status: 400, type: "invalid_request_error", message: message)
    }

    static let tools = badRequest("Apple's model can't run tools through mlx-bar yet.")

    /// `answerRoom` is set when mlx-bar's own pre-check refused it: the
    /// tokens kept for the answer on top of the prompt.
    static func contextExceeded(tokens: Int?, limit: Int?, answerRoom: Int? = nil) -> AppleBridgeError {
        var message = "The conversation is too long for Apple's model"
        if let tokens, let limit {
            if let answerRoom {
                message += ": it's \(tokens) tokens, plus \(answerRoom) for the answer, and the model has \(limit)"
            } else {
                message += ": it's \(tokens) tokens and the model has \(limit)"
            }
        }
        message += ". Shorten it, or use a downloaded model with a longer context."
        return AppleBridgeError(status: 400, type: "invalid_request_error", code: "context_length_exceeded", message: message)
    }

    static let guardrail = AppleBridgeError(
        status: 400, type: "invalid_request_error", code: "content_filter",
        message: "Apple's model wouldn't answer this: its safety guardrails blocked the request. Try rephrasing it, or use a downloaded model.")

    static let refusal = AppleBridgeError(
        status: 400, type: "invalid_request_error", code: "content_filter",
        message: "Apple's model declined to answer this. Try rephrasing it, or use a downloaded model.")

    static let unsupportedLanguage = AppleBridgeError(
        status: 400, type: "invalid_request_error", code: "unsupported_language",
        message: "Apple's model doesn't support this language. Use a downloaded model for it.")

    static func rateLimited(retryAfter: Int?) -> AppleBridgeError {
        AppleBridgeError(status: 429, type: "rate_limit_error",
                         message: "Apple's model is busy with other requests on this Mac. Try again in a moment.",
                         retryAfter: retryAfter)
    }

    static let timeout = AppleBridgeError(
        status: 504, type: "timeout", message: "Apple's model took too long to answer.")

    static func unavailable(_ reason: String) -> AppleBridgeError {
        AppleBridgeError(status: 503, type: "server_error", code: "model_not_available", message: reason)
    }

    static let noVision = badRequest("Apple's model on this Mac can't read images. Use a downloaded vision model.")

    static func failed(_ appleMessage: String) -> AppleBridgeError {
        AppleBridgeError(status: 502, type: "server_error", message: "Apple's model failed: \(appleMessage)")
    }

    /// The client left; nothing more is sent.
    static let cancelled = AppleBridgeError(status: 499, type: "cancelled", message: "The client went away.")

    var isContextExceeded: Bool { code == "context_length_exceeded" }
}

enum AppleErrorMap {
    /// Any error thrown while generating → the bridge's error.
    static func map(_ error: Error) -> AppleBridgeError {
        if let mapped = error as? AppleBridgeError { return mapped }
        if error is CancellationError { return .cancelled }
        if let typed = error as? LanguageModelError { return map(typed) }
        if error is SystemLanguageModel.Error {
            // Its one case: the model's assets aren't there (still downloading).
            return .unavailable("Apple's model isn't ready yet: it may still be downloading. Try again later, or use a downloaded model.")
        }
        if let session = error as? LanguageModelSession.Error, session == .concurrentRequests {
            return .rateLimited(retryAfter: nil)
        }
        // Anything else, including the deprecated macOS 26 GenerationError:
        // apfel's classifier, which reads its case from the error's mirror.
        return map(ApfelError.classify(error))
    }

    /// macOS 27's typed errors.
    static func map(_ error: LanguageModelError) -> AppleBridgeError {
        switch error {
        case .contextSizeExceeded(let payload):
            return .contextExceeded(tokens: payload.tokenCount, limit: payload.contextSize)
        case .rateLimited(let payload):
            return .rateLimited(retryAfter: payload.resetDate.map { ApfelError.retryAfterSeconds(until: $0) })
        case .guardrailViolation:
            return .guardrail
        case .refusal:
            return .refusal
        case .unsupportedLanguageOrLocale:
            return .unsupportedLanguage
        case .timeout:
            return .timeout
        case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
            return .badRequest("Apple's model can't handle this request: \(error.localizedDescription)")
        @unknown default:
            return .failed(error.localizedDescription)
        }
    }

    /// apfel's classification, for errors neither type above covers.
    static func map(_ error: ApfelError) -> AppleBridgeError {
        switch error {
        case .contextOverflow:
            return .contextExceeded(tokens: nil, limit: nil)
        case .contextWindowExceeded(let tokens, let limit):
            return .contextExceeded(tokens: tokens, limit: limit)
        case .guardrailViolation:
            return .guardrail
        case .refusal:
            return .refusal
        case .unsupportedLanguage:
            return .unsupportedLanguage
        case .rateLimited, .concurrentRequest:
            return .rateLimited(retryAfter: nil)
        case .rateLimitedUntil(let seconds):
            return .rateLimited(retryAfter: seconds)
        case .assetsUnavailable:
            return .unavailable("Apple's model isn't ready yet. Try again in a moment.")
        case .invalidImageInput(let message):
            return .badRequest("Image: \(message)")
        case .unsupportedGuide, .decodingFailure, .toolExecution, .unknown:
            return .failed(error.openAIMessage)
        }
    }
}
