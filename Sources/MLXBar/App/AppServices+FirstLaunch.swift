// SPDX-License-Identifier: Apache-2.0
//
// The first-launch choices (plan §6, M4): download the baseline, start now
// with Apple's model, or use models already on the Mac.

import AppKit
import MLXBarCore

struct BaselineOffer: Equatable {
    let repo: String
    let sizeLabel: String
    let detail: String
}

struct DownloadProgressLine: Equatable {
    let fraction: Double
    let label: String
}

extension AppServices {
    var appleCanStart: Bool { appleAvailability?.canOfferStart ?? false }

    var appleContextLabel: String {
        guard let size = appleContextSize else { return "8K" }
        return "\(size / 1024)K"
    }

    /// Whether to show the first-launch window: no answer yet.
    var needsFirstLaunch: Bool { config.startChoice == nil }

    func refreshApple() {
        guard let apple = serving.apple else { return }
        Task { [weak self] in
            let availability = await apple.availability()
            let size = await apple.contextSize()
            self?.appleAvailability = availability
            self?.appleContextSize = size
        }
    }

    /// The engines install at once on first launch, so whichever start you
    /// pick is ready as soon as it can be.
    func installEnginesIfMissing() {
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await engines.snapshot()
            if snapshot.engines.contains(where: { $0.installedVersion == nil && !$0.isBusy }) {
                installAllEngines()
            }
        }
    }

    func startWithApple() {
        config.startChoice = "apple"
    }

    func startWithExisting() {
        if let suggestion = sourceSuggestions.first {
            connect(suggestion)
            config.startChoice = "existing"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Connect"
        if panel.runModal() == .OK, let url = panel.url {
            connectFolder(url)
            config.startChoice = "existing"
        }
    }
}
