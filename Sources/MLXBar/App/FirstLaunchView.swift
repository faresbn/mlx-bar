// SPDX-License-Identifier: Apache-2.0
//
// The first-launch window (plan §6, M4), shown while mlx-bar has no model
// and no answer from you yet.
//
// The engines start installing the moment it opens, with progress, so
// whichever start you pick is ready as soon as it can be. Apple's model
// needs no engine, so "Start now" answers straight away.

import MLXBarCore
import SwiftUI

struct FirstLaunchView: View {
    @Environment(AppServices.self) private var services
    let close: () -> Void
    @State private var openAtLogin = false
    @State private var loginNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("How do you want to start?").font(.title2.bold())

            if let started = services.config.startChoice {
                startedSection(started)
            } else {
                choices
            }

            Divider()
            enginesProgress
            // Only a click changes the login item.
            Toggle("Open mlx-bar at login", isOn: Binding(
                get: { openAtLogin },
                set: { on in
                    loginNote = LoginItem.set(on)
                    openAtLogin = LoginItem.isEnabled
                }
            ))
            .disabled(LoginItem.blockedReason != nil)
            if let note = loginNote ?? LoginItem.blockedReason {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(services.config.startChoice == nil ? "Later" : "Done") { close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear {
            // On by default (plan §6, S2), when it's allowed from here.
            if LoginItem.blockedReason == nil, !LoginItem.isEnabled { loginNote = LoginItem.set(true) }
            openAtLogin = LoginItem.isEnabled
        }
    }

    // MARK: The choice

    @ViewBuilder private var choices: some View {
        if let baseline = services.baselineOffer {
            Option(
                title: "Download the recommended model",
                badge: "Recommended",
                detail: baseline.detail,
                button: "Download \(baseline.sizeLabel)"
            ) { services.startBaseline() }
        }
        if services.appleCanStart {
            Option(
                title: "Start now with Apple's model",
                badge: nil,
                detail: "Starter model, \(services.appleContextLabel) context, nothing to download. Download the recommended model any time.",
                button: "Start Now"
            ) { services.startWithApple() }
        }
        Option(
            title: "Use models I already have",
            badge: nil,
            detail: services.sourceSuggestions.first.map { "\($0.kind.displayName) has \($0.modelCount) model\($0.modelCount == 1 ? "" : "s") in \($0.displayPath)." }
                ?? "Connect a folder that holds MLX models.",
            button: services.sourceSuggestions.isEmpty ? "Choose a Folder…" : "Use \(services.sourceSuggestions[0].kind.displayName)'s Models"
        ) { services.startWithExisting() }
    }

    @ViewBuilder private func startedSection(_ choice: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let progress = services.baselineProgress {
                ProgressView(value: progress.fraction) { Text(progress.label).font(.callout) }
            }
            Text("In AnythingLLM, choose the oMLX connection and use this address:")
            HStack {
                Text(services.config.baseURL).monospaced().textSelection(.enabled)
                Button("Copy") { services.copyToPasteboard(services.config.baseURL) }
            }
            Text("AnythingLLM's automatic context setting stops at 16,384 tokens; set it higher by hand for longer documents.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Engines

    @ViewBuilder private var enginesProgress: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(services.engineSnapshot?.engines ?? []) { engine in
                HStack {
                    Text(engine.displayName).frame(width: 60, alignment: .leading)
                    switch engine.status {
                    case .installed:
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
                    case .working:
                        if let fraction = engine.progress?.fraction {
                            ProgressView(value: fraction) { Text(engine.progress?.step.title ?? "Installing").font(.caption) }
                        } else {
                            ProgressView { Text(engine.progress?.step.title ?? "Installing").font(.caption) }
                        }
                    case .notInstalled, .interrupted:
                        Text("Waiting to install").font(.callout).foregroundStyle(.secondary)
                    case .broken(let why):
                        Text("Needs repair: \(why)").font(.callout).foregroundStyle(.orange)
                    case .needsCommandLineTools(let package):
                        Text("\(package) needs Apple's Command Line Tools").font(.callout).foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}

private struct Option: View {
    let title: String
    let badge: String?
    let detail: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.headline)
                    if let badge {
                        Text(badge).font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.tint.opacity(0.15), in: Capsule())
                    }
                }
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}
