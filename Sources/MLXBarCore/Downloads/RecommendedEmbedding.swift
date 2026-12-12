// SPDX-License-Identifier: Apache-2.0
//
// The recommended embedding model (plan §7, M5): EmbeddingGemma 2, 768
// dimensions, multilingual (for bilingual documents), Apache-2.0. oMLX 0.7.3
// recognises its `EmbeddingGemma2Model` architecture.
//
// Pinned like the baseline: checked 2026-11-15 at this exact revision, not
// gated, no `.py` files and no `auto_map` in config.json or
// tokenizer_config.json. The alternative, if it does poorly in the running
// checks, is Qwen3-Embedding 0.6B.

import Foundation

public enum RecommendedEmbedding {
    public static let repo = "mlx-community/embeddinggemma-2-8bit"
    public static let revision = "7505ef2f8ddef45efef6d060865f27989b3c9cec"
    public static let downloadBytes: Int64 = 1_266_584_562
    public static let checkedOn = "2026-11-15"
    public static let displayName = "EmbeddingGemma 2"

    /// The id clients use, and what goes in AnythingLLM's embedder field.
    public static let clientID = repo

    public static var request: DownloadRequest {
        DownloadRequest(repo: repo, revision: revision, expectedBytes: downloadBytes)
    }
}
