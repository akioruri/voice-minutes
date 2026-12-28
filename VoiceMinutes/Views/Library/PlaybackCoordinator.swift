import Foundation
import Observation

@MainActor
protocol RecordingDownloader {
    func downloadAudio(for meeting: MeetingRecord) async throws
}

extension CloudSyncController: RecordingDownloader {}

/// Keep the latest selection while one shared download is in flight.
@MainActor
@Observable
final class PlaybackCoordinator {
    enum Target: Equatable {
        case sentence(UUID)
        case time(TimeInterval)
    }

    private var pendingMeetingID: UUID?
    private var request: Task<Void, Never>?
    private(set) var retryTarget: Target = .time(0)
    private(set) var failure: String?
    private(set) var isWaiting = false

    func cancel() {
        request?.cancel()
        request = nil
        pendingMeetingID = nil
        failure = nil
        retryTarget = .time(0)
        isWaiting = false
    }

    func play(
        _ meeting: MeetingRecord, target: Target = .time(0),
        store: MeetingStore, sync: any RecordingDownloader, player: MeetingAudioPlayer
    ) {
        if isWaiting, pendingMeetingID == meeting.id {
            retryTarget = target
            return
        }
        cancel()
        pendingMeetingID = meeting.id
        retryTarget = target
        isWaiting = true
        request = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.isWaiting = false }
            }
            do {
                try Task.checkCancellation()
                if !store.hasLocalAudio(for: meeting) {
                    try await sync.downloadAudio(for: meeting)
                }
                try Task.checkCancellation()
                guard let self, let current = store.meetings.first(where: { $0.id == meeting.id }),
                      !current.isDeleted else { return }
                let sentenceID: UUID?
                let start: TimeInterval
                switch self.retryTarget {
                case .sentence(let id):
                    guard let sentence = try store.completeRecord(current).segments.first(where: { $0.id == id }) else {
                        self.failure = InterfaceLanguage.current.text("audio.invalidPosition")
                        return
                    }
                    sentenceID = id
                    start = sentence.start
                case .time(let time):
                    sentenceID = nil
                    start = time
                }
                let url = store.playbackURL(for: current)
                if player.loadedURL != url { player.load(url: url) }
                guard player.duration > 0 else { throw AudioFileError.invalid }
                player.seekAndPlay(to: start, sentenceID: sentenceID)
                if let message = player.errorMessage { store.lastError = message }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = error.localizedDescription
            }
        }
    }
}
