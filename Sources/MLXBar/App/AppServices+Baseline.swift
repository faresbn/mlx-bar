// SPDX-License-Identifier: Apache-2.0
//
// The baseline download (plan §6, M4): the recommended model for this Mac's
// memory, fetched with Hugging Face's own `hf` from optiq's environment, so
// it can start as soon as optiq is installed.

import MLXBarCore

extension AppServices {
    /// The row for this Mac and what the window says about it.
    func prepareBaselineOffer() {
        let row = Baseline.forThisMac()
        let memory = Baseline.memoryBytes()
        let engine = row.engine == .omlx ? "oMLX (it answers once mlx-bar runs oMLX)" : row.engine.displayName
        baselineOffer = BaselineOffer(
            repo: row.repo,
            sizeLabel: MemoryUnits.label(row.downloadBytes),
            detail: "\(row.recommendation(forMemoryBytes: memory)). \(row.why) Runs on \(engine)."
        )
    }

    /// Follows every download, for the window's progress line.
    func followDownloads() {
        Task { [weak self] in
            guard let self else { return }
            for await snapshots in await downloader.updates() {
                guard let s = snapshots.first(where: { $0.repo == baselineOffer?.repo }) ?? snapshots.last else {
                    baselineProgress = nil
                    continue
                }
                let fraction = s.bytesTotal > 0 ? Double(s.bytesDone) / Double(s.bytesTotal) : 0
                let label: String = switch s.phase {
                case .complete: "Downloaded \(s.repo)."
                case .failed: "Download failed: \(s.error.map { String(describing: $0) } ?? "unknown error")"
                case .interrupted: "Download paused; it resumes when mlx-bar opens."
                case .cancelled: "Download cancelled."
                default: "Downloading \(s.repo): \(MemoryUnits.label(s.bytesDone)) of \(MemoryUnits.label(s.bytesTotal))"
                }
                baselineProgress = DownloadProgressLine(fraction: fraction, label: label)
            }
        }
    }

    /// At launch: clean up after a crash, and resume what was downloading
    /// (plan §6: interrupted downloads resume after a quit or a lost
    /// connection).
    func resumeDownloads() {
        Task { [weak self] in
            guard let self else { return }
            let report = await downloader.launchCleanup()
            for pending in report.pending {
                await waitForOptiq()
                do { try await downloader.resume(pending) } catch {
                    lastError = "Couldn't resume downloading \(pending.repo): \(error)"
                }
            }
        }
    }

    /// "Download the recommended model". It starts as soon as optiq's
    /// environment, which carries `hf`, is installed.
    func startBaseline() {
        let row = Baseline.forThisMac()
        config.startChoice = "baseline"
        Task { [weak self] in
            guard let self else { return }
            await waitForOptiq()
            do {
                let check = try await downloader.check(row.request)
                try await downloader.start(check)
            } catch {
                lastError = "Couldn't download \(row.repo): \(error)"
            }
        }
    }

    func waitForOptiq() async {
        while engineSnapshot?.engine(.optiq)?.installedVersion == nil {
            if engineSnapshot?.engine(.optiq)?.isBusy == false, engineSnapshot != nil {
                installEnginesIfMissing()
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// "Get the recommended embedding model" (plan §7): EmbeddingGemma 2, for
    /// AnythingLLM's documents.
    func getRecommendedEmbedding() {
        Task { [weak self] in
            guard let self else { return }
            await waitForOptiq()
            do {
                let check = try await downloader.check(RecommendedEmbedding.request)
                try await downloader.start(check)
            } catch {
                lastError = "Couldn't download \(RecommendedEmbedding.displayName): \(error)"
            }
        }
    }

    var hasRecommendedEmbedding: Bool {
        registrySnapshot?.models.contains { $0.clientID.lowercased() == RecommendedEmbedding.clientID.lowercased() } ?? false
    }
}
