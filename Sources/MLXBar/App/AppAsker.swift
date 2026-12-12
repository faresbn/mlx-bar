// SPDX-License-Identifier: Apache-2.0
//
// Asking before a load that doesn't fit (plan §5; §12, S1).
//
// You'll usually be looking at AnythingLLM, not the menu bar, when a load
// needs your answer. So mlx-bar shows a floating panel and posts a
// notification with the same buttons. Answering either answers both. If
// notifications aren't allowed, the panel alone is used and the menu-bar
// icon shows a badge while a question waits.
//
// The serving core holds the request up to 60 seconds; when it gives up it
// withdraws the question, so a late click starts nothing.

import AppKit
import MLXBarCore
import SwiftUI
import UserNotifications

final class AppAsker: NSObject, LoadAsker, @unchecked Sendable {
    static let questionsDidChange = Notification.Name("MLXBarQuestionsDidChange")

    private enum Action: String {
        case unloadAndLoad = "unload-and-load"
        case loadAnyway = "load-anyway"
        case cancel
    }

    private struct Pending {
        let question: LoadQuestion
        let continuation: CheckedContinuation<LoadReply?, Never>
        let panel: NSPanel
    }

    @MainActor var onDontAskAgain: (() -> Void)?
    @MainActor private var pending: [UUID: Pending] = [:]
    /// Questions already settled, withdrawn or cancelled. One that's
    /// withdrawn before it's shown is never shown.
    @MainActor private var closed: Set<UUID> = []
    @MainActor var waitingCount: Int { pending.count }

    // MARK: Setup

    @MainActor func registerNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let cancel = UNNotificationAction(identifier: Action.cancel.rawValue, title: "Cancel")
        let unload = UNNotificationAction(identifier: Action.unloadAndLoad.rawValue, title: "Unload and Load")
        let anyway = UNNotificationAction(identifier: Action.loadAnyway.rawValue, title: "Load Anyway")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "over-budget", actions: [unload, cancel], intentIdentifiers: []),
            UNNotificationCategory(identifier: "other-apps", actions: [anyway, cancel], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: LoadAsker

    func ask(_ question: LoadQuestion) async -> LoadReply? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor in self.present(question, continuation) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(question.id, with: nil) }
        }
    }

    func withdraw(_ id: UUID) async {
        await MainActor.run { finish(id, with: nil) }
    }

    // MARK: Showing

    @MainActor private func present(_ question: LoadQuestion, _ continuation: CheckedContinuation<LoadReply?, Never>) {
        if closed.contains(question.id) {
            continuation.resume(returning: nil)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200),
                            styleMask: [.titled, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "mlx-bar"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.contentViewController = NSHostingController(rootView: LoadQuestionView(question: question) { [weak self] reply in
            self?.finish(question.id, with: reply)
        })
        panel.center()
        panel.orderFrontRegardless()
        pending[question.id] = Pending(question: question, continuation: continuation, panel: panel)
        NotificationCenter.default.post(name: Self.questionsDidChange, object: self)
        postNotification(question)
    }

    private func postNotification(_ question: LoadQuestion) {
        let content = UNMutableNotificationContent()
        content.title = "Load \(question.modelID)?"
        content.body = question.reason
        content.categoryIdentifier = if case .overBudget = question.verdict { "over-budget" } else { "other-apps" }
        content.sound = .default
        let request = UNNotificationRequest(identifier: question.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    @MainActor private func finish(_ id: UUID, with reply: LoadReply?) {
        closed.insert(id)
        guard let item = pending.removeValue(forKey: id) else { return }
        item.panel.orderOut(nil)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id.uuidString])
        if reply?.dontAskAgain == true { onDontAskAgain?() }
        item.continuation.resume(returning: reply)
        NotificationCenter.default.post(name: Self.questionsDidChange, object: self)
    }
}

extension AppAsker: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = UUID(uuidString: response.notification.request.identifier) else { return }
        let answer: LoadAnswer = switch Action(rawValue: response.actionIdentifier) {
        case .unloadAndLoad: .unloadAndLoad
        case .loadAnyway: .loadAnyway
        case .cancel, .none: .cancel
        }
        // Clicking the notification itself just brings the panel forward.
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier { return }
        await MainActor.run { finish(id, with: LoadReply(answer)) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

// MARK: - The panel

private struct LoadQuestionView: View {
    let question: LoadQuestion
    let answer: (LoadReply) -> Void
    @State private var dontAskAgain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Load \(question.modelID)?").font(.headline)
            Text(question.reason).fixedSize(horizontal: false, vertical: true)
            if question.unloadCandidates.count > 1 {
                Text("Unloads " + question.unloadCandidates.map(short).joined(separator: ", ") + ", which together make room.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if question.fromClient {
                Text("Another app is waiting for this answer; it gives up after 60 seconds.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if case .pressureCritical = question.verdict {} else {
                Toggle("Don't ask again", isOn: $dontAskAgain).font(.caption)
            }
            HStack {
                Spacer()
                Button("Cancel") { answer(LoadReply(.cancel)) }.keyboardShortcut(.cancelAction)
                switch question.verdict {
                case .overBudget, .pressureCritical:
                    if !question.unloadCandidates.isEmpty {
                        let n = question.unloadCandidates.count
                        let names = n == 1 ? short(question.unloadCandidates[0]) : "\(n) Models"
                        Button(question.verdict == .pressureCritical ? "Unload \(names)" : "Unload \(names) and Load") {
                            answer(LoadReply(.unloadAndLoad, dontAskAgain: dontAskAgain))
                        }.keyboardShortcut(.defaultAction)
                    }
                default:
                    Button("Load Anyway") { answer(LoadReply(.loadAnyway, dontAskAgain: dontAskAgain)) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func short(_ id: String) -> String { id.split(separator: "/").last.map(String.init) ?? id }
}

// MARK: - Memory pressure events (plan §5)

@MainActor
final class PressureWatcher {
    static let shared = PressureWatcher()
    private var source: DispatchSourceMemoryPressure?

    func start(_ handler: @escaping @MainActor (MemoryPressure) -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            let level: MemoryPressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
            MainActor.assumeIsolated { handler(level) }
        }
        source.resume()
        self.source = source
    }
}
