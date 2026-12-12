// SPDX-License-Identifier: Apache-2.0
//
// What kind of model a folder holds, decided in research §6's order:
//
//   1. sentence-transformer files (reranker before embeddings)
//   2. speculative-decoding drafters
//   3. architecture tables
//   4. vision, only when both a vision config and vision weights are present
//   5. a marked guess, which you can correct
//
// Why the order: no single field decides. Qwen's embedding and reranker
// models declare the same architecture as its chat models
// (`Qwen3ForCausalLM`), embedding models ship chat templates, and Hub tags on
// conversions are sometimes wrong (models-and-hub §1d, §2). Files that only
// one kind of model carries go first; names and README hints go last, and
// what they decide is shown as a guess.

import Foundation

public enum RegistryTuning {
    /// A folder changed more recently than this, with shards missing or cut
    /// off, is taken to be still arriving rather than broken (R24).
    public static let incompleteWindow: TimeInterval = 10 * 60
    /// Copies and downloads need their size plus this much (R18).
    public static let spaceMargin = 0.10
}

enum ModelCategorizer {
    // Architecture and model-type tables (models-and-hub §2, oMLX's
    // `model_discovery.py` as prior art).
    static let embeddingArchitectures: Set<String> = [
        "EmbeddingGemma2Model", "BertModel", "XLMRobertaModel", "ModernBertModel",
        "Qwen3ForTextEmbedding", "NomicBertModel", "Gemma3TextModel", "MPNetModel",
    ]
    static let embeddingModelTypes: Set<String> = [
        "embedding_gemma2", "bert", "xlm-roberta", "xlm_roberta", "modernbert", "nomic_bert", "gemma3_text", "mpnet",
    ]
    static let speechToTextTypes: Set<String> = ["whisper", "qwen3_asr", "parakeet", "parakeet_tdt", "parakeet_ctc"]
    static let textToSpeechTypes: Set<String> = ["qwen3_tts", "kokoro", "chatterbox", "csm", "sesame", "outetts", "spark"]
    static let speechToTextArchitectures: Set<String> = ["WhisperForConditionalGeneration", "Qwen3ASRForConditionalGeneration"]
    static let textToSpeechArchitectures: Set<String> = ["Qwen3TTSForConditionalGeneration"]
    /// Chat architectures that embedding and reranker models share.
    static let ambiguousArchitectures: Set<String> = [
        "Qwen3ForCausalLM", "Qwen2ForCausalLM", "Qwen3VLForConditionalGeneration",
    ]
    static let chatModelTypes: Set<String> = [
        "qwen3_5", "qwen3_5_moe", "qwen3_5_mtp", "qwen3_5_text", "qwen3", "qwen3_moe", "qwen3_next", "qwen3_vl",
        "qwen3_vl_moe", "qwen2", "qwen2_5_vl", "qwen2_vl", "qwen4_exp",
        "gemma4", "gemma4_unified", "gemma4_text", "gemma3", "gemma3n", "gemma2", "gemma",
        "llama", "llama4", "mistral", "mistral3", "mixtral", "phi3", "phi4", "gpt_oss", "deepseek_v3", "deepseek_v2",
        "granite", "granitemoe", "granitemoehybrid", "lfm2", "lfm2_vl", "glm4", "glm4_moe", "olmo2", "smollm3",
        "ministral", "exaone4", "hunyuan", "kimi_k2", "minimax",
    ]

    static func classify(_ inputs: ModelCategoryInputs) -> ModelClassification {
        let archs = inputs.architectures
        let types = [inputs.modelType, inputs.textModelType].compactMap { $0 }
        let vision = inputs.hasVisionConfig && inputs.visionWeights
        let audio = inputs.hasAudioConfig

        func result(_ c: ModelCategory, _ conf: ModelCategoryConfidence, _ why: String, vision v: Bool = vision) -> ModelClassification {
            ModelClassification(category: c, confidence: conf, reason: why, vision: v, audioInput: audio)
        }

        // 1. Sentence-transformer files. Cross-encoder (reranker) first.
        if inputs.stConfigModelType == "CrossEncoder"
            || inputs.stModuleTypes.contains(where: { $0.contains("cross_encoder") }) {
            return result(.reranker, .confident, "Its sentence-transformers files describe a cross-encoder (a reranker).")
        }
        if inputs.hasSTConfig
            || inputs.stModuleTypes.contains(where: { $0.contains("Pooling") || $0.contains("Normalize") }) {
            return result(.embedding, .confident, "Its sentence-transformers files (modules.json) describe an embedding model.")
        }

        // 2. Drafters.
        if types.contains(where: { $0.hasSuffix("_assistant") })
            || archs.contains(where: { $0.hasSuffix("AssistantForCausalLM") }) {
            return result(.drafter, .confident, "Its config describes a speculative-decoding drafter.", vision: false)
        }

        // 3. Architecture tables.
        if archs.contains(where: { $0.hasSuffix("ForSequenceClassification") }) {
            return result(.reranker, .confident, "Its architecture (\(archs[0])) scores pairs: a reranker.")
        }
        if let a = archs.first(where: embeddingArchitectures.contains) {
            return result(.embedding, .confident, "Its architecture (\(a)) is an embedding model's.")
        }
        if let t = types.first(where: embeddingModelTypes.contains) {
            return result(.embedding, .confident, "Its model type (\(t)) is an embedding model's.")
        }
        if archs.contains(where: speechToTextArchitectures.contains) || types.contains(where: speechToTextTypes.contains) {
            return result(.speechToText, .confident, "Its config is a speech-recognition model's.", vision: false)
        }
        if archs.contains(where: textToSpeechArchitectures.contains) || types.contains(where: textToSpeechTypes.contains) {
            return result(.textToSpeech, .confident, "Its config is a text-to-speech model's.", vision: false)
        }
        let hint = nameHint(inputs)
        if let a = archs.first(where: ambiguousArchitectures.contains), let hint,
           hint == .embedding || hint == .reranker {
            return result(hint, .guess, "Named like \(hint == .embedding ? "an embedding model" : "a reranker"); its architecture (\(a)) is also used by chat models.")
        }
        let generative = archs.contains { $0.hasSuffix("ForCausalLM") || $0.hasSuffix("ForConditionalGeneration") }
        if generative || types.contains(where: chatModelTypes.contains) {
            let what = archs.first ?? types.first ?? "generative"
            return result(.chat, .confident, vision
                ? "A generative model (\(what)) with a vision config and vision weights."
                : "A generative model (\(what)).")
        }

        // 5. A marked guess.
        if let hint {
            return result(hint, .guess, "Nothing in its config says what it is; guessed from its name or README.")
        }
        if archs.isEmpty && types.isEmpty {
            return result(.unknown, .guess, "Its config names no architecture or model type.")
        }
        return result(.chat, .guess, "An unfamiliar architecture (\(archs.first ?? types.first ?? "?")); guessed chat.")
    }

    /// Lower-confidence hints from the name and README (research §2d).
    static func nameHint(_ inputs: ModelCategoryInputs) -> ModelCategory? {
        let text = ([inputs.name, inputs.readmePipelineTag ?? ""] + inputs.readmeBaseModels + inputs.readmeTags)
            .joined(separator: " ").lowercased()
        if text.contains("rerank") || text.contains("text-ranking") { return .reranker }
        if text.contains("embed") || text.contains("feature-extraction") || text.contains("sentence-similarity") {
            return .embedding
        }
        let name = inputs.name.lowercased()
        if name.hasSuffix("-assistant") || name.contains("-assistant-") { return .drafter }
        if text.contains("whisper") || text.contains("parakeet") || text.contains("-asr") || text.contains("speech-recognition") {
            return .speechToText
        }
        if text.contains("kokoro") || text.contains("-tts") || text.contains("text-to-speech") { return .textToSpeech }
        return nil
    }
}

enum ModelEngineBinder {
    /// Which engines can run a model, best first (plan §4):
    /// OptiQ models → optiq; embeddings, rerankers and speech → oMLX; plain
    /// MLX chat and vision → oMLX once it runs, optiq until then.
    static func bind(
        health: ModelHealth, category: ModelCategory, isOptiQ: Bool, serving: Set<EngineID>
    ) -> ModelEngineBinding {
        guard health.isReady else {
            return ModelEngineBinding(capable: [], available: [], defaultEngine: nil, note: "not ready to load")
        }
        let capable: [EngineID]
        switch category {
        case .drafter:
            return ModelEngineBinding(capable: [], available: [], defaultEngine: nil, note: "runs only alongside its target model")
        case .embedding, .reranker, .speechToText, .textToSpeech:
            capable = [.omlx]
        case .chat, .unknown:
            capable = isOptiQ ? [.optiq] : [.omlx, .optiq]
        }
        let available = capable.filter(serving.contains)
        let note: String?
        if available.isEmpty {
            note = capable == [.omlx] ? "needs oMLX (M5)" : "needs \(capable.map(\.rawValue).joined(separator: " or ")) installed"
        } else {
            note = nil
        }
        return ModelEngineBinding(capable: capable, available: available, defaultEngine: available.first, note: note)
    }
}
