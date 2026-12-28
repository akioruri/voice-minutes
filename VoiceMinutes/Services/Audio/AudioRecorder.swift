import AVFoundation
import Foundation
import Observation

#if os(iOS)
import AVFAudio
#endif

@Observable
final class AudioRecorder {
    private(set) var isRecording = false
    private(set) var interrupted = false
    private(set) var duration: TimeInterval = 0
    private(set) var recordingURL: URL?

    #if os(iOS)
    let liveActivity = RecordingLiveActivity()
    #endif

    var recordingTime: TimeInterval? {
        guard let recorder, recorder.isRecording else { return nil }
        return recorder.currentTime
    }

    private(set) var liveTranscript: RecordingTranscript?
    private var recorder: AVAudioRecorder?
    private var timerTask: Task<Void, Never>?

    func start(at url: URL, preview: () -> ProviderConfiguration? = { nil }) async throws {
        guard !isRecording else {
            return
        }

        let granted = await requestMicrophoneAccess()
        guard granted else {
            throw RecordingError.permissionDenied
        }

        #if os(iOS)
        try configureAudioSession()
        defer {
            if !isRecording {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        #endif

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        recorder.prepareToRecord()

        guard recorder.record() else {
            throw RecordingError.cannotStart
        }

        self.recorder = recorder
        recordingURL = url
        duration = 0
        interrupted = false
        isRecording = true
        if let preview = preview() {
            liveTranscript = RecordingTranscript()
            liveTranscript?.start(preview)
        }
        startTimer()
    }

    @discardableResult
    func stop() -> URL? {
        guard let recorder else {
            return nil
        }

        duration = max(duration, recorder.currentTime)
        liveTranscript?.stop()
        liveTranscript = nil
        recorder.stop()
        recorder.isMeteringEnabled = false
        self.recorder = nil
        isRecording = false

        timerTask?.cancel()
        timerTask = nil
        duration = max(duration, recorder.currentTime)

        #if os(iOS)
        liveActivity.end()
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
        #endif

        defer { recordingURL = nil }
        return recordingURL
    }

    func cancel() {
        timerTask?.cancel()
        timerTask = nil
        liveTranscript?.stop()
        liveTranscript = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        duration = 0

        if let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
        }

        recordingURL = nil

        #if os(iOS)
        liveActivity.end()
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
        #endif
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))

                guard !Task.isCancelled, let self, self.isRecording else { return }
                guard let time = self.recordingTime else {
                    self.liveTranscript?.fail()
                    self.interrupted = true
                    #if os(iOS)
                    self.liveActivity.end()
                    #endif
                    return
                }
                self.duration = time
                #if os(iOS)
                self.liveActivity.update()
                #endif
            }
        }
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    #if os(iOS)
    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
    }
    #endif
}

// MARK: - Errors

enum RecordingError: LocalizedError {
    case permissionDenied
    case cannotStart

    var errorDescription: String? {
        let language = InterfaceLanguage.current

        switch self {
        case .permissionDenied:
            return language.text("recording.error.permissionDenied")
        case .cannotStart:
            return language.text("recording.error.cannotStart")
        }
    }
}

// MARK: - OpenAI recording preview

/// This tap is independent of the on-disk recorder. A failed preview never stops it.
@Observable
final class RecordingTranscript {
    static let preference = "openAIRecordingPreview"
    private(set) var transcript = LiveTranscriptText()
    private(set) var status = "recording.liveConnecting"
    private var engine: AVAudioEngine?
    private var socket: URLSessionWebSocketTask?
    private var task: Task<Void, Never>?

    isolated deinit {
        stop()
    }

    func start(_ configuration: ProviderConfiguration) {
        do {
            let configuration = configuration.normalized
            guard !configuration.apiKey.isEmpty, let base = configuration.serviceURL,
                  var endpoint = URLComponents(url: base, resolvingAgainstBaseURL: false),
                  endpoint.scheme?.lowercased() == "https" else { throw URLError(.badURL) }
            endpoint.scheme = "wss"
            endpoint.path += endpoint.path.hasSuffix("/") ? "realtime" : "/realtime"
            endpoint.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
            guard let url = endpoint.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            let encoder = try LivePCMEncoder(format)
            let (audio, sink) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(100))
            if #available(macOS 27, iOS 27, *) {
                try input.installAudioTap(onBus: 0, bufferSize: 2400, format: format) { buffer, _ in
                    encoder.push(AVAudioPCMBuffer(copying: buffer), to: sink)
                }
            } else {
                input.installTap(onBus: 0, bufferSize: 2400, format: format, block: encoder.tap(sink))
            }
            self.engine = engine
            try engine.start()

            let socket = AITransport.session.webSocketTask(with: request)
            self.socket = socket
            socket.resume()
            task = Task { [weak self] in
                do {
                    try await socket.send(.string(Self.sessionUpdate))
                    var sender: Task<Void, Never>?
                    defer { sender?.cancel() }
                    while !Task.isCancelled {
                        let data: Data
                        switch try await socket.receive() {
                        case .string(let value): data = Data(value.utf8)
                        case .data(let value): data = value
                        @unknown default: throw URLError(.cannotParseResponse)
                        }
                        guard let self, !Task.isCancelled else { return }
                        let event = try JSONDecoder().decode(LiveTranscriptText.Event.self, from: data)
                        if event.type == "session.updated", sender == nil {
                            self.status = "recording.live"
                            sender = Task { [weak self] in
                                do {
                                    var turn = LiveAudioTurn()
                                    for try await pcm in audio {
                                        try Task.checkCancellation()
                                        try await socket.send(.string(#"{"type":"input_audio_buffer.append","audio":"\#(pcm.base64EncodedString())"}"#))
                                        if turn.shouldCommit(pcm) {
                                            try await socket.send(.string(#"{"type":"input_audio_buffer.commit"}"#))
                                        }
                                    }
                                } catch {
                                    if !Task.isCancelled { self?.fail() }
                                }
                            }
                        } else {
                            try self.transcript.apply(event)
                        }
                    }
                } catch {
                    if !Task.isCancelled { self?.fail() }
                }
            }
        } catch {
            fail()
        }
    }

    static let sessionUpdate = """
    {"type":"session.update","session":{"type":"transcription","audio":{"input":{
      "format":{"type":"audio/pcm","rate":24000},
      "transcription":{"model":"gpt-live-transcribe"},"turn_detection":null
    }}}}
    """

    func fail() {
        status = "recording.liveFailed"
        stop()
    }

    func stop() {
        task?.cancel()
        task = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}

struct LiveTranscriptText {
    struct Event: Decodable {
        let type: String
        let item_id: String?
        let previous_item_id: String?
        let delta: String?
        let transcript: String?
    }

    private var order: [String] = []
    private var predecessor: [String: String] = [:]
    private var seen = Set<String>()
    private var text: [String: String] = [:]
    private var completed = Set<String>()
    var value: String { order.compactMap { text[$0] }.joined(separator: "\n") }

    mutating func apply(_ event: Event) throws {
        switch event.type {
        case "error", "conversation.item.input_audio_transcription.failed":
            throw URLError(.badServerResponse)
        case "input_audio_buffer.committed", "conversation.item.input_audio_transcription.delta",
             "conversation.item.input_audio_transcription.completed":
            guard let id = event.item_id else { return }
            if seen.insert(id).inserted { order.append(id) }
            if let previous = event.previous_item_id, previous != id, predecessor[id] != previous {
                // A commit may arrive before its predecessor. Reserve the missing turn
                // and move any known followers together when the chain connects.
                predecessor[id] = previous
                if seen.insert(previous).inserted { order.append(previous) }
                var group: [String] = [id]
                var members: Set<String> = [id]
                if let index = order.firstIndex(of: id) {
                    for candidate in order.dropFirst(index + 1) {
                        guard predecessor[candidate] == group.last else { break }
                        group.append(candidate)
                        members.insert(candidate)
                    }
                }
                if !members.contains(previous) {
                    order.removeAll { members.contains($0) }
                    if let index = order.firstIndex(of: previous) {
                        order.insert(contentsOf: group, at: index + 1)
                    }
                }
            }
            if let final = event.transcript {
                text[id] = final
                completed.insert(id)
            } else if let delta = event.delta, !completed.contains(id) {
                text[id, default: ""] += delta
            }
        default: break
        }
    }
}

/// gpt-live-transcribe uses client-side turn boundaries, measured in 24 kHz samples.
struct LiveAudioTurn {
    private var samples = 0
    private var silence = 0
    private var heardSpeech = false

    mutating func shouldCommit(_ data: Data) -> Bool {
        let count = data.count / 2
        guard count > 0 else { return false }
        let energy = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).reduce(0.0) { $0 + Double($1) * Double($1) }
        }
        samples += count
        if energy > Double(count) * 300 * 300 {
            silence = 0
            heardSpeech = true
        } else {
            silence += count
        }
        guard samples >= 24_000 * 20 || (heardSpeech && silence >= 14_400) else { return false }
        self = LiveAudioTurn()
        return true
    }
}

/// The input tap invokes this converter serially on the audio callback thread.
nonisolated final class LivePCMEncoder: @unchecked Sendable {
    private let converter: AVAudioConverter

    init(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw URLError(.cannotDecodeContentData)
        }
        self.converter = converter
    }

    func tap(_ sink: AsyncThrowingStream<Data, Error>.Continuation) -> AVAudioNodeTapBlock {
        { [self] buffer, _ in push(buffer, to: sink) }
    }

    func push(_ buffer: AVAudioPCMBuffer, to sink: AsyncThrowingStream<Data, Error>.Continuation) {
        do {
            let data = try encode(buffer)
            if !data.isEmpty, case .dropped = sink.yield(data) {
                sink.finish(throwing: URLError(.timedOut))
            }
        } catch { sink.finish(throwing: error) }
    }

    func encode(_ input: AVAudioPCMBuffer) throws -> Data {
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 24000 / input.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw URLError(.cannotDecodeContentData)
        }
        var supplied = false
        let result = converter.convert(to: output, error: nil) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard result != .error, let samples = output.int16ChannelData else {
            throw URLError(.cannotDecodeContentData)
        }
        return Data(bytes: samples[0], count: Int(output.frameLength) * 2)
    }
}
