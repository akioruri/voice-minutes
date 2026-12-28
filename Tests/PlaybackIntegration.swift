import AVFoundation
import Foundation

@MainActor
private final class TestDownload: RecordingDownloader {
    let source: URL
    let store: MeetingStore
    var calls = 0
    var shouldFail = false
    var gate: CheckedContinuation<Void, Never>?

    init(source: URL, store: MeetingStore) {
        self.source = source
        self.store = store
    }

    func downloadAudio(for meeting: MeetingRecord) async throws {
        calls += 1
        await withCheckedContinuation { gate = $0 }
        if shouldFail { throw CocoaError(.fileReadUnknown) }
        // The controller owns its download task independently of the waiting view.
        try await Task { try await store.storeDownloadedAudio(source, for: meeting) }.value
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

@main
@MainActor
struct PlaybackIntegration {
    private static func waitUntil(line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Timed out at line \(line)")
    }

    private static func checkMeetingMoves(at root: URL) {
        let store = MeetingStore(rootURL: root)
        precondition(store.folders.isEmpty)
        let source = store.createFolder(name: "Source")
        let destination = store.createFolder(name: "Destination")
        let other = store.beginRecording(folderID: source)!
        let id = store.beginRecording(folderID: source)!
        let unfiled = store.beginRecording(folderID: nil)!
        precondition(store.selectedMeetingID == unfiled)
        precondition(store.meetings(for: .unfiled).map(\.id) == [unfiled])
        store.moveMeeting(unfiled, to: source)
        precondition(store.meetings(for: .unfiled).isEmpty)
        store.moveMeeting(unfiled, to: nil)
        store.selectLibrary(.folder(source))
        precondition(store.selectedFolderID == source)
        #if os(iOS)
        precondition(store.selectedMeetingID == nil)
        #else
        precondition(store.selectedMeetingID == id)
        #endif
        store.selectedMeetingID = id
        let undo = UndoManager()
        undo.groupsByEvent = false
        precondition(!store.canMoveMeeting(id, to: source))
        precondition(!store.canMoveMeeting(id, to: UUID()))
        precondition(!store.canMoveMeeting(UUID(), to: destination))
        undo.beginUndoGrouping()
        store.moveMeeting(id, to: destination, undoManager: undo)
        undo.endUndoGrouping()
        precondition(store.selectedMeetingID == other)
        precondition(store.meetings(in: destination).map(\.id) == [id])
        undo.undo()
        precondition(store.meetings(in: source).count == 2)
        undo.redo()
        precondition(store.meetings(in: destination).map(\.id) == [id])
        store.deleteMeeting(id)
        precondition(!store.canMoveMeeting(id, to: source))
        undo.undo()
        precondition(store.recentlyDeletedMeetings.first?.folderID == destination)
        print("Meeting moves, selection, undo, redo and rejected drops passed")
    }

    private static func checkCloudPermissions() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissions = CloudPermissions(defaults: defaults)
        let url = "https://example.invalid/v1"
        let audio = CloudDestination(.audio, provider: .openAICompatible, baseURL: url)
        let live = CloudDestination(.liveAudio, provider: .openAICompatible, baseURL: url)
        let text = CloudDestination(.meetingText, provider: .openAICompatible, baseURL: url)
        let prompt = CloudDestination(.prompt, provider: .openAICompatible, baseURL: url)
        let alternate = CloudDestination(.meetingText, provider: .openAICompatible, baseURL: url + "/new")
        let request = Task { await permissions.authorize { [audio, text] } }
        try await waitUntil { permissions.pending != nil }
        let first = permissions.pending!
        precondition(first.destinations == [audio, text])
        permissions.resolve(first, allow: false)
        let declined = await request.value
        precondition(!declined && permissions.approved.isEmpty)
        let second = Task { await permissions.authorize { [audio, text] } }
        try await waitUntil { permissions.pending != nil }
        permissions.resolve(first, allow: true)
        precondition(permissions.approved.isEmpty)
        permissions.resolve(permissions.pending!, allow: true)
        let allowed = await second.value
        precondition(allowed && !permissions.allows(live) && !permissions.allows(prompt) && !permissions.allows(alternate))
        let reopened = CloudPermissions(defaults: defaults)
        precondition(reopened.allows(audio) && reopened.allows(text))
        reopened.reset()
        precondition(CloudPermissions(defaults: defaults).approved.isEmpty)
        var target = text
        let changing = Task { await reopened.authorize { [target] } }
        try await waitUntil { reopened.pending != nil }
        target = alternate
        reopened.resolve(reopened.pending!, allow: true)
        try await waitUntil { reopened.pending?.destinations == [alternate] }
        reopened.resolve(reopened.pending!, allow: false)
        let changed = await changing.value
        precondition(!changed && !reopened.allows(alternate))
        print("Cloud permission cancellation, scope, persistence, endpoint changes and reset passed")
    }

    @TaskLocal private static var insideDelegate = false

    private static func checkEngineScheduling() async {
        let work = $insideDelegate.withValue(true) {
            CloudSyncController.scheduleEngineWork {
                MainActor.assertIsolated()
                precondition(!insideDelegate, "Engine work inherited the delegate context")
            }
        }
        await work.value
        print("CloudKit follow-up work drops delegate context and runs on MainActor")
    }

    static func main() async throws {
        await checkEngineScheduling()
        try await checkCloudPermissions()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        checkMeetingMoves(at: root.appendingPathComponent("moves"))
        let store = MeetingStore(rootURL: root)
        store.createFolder(name: "Test")
        let folder = store.folders[0]
        let source = root.appendingPathComponent("cloud.m4a")
        let file = try AVAudioFile(forWriting: source, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100)!
        buffer.frameLength = 44100
        buffer.floatChannelData![0].update(repeating: 0, count: 44100)
        for _ in 0..<8 { try file.write(from: buffer) }
        file.close()

        let chunker = AudioChunker()
        let chunks = try await chunker.split(sourceURL: source, outputDirectory: root.appendingPathComponent("Chunks"),
                                              targetChunkDuration: 3)
        precondition(chunks.count >= 3 && chunks.first?.originalStart == 0)
        precondition(abs((chunks.last?.originalEnd ?? 0) - 8) < 0.1)
        for (index, chunk) in chunks.enumerated() {
            precondition(chunk.index == index && chunk.duration > 0 && chunk.duration <= 3)
            if index > 0 { precondition(abs(chunk.originalStart - chunks[index - 1].originalEnd) < 0.0001) }
            let actual = try await AVURLAsset(url: chunk.fileURL).load(.duration).seconds
            precondition(abs(actual - chunk.duration) < 0.1)
        }
        print("Silence-aware chunk limits, continuous timeline and exported M4A durations passed")

        let m4a = root.appendingPathComponent("meeting.m4a")
        try await AudioFileStore.writeM4A(source: source, destination: m4a)
        let original = try Data(contentsOf: source)
        let exported = try Data(contentsOf: m4a)
        precondition(original == exported)
        let decoded = try AVAudioFile(forReading: m4a)
        precondition(decoded.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        precondition(abs(Double(decoded.length) / decoded.processingFormat.sampleRate - 8) < 0.1)
        try decoded.read(into: buffer)
        precondition(buffer.frameLength > 0)

        let tone = root.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        var waveSettings = format.settings
        waveSettings[AVLinearPCMIsNonInterleaved] = false
        let stereo = try AVAudioFile(forWriting: tone, settings: waveSettings)
        let signal = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
        signal.frameLength = 48000
        for i in 0..<48000 {
            signal.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.5
            signal.floatChannelData![1][i] = 0
        }
        try stereo.write(from: signal)
        stereo.close()
        let output = root.appendingPathComponent("tone.m4a")
        try await AudioFileStore.writeM4A(source: tone, destination: output)
        let audio = try AVAudioFile(forReading: output)
        precondition(audio.processingFormat.channelCount == 2)
        let result = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 44100)!
        try audio.read(into: result)
        precondition(result.frameLength > 43000)
        precondition((10000..<12000).contains { abs(result.floatChannelData![0][$0]) > 0.2 })
        precondition((10000..<12000).allSatisfy { abs(result.floatChannelData![1][$0]) < 0.05 })
        print("M4A format, duration, resampling and stereo separation passed")

        let batch = MeetingStore(rootURL: root.appendingPathComponent("batch"))
        let second = root.appendingPathComponent("second.m4a")
        try FileManager.default.copyItem(at: source, to: second)
        let broken = root.appendingPathComponent("broken.m4a")
        try Data([0]).write(to: broken)
        var started: [UUID] = []
        var releaseFirst = false
        func process(_ id: UUID) async {
            started.append(id)
            while !releaseFirst { await Task.yield() }
        }
        batch.importAudio(from: [source, broken, second], folderID: batch.createFolder(name: "Batch"), process: process)
        try await waitUntil { batch.importingCount == 0 && started.count == 1 }
        precondition(batch.lastError?.contains("broken.m4a") == true)
        precondition(batch.selectedMeetingID == started.first)
        precondition(batch.meetings.map(\.title) == ["second", "cloud"])
        precondition(batch.queuePosition(for: batch.meetings[0].id) == 1)
        batch.importAudio(from: [tone], folderID: nil, process: process)
        try await waitUntil { batch.waitingCount == 2 }
        precondition(started.count == 1 && batch.meetings[0].folderID == nil)
        precondition(batch.meetings.allSatisfy { batch.hasLocalAudio(for: $0) })
        let imported = batch.meetings[0]
        precondition(imported.audioFileName == "audio.m4a" && imported.title == "tone")
        let stored = try AVAudioFile(forReading: batch.audioURL(for: imported))
        precondition(stored.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        releaseFirst = true
        try await waitUntil { !batch.isBusy }
        precondition(started == batch.meetings.reversed().map(\.id))

        func makeRecord() -> MeetingRecord {
            MeetingRecord(
                folderID: folder.id, title: "会议", duration: 8, audioFileName: "audio.m4a",
                status: .completed, segments: [
                    TranscriptSegment(start: 2, end: 4, text: "First"),
                    TranscriptSegment(start: 5, end: 8, text: "Second")
                ], minutesMarkdown: "# Summary"
            )
        }
        let meeting = makeRecord()
        let other = makeRecord()
        try store.database!.commit(meetings: [meeting, other])
        try store.reloadRemote()
        let probe = TestDownload(source: source, store: store)
        let ensure = Task { await store.ensureAudio(other, downloader: probe) }
        try await waitUntil { probe.gate != nil }
        probe.shouldFail = true
        probe.release()
        let unavailable = await ensure.value
        precondition(!unavailable && probe.calls == 1 && store.lastError != nil)
        store.clearError()
        precondition(store.meetings.allSatisfy { !$0.detailsLoaded })
        let cloud = TestDownload(source: source, store: store)
        let coordinator = PlaybackCoordinator()
        let player = MeetingAudioPlayer()
        func select(_ item: MeetingRecord, _ index: Int) {
            coordinator.play(item, target: .sentence(item.segments[index].id), store: store, sync: cloud, player: player)
        }
        select(meeting, 0)
        try await waitUntil { cloud.gate != nil }
        coordinator.play(meeting, target: .time(4.5), store: store, sync: cloud, player: player)
        select(meeting, 1)
        cloud.release()
        try await waitUntil { !coordinator.isWaiting }
        precondition(cloud.calls == 1 && player.isPlaying && abs(player.currentTime - 5) < 0.2)
        select(meeting, 0)
        try await waitUntil { !coordinator.isWaiting }
        precondition(cloud.calls == 1 && abs(player.currentTime - 2) < 0.2)
        coordinator.play(meeting, target: .time(4.5), store: store, sync: cloud, player: player)
        try await waitUntil { !coordinator.isWaiting }
        precondition(player.preferredSentenceID == nil && abs(player.currentTime - 4.5) < 0.2)
        player.stop()
        let available = await store.ensureAudio(meeting, downloader: probe)
        precondition(available && probe.calls == 1)
        store.selectedMeetingID = meeting.id
        precondition(store.selectedMeeting?.minutesMarkdown == meeting.minutesMarkdown)
        store.selectedMeetingID = nil
        precondition(store.meetings.allSatisfy { !$0.detailsLoaded })
        cloud.shouldFail = true
        select(other, 0)
        try await waitUntil { cloud.gate != nil }
        cloud.release()
        try await waitUntil { !coordinator.isWaiting }
        precondition(coordinator.failure != nil && coordinator.retryTarget == .sentence(other.segments[0].id))
        coordinator.play(other, target: .time(3.5), store: store, sync: cloud, player: player)
        try await waitUntil { cloud.gate != nil }
        cloud.release()
        try await waitUntil { !coordinator.isWaiting }
        precondition(coordinator.retryTarget == .time(3.5) && coordinator.failure != nil)
        cloud.shouldFail = false
        coordinator.play(other, target: coordinator.retryTarget, store: store, sync: cloud, player: player)
        try await waitUntil { cloud.gate != nil }
        coordinator.cancel()
        cloud.release()
        try await waitUntil { store.hasLocalAudio(for: other) }
        try await Task.sleep(for: .milliseconds(100))
        precondition(!player.isPlaying)
        let marked = makeRecord()
        try store.database!.commit(meetings: [marked])
        try store.reloadRemote()
        let markDownload = TestDownload(source: source, store: store)
        coordinator.play(marked, target: .sentence(marked.segments[0].id), store: store, sync: markDownload, player: player)
        try await waitUntil { markDownload.gate != nil }
        coordinator.play(marked, target: .time(6.5), store: store, sync: markDownload, player: player)
        markDownload.release()
        try await waitUntil { !coordinator.isWaiting }
        precondition(markDownload.calls == 1 && player.isPlaying && abs(player.currentTime - 6.5) < 0.2)
        player.stop()
        store.deleteMeeting(marked.id)
        store.permanentlyDeleteMeeting(marked.id)
        store.deleteFolder(folder.id)
        precondition(store.meetings.allSatisfy { $0.folderID == nil && !$0.isDeleted })
        store.deleteMeeting(meeting.id)
        store.restoreMeeting(meeting.id)
        store.permanentlyDeleteMeeting(meeting.id)
        precondition(store.meetings.contains { $0.id == meeting.id } && store.hasLocalAudio(for: meeting))
        store.deleteMeeting(meeting.id)
        precondition(store.hasLocalAudio(for: meeting))
        store.permanentlyDeleteMeeting(meeting.id)
        precondition(!store.hasLocalAudio(for: meeting))
        store.selectedMeetingID = other.id
        let noteID = store.addBlock(to: other.id, anchorTime: 6.5, text: "Follow up")!
        let nextID = store.addBlock(to: other.id, after: noteID, anchorTime: 7.25, text: "Next")!
        store.flushPendingNotifications()
        let reopened = MeetingStore(rootURL: root)
        let saved = reopened.selectedMeeting!.keyNoteBlocks.suffix(2)
        precondition(saved.map(\.id) == [noteID, nextID])
        precondition(saved.compactMap(\.anchorTime) == [6.5, 7.25])
        coordinator.play(other, target: .time(saved.first!.anchorTime!), store: reopened, sync: markDownload, player: player)
        try await waitUntil { !coordinator.isWaiting }
        precondition(player.isPlaying && abs(player.currentTime - 6.5) < 0.2)
        player.stop()
        print("Timed notes, insertion order, reopen and seek passed")
        precondition(reopened.selectedMeeting?.segments == other.segments && reopened.hasLocalAudio(for: other))
        precondition(other.transcriptSRT.contains("00:00:05,000"))
        let pdf = try MeetingPDFExporter.makePDF(title: other.title, metadata: "", markdown: other.minutesMarkdown)
        precondition(pdf.starts(with: Data("%PDF".utf8)))
        print("Latest tap, download reuse, failure, cancellation, deletion, reopen, SRT and PDF passed")
    }
}
