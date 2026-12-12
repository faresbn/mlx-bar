// SPDX-License-Identifier: Apache-2.0 AND MIT
//
// OpenAI messages → what apfel's engine takes (plan §6, M4): the system
// messages become the instructions, the earlier turns the transcript, and the
// last user message the prompt, with its images.
//
// Adapted from apfel 1.17.1 (https://github.com/Arthur-Ficial/apfel):
//   - `conversation(from:)` from `Sources/Engine/ContextManager.swift`
//     (`prepareEntries`, `buildInstructions`, `historyEntry`), which is
//     `package`-scoped, so it can't be called from outside apfel.
//     Changed: it builds apfel's public `EngineTranscript.Entry` instead of
//     FoundationModels' `Transcript.Entry`; tools, JSON mode and the trailing
//     tool-result prompt are left out (mlx-bar refuses `tools` until M6, and
//     the last message must be the user's); an image in an earlier user turn
//     keeps its text and drops the image, because `EngineTranscript` has no
//     image entry; errors are mlx-bar's `AppleBridgeError`.
//   - `decodeImage(_:)` from `Sources/Engine/VisionSupport.swift`
//     (`decodePromptImage`, also `package`-scoped). Unchanged apart from the
//     error type.
// apfel is Copyright (c) 2026 Arthur Ficial / Franz Enzenhofer, MIT licence;
// the full notice is in NOTICE.

import ApfelCore
import ApfelEngine
import CoreGraphics
import Foundation
import ImageIO

/// One request, rebuilt for a fresh engine.
struct AppleConversation: Sendable, Equatable {
    /// The instructions (if any), then the earlier turns.
    var entries: [EngineTranscript.Entry]
    /// The last user message's text. Empty when the message is only images.
    var prompt: String
    /// The last user message's `image_url` values, in order.
    var imageURLs: [String]
}

enum AppleMessages {
    /// Rebuilds a stateless OpenAI conversation as an engine transcript plus
    /// the prompt to send.
    static func conversation(from messages: [OpenAIMessage]) throws(AppleBridgeError) -> AppleConversation {
        // Every system and developer message, in order, folds into the one
        // instructions block FoundationModels has (apfel #390, #405).
        var entries: [EngineTranscript.Entry] = []
        if let instructions = messages.joinedInstructionContent {
            entries.append(.instructions(instructions))
        }

        let turns = messages.filter { ![OpenAIMessage].instructionRoles.contains($0.role) }
        guard let last = turns.last else {
            throw .badRequest("The request has no user message.")
        }
        guard last.role == "user" else {
            throw .badRequest("The last message must be from the user.")
        }

        let prompt: String
        let imageURLs: [String]
        if last.containsImageContent {
            // The image is the prompt when there's no text.
            prompt = last.textIgnoringImages ?? ""
            imageURLs = last.imageParts.map(\.url)
        } else {
            guard let text = last.textContent, !text.isEmpty else {
                throw .badRequest("The last message has no text.")
            }
            prompt = text
            imageURLs = []
        }

        // Tool results find their tool's name through the call they answer.
        var callNames: [String: String] = [:]
        for message in turns where message.role == "assistant" {
            for call in message.tool_calls ?? [] { callNames[call.id] = call.function.name }
        }
        for message in turns.dropLast() {
            entries.append(contentsOf: historyEntries(message, callNames: callNames))
        }
        return AppleConversation(entries: entries, prompt: prompt, imageURLs: imageURLs)
    }

    private static func historyEntries(_ message: OpenAIMessage, callNames: [String: String]) -> [EngineTranscript.Entry] {
        switch message.role {
        case "user":
            guard let text = message.textIgnoringImages, !text.isEmpty else { return [] }
            return [.prompt(text)]
        case "assistant":
            if let calls = message.tool_calls, !calls.isEmpty {
                return calls.map { .toolCall(toolName: $0.function.name, argumentsJSON: $0.function.arguments) }
            }
            return [.response(message.textContent ?? "")]
        case "tool":
            let name = message.tool_call_id.flatMap { callNames[$0] } ?? message.name ?? "tool"
            return [.toolOutput(toolName: name, content: message.textContent ?? "")]
        default:
            return []
        }
    }

    // MARK: Images

    /// Longest side after decoding. The model works on far smaller images, and
    /// the cap stops a decompression bomb ballooning into gigabytes.
    /// Apple's model uses far smaller images than this; it bounds decoding.
    static let imageMaxPixelSize = 2048
    /// At most this many images in one request (commit security review).
    static let maxImages = 8
    /// The source images' pixels, summed, checked before anything is decoded.
    static let maxSourcePixels = 100_000_000

    /// A data URL → a prompt image. Remote URLs, file paths and anything that
    /// isn't a whitelisted image type are refused (apfel's `ImageInput`).
    static func image(fromDataURL url: String) throws(AppleBridgeError) -> PromptImage {
        switch ImageInput.parseDataURL(url) {
        case .failure(let failure):
            throw .badRequest("Image: \(failure.message)")
        case .success(let parsed):
            return try decodeImage(parsed.data, label: parsed.mediaType)
        }
    }

    /// Animated GIFs use their first frame.
    static func decodeImage(_ data: Data, label: String) throws(AppleBridgeError) -> PromptImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: imageMaxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) >= 1 else {
            throw .badRequest("Image: the image data couldn't be decoded (\(label)).")
        }
        // Read the size from the header first: a huge image is refused
        // before it's ever decoded.
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard width > 0, height > 0, width <= 50_000, height <= 50_000, width * height <= maxSourcePixels else {
            throw .badRequest("Image: \(width)×\(height) is too large (at most \(maxSourcePixels / 1_000_000) megapixels).")
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw .badRequest("Image: the image data couldn't be decoded (\(label)).")
        }
        return PromptImage(image: image)
    }
}
