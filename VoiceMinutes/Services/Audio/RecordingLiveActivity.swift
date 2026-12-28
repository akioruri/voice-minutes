#if os(iOS)
import ActivityKit
import Foundation
import os

/// ActivityKit renders elapsed time itself. Only mark changes and a slow
/// heartbeat need updates, so a terminated process cannot leave a running clock.
@MainActor
final class RecordingLiveActivity {
    private typealias Session = Activity<RecordingAttributes>
    private var session: Session?
    private var markCount = 0
    private var actions = RecordingActionState()
    private var timeout: Task<Void, Never>?
    private var onMark: (() -> Int)?
    private var onStop: (() async -> Void)?
    private var nextRefresh = Date.distantFuture

    static func clearPreviousSessions() {
        // Capture only sessions left by a previous process.
        for previous in Session.activities {
            Task { await previous.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func start(onMark: @escaping () -> Int, onStop: @escaping () async -> Void) {
        guard session == nil, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let language = InterfaceLanguage.current
        let attributes = RecordingAttributes(
            sessionID: UUID().uuidString,
            markLabel: language.text("recording.mark"), stopLabel: language.text("recording.stop"),
            confirmLabel: language.text("recording.confirmStop"), cancelLabel: language.text("common.cancel"),
            startedAt: .now, statusLabel: language.text("recording.inProgress"),
            marksLabel: language.text("mark.section"), staleLabel: language.text("recording.checkStatus")
        )
        markCount = 0
        do {
            actions = RecordingActionState()
            session = try Session.request(attributes: attributes, content: content())
            self.onMark = onMark
            self.onStop = onStop
            RecordingAction.handlers[attributes.sessionID] = { [weak self] action in
                guard let self, self.session?.attributes.sessionID == attributes.sessionID else { return }
                await self.handle(action)
            }
        } catch {
            Logger(subsystem: "com.akioruri.voiceminutes", category: "Recording")
                .error("Live Activity unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    func update(marks: Int? = nil) {
        guard let session else { return }
        if let marks {
            guard marks != markCount else { return }
            markCount = marks
        } else if Date.now < nextRefresh {
            return
        }
        let snapshot = content()
        Task { await session.update(snapshot) }
    }

    private func handle(_ action: String) async {
        guard let session else { return }
        switch actions.receive(action) {
        case .ignore:
            return
        case .stop:
            timeout?.cancel()
            await onStop?()
            return
        case .mark:
            markCount = onMark?() ?? markCount
        case .refresh:
            timeout?.cancel()
            if let token = actions.confirmation {
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    guard self?.actions.confirmation == token else { return }
                    await self?.handle("cancel")
                }
            }
        }
        await session.update(content())
    }

    func end() {
        guard let session else { return }
        RecordingAction.handlers[session.attributes.sessionID] = nil
        timeout?.cancel()
        timeout = nil
        onMark = nil
        onStop = nil
        self.session = nil
        Task { await session.end(nil, dismissalPolicy: .immediate) }
    }

    private func content() -> ActivityContent<RecordingAttributes.ContentState> {
        nextRefresh = Date.now.addingTimeInterval(90)
        return ActivityContent(state: .init(markCount: markCount, confirmation: actions.confirmation), staleDate: Date.now.addingTimeInterval(240))
    }
}
#endif
