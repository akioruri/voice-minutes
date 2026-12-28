import AVFoundation
import CloudKit
import Foundation
import SQLite3

/// Standalone checks with synthetic silence and a temporary library. No iCloud account required.
@main
struct LibraryDatabaseTests {
    static func expectFailure(_ operation: () throws -> Void) {
        do {
            try operation()
            fatalError("Operation unexpectedly succeeded")
        } catch {}
    }

    @MainActor
    static func checkRecordingControls() {
        var controls = RecordingActionState()
        let now = Date()
        precondition(controls.receive("mark", now: now) == .mark)
        precondition(controls.receive("mark", now: now) == .ignore)
        precondition(controls.receive("stop", now: now) == .refresh)
        let first = controls.confirmation!
        precondition(controls.receive("stop", now: now) == .ignore)
        precondition(controls.receive("cancel", now: now) == .refresh)
        precondition(controls.receive(first, now: now) == .ignore)
        precondition(controls.receive("stop", now: now) == .refresh)
        let expired = controls.confirmation!
        precondition(controls.receive(first, now: now) == .ignore)
        precondition(controls.receive(expired, now: now.addingTimeInterval(9)) == .refresh)
        precondition(controls.receive("stop", now: now) == .refresh)
        let last = controls.confirmation!
        precondition(controls.receive(last, now: now) == .stop)
        precondition(controls.receive(last, now: now) == .ignore)
        print("Live Activity marks, cancel, timeout and single-use stop passed")
    }

    @MainActor
    static func checkLiveTranscript() throws {
        var transcript = LiveTranscriptText()
        func apply(_ json: String) throws {
            try transcript.apply(JSONDecoder().decode(LiveTranscriptText.Event.self, from: Data(json.utf8)))
        }
        try apply(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"你"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"好"}"#)
        precondition(transcript.value == "你好")
        try apply(#"{"type":"input_audio_buffer.committed","item_id":"b","previous_item_id":"a"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"b","transcript":"再见"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"您好。"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"好"}"#)
        precondition(transcript.value == "您好。\n再见")
        try apply(#"{"type":"input_audio_buffer.committed","item_id":"e","previous_item_id":"d"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e","transcript":"E"}"#)
        try apply(#"{"type":"input_audio_buffer.committed","item_id":"d","previous_item_id":"c"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"d","transcript":"D"}"#)
        try apply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"c","transcript":"C"}"#)
        try apply(#"{"type":"input_audio_buffer.committed","item_id":"c","previous_item_id":"b"}"#)
        precondition(transcript.value == "您好。\n再见\nC\nD\nE")
        expectFailure { try apply(#"{"type":"error"}"#) }
        _ = try JSONSerialization.jsonObject(with: Data(RecordingTranscript.sessionUpdate.utf8))
        for rate in [44100.0, 48000.0] {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate / 10))!
            input.frameLength = input.frameCapacity
            for channel in 0..<2 {
                for i in 0..<Int(input.frameLength) {
                    input.floatChannelData![channel][i] = 0.2 * sin(Float(i) * 0.1)
                }
            }
            let encoder = try LivePCMEncoder(format)
            var turn = LiveAudioTurn()
            var bytes = 0
            for _ in 0..<10 {
                let pcm = try encoder.encode(input)
                bytes += pcm.count
                precondition(!turn.shouldCommit(pcm))
            }
            precondition(abs(bytes - 48000) < 256)
            precondition(turn.shouldCommit(Data(count: 28800)))
            precondition(!turn.shouldCommit(Data(count: 28800)))
        }
        print("Live transcription events, PCM conversion and turn detection passed")
    }

    @MainActor
    static func checkTranscriptRecoveryAndExports(at root: URL) async throws {
        let chunk = AudioChunk(index: 7, fileURL: root, originalStart: 10, duration: 8)
        let input = CloudTranscriptionResponse(model: nil, text: nil, language: nil, duration: nil, segments: [
            .init(text: "First", start: 0, end: 1),
            .init(text: "A", start: nil, end: nil, speakerID: "1"),
            .init(text: "BCD", start: 4, end: 3, speakerID: "2"),
            .init(text: "Last", start: 5, end: 5.05),
            .init(text: "Tail", start: 80, end: 90)
        ])
        let cues = ChunkTranscriber.globalSegments(from: input, chunk: chunk)
        precondition(cues.map(\.text) == ["First", "A", "BCD", "Last", "Tail"])
        precondition(cues.map(\.estimated) == [false, true, true, false, true])
        precondition(cues[1].start == 11 && cues[1].end == 12 && cues[1].speakerID == "1")
        precondition(cues[2].end == 15 && cues[3].end == 15.05 && cues[4].end == 18)
        precondition(cues.allSatisfy { $0.start < $0.end && $0.start >= 10 && $0.end <= 18 })
        let srt = SRTBuilder.make(from: cues + [
            TranscriptSegment(start: 18, end: 19, text: "Line 1\r\n \rLine 2"),
            TranscriptSegment(start: .infinity, end: .infinity, text: "Invalid")
        ])
        let parsed = CloudSRTParser.parse(srt)
        precondition(parsed.count == 6 && parsed.last?.text == "Line 1\nLine 2")
        precondition(parsed[3].end == 15.05 && parsed[4].start == 15.05)
        for stamp in ["00:60:00", "00:00:nan", "00:00:inf", "00::00:00", "-1:00:00", "00:00:03"] {
            precondition(CloudSRTParser.parse("\(stamp) --> 00:00:02,000\rTest").isEmpty)
        }
        let service = CloudAIService(provider: .mistral, configuration: AIProvider.mistral.defaultConfiguration)
        for invalid in ["<html>Unavailable</html>", "{broken", #"{"segments":[{"text":" "} ]}"#, "data: [DONE]"] {
            expectFailure { _ = try service.decodeTranscript(Data(invalid.utf8)) }
        }
        let plain = try service.decodeTranscript(Data("A plain response".utf8))
        precondition(plain.text == "A plain response")
        var meeting = MeetingRecord(title: "Example", duration: 18, audioFileName: "audio.m4a",
                                    status: .failed, segments: cues)
        precondition(meeting.availableExports == [.srt, .m4a])
        meeting.minutesMarkdown = "Minutes"
        precondition(meeting.availableExports == [.pdf, .markdown, .srt, .m4a])
        meeting.deletedAt = .now
        precondition(meeting.availableExports.isEmpty)
        let source = root.appendingPathComponent("new.srt")
        let target = root.appendingPathComponent("existing.srt")
        try Data("original".utf8).write(to: target)
        do {
            try await SystemFileExporter.writeExport(from: source, to: target)
            preconditionFailure("Missing export should fail")
        } catch {
            let previous = try Data(contentsOf: target)
            precondition(previous == Data("original".utf8))
        }
        try Data(srt.utf8).write(to: source)
        try await SystemFileExporter.writeExport(from: source, to: target)
        let output = try Data(contentsOf: target)
        precondition(output == Data(srt.utf8))
        print("Partial timestamps, malformed responses, subtitle round trip and atomic export passed")
    }

    @MainActor
    static func checkChatEffort() throws {
        let cases: [(AIProvider, String, ReasoningEffort, String?)] = [
            (.openAI, "gpt-5.4-mini", .automatic, nil),
            (.openAI, "gpt-5.4-mini-2026-03-17", .xhigh, "xhigh"),
            (.openAI, "gpt-5-mini", .minimal, "minimal"),
            (.openAI, "gpt-5-mini", .none, nil),
            (.openAI, "gpt-4o", .high, nil),
            (.openAI, "o3-mini", .xhigh, nil),
            (.miniMax, "MiniMax-M3.1-Flash", .max, "max"),
            (.mistral, "mistral-small-latest", .none, "none"),
            (.mistral, "mistral-large-4", .none, nil),
            (.openAICompatible, "custom", .medium, "medium")
        ]
        for (provider, model, effort, expected) in cases {
            var config = provider.defaultConfiguration
            config.baseURL = "https://example.test/v1"
            config.apiKey = String(repeating: "k", count: 512)
            config.summaryModel = model
            config.reasoningEffort = effort
            let service = CloudAIService(provider: provider, configuration: config)
            let request = try service.chatRequest(systemPrompt: "system", userPrompt: "user")
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(body["reasoning_effort"] as? String == expected)
            precondition(body.keys.contains("reasoning_effort") == (expected != nil))
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + config.apiKey)
        }
        let parts = #"[{"type":"thinking","text":"private"},{"type":"text","text":"A"},{"type":"text","text":"B"}]"#
        for content in [parts, #""AB""#] {
            let data = Data(#"{"choices":[{"message":{"content":\#(content)}}]}"#.utf8)
            let answer = try CloudAIService.chatContent(from: data)
            precondition(answer == "AB")
        }
    }

    @MainActor
    static func checkRecognitionLanguages() {
        let locales = ["en_GB", "zh_CN", "en_US", "ja_JP", "zh-Hans-CN", "zh_TW"].map { Locale(identifier: $0) }
        let installed = [Locale(identifier: "zh_CN"), Locale(identifier: "en_US")]
        precondition(LocalSpeechTranscriber.isInstalled(Locale(identifier: "zh-Hans-CN"), in: installed))
        precondition(LocalSpeechTranscriber.isInstalled(Locale(identifier: "en-US"), in: installed))
        precondition(!LocalSpeechTranscriber.isInstalled(Locale(identifier: "en-GB"), in: installed))
        precondition(!LocalSpeechTranscriber.isInstalled(Locale(identifier: "ja-JP"), in: installed))
        let options = RecognitionLanguage.choices(supported: locales, selected: "zh_CN", language: .simplifiedChinese)
        precondition(options.prefix(3).map(\.name) == ["中文", "英文", "日文"])
        precondition(options.prefix(3).map(\.id) == ["zh_CN", "en-US", "ja-JP"])
        precondition(options.count == 5 && Set(options.map(\.name)).count == 5)
        precondition(options.contains { $0.id == "en-GB" } && options.contains { $0.id == "zh-TW" })
        let legacy = RecognitionLanguage.choices(supported: [], selected: "fr-FR", language: .english)
        precondition(legacy.contains { $0.id == "fr-FR" && $0.name == "French" })
        let empty = RecognitionLanguage.choices(supported: [], selected: "", language: .japanese)
        precondition(empty.contains { $0.id.isEmpty } && empty.contains { $0.name == "日本語" })
    }

    @MainActor
    static func checkChunkTimeline() throws {
        checkRecognitionLanguages()
        try checkChatEffort()
        func service(_ provider: AIProvider, _ model: String, _ enabled: Bool) -> CloudAIService {
            var config = provider.defaultConfiguration
            config.transcriptionModel = model
            return CloudAIService(provider: provider, configuration: config, distinguishSpeakers: enabled)
        }
        for provider in AIProvider.allCases {
            var config = provider.defaultConfiguration
            config.baseURL = "https://example.test/custom/v1/"
            config.apiKey = "test-key"
            let request = try CloudAIService(provider: provider, configuration: config).modelListRequest()
            precondition(request.url?.absoluteString == "https://example.test/custom/v1/models")
            precondition(request.httpMethod == "GET")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        }
        var config = AIProvider.openAICompatible.defaultConfiguration
        config.apiKey = " test-key\n"
        config.baseURL = " https://example.test/v1/ "
        config.transcriptionModel = " "
        precondition(!config.isConfigured(for: \.transcriptionModel) && config.isConfigured(for: \.summaryModel))
        config.transcriptionModel = "whisper-1"
        config.summaryModel = ""
        precondition(config.isConfigured(for: \.transcriptionModel) && !config.isConfigured(for: \.summaryModel))
        let cleaned = try CloudAIService(provider: .openAICompatible, configuration: config).modelListRequest()
        precondition(cleaned.url?.absoluteString == "https://example.test/v1/models")
        precondition(cleaned.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        for invalid in ["relative", "http://example.test", "https://", "ftp://example.test", "https://name@example.test",
                        "https://example.test/?key=value", "https://example.test/#fragment"] {
            config.baseURL = invalid
            precondition(!config.isConfigured(for: \.transcriptionModel))
            expectFailure { _ = try CloudAIService(provider: .openAICompatible, configuration: config).modelListRequest() }
        }
        let modelResponse = Data(#"{"data":[{"id":"z"},{"id":" new/model "},{"id":"z"},{"id":" "}]}"#.utf8)
        let ids = try CloudAIService.modelIDs(from: modelResponse)
        precondition(ids == ["new/model", "z"])
        precondition((try? CloudAIService.modelIDs(from: Data("{}".utf8))) == nil)
        let mistral = service(.mistral, "voxtral-mini-transcribe-3", true)
        precondition(mistral.transcriptionFields["diarize"] == "true")
        precondition(mistral.transcriptionFields["timestamp_granularities"] == "segment")
        precondition(service(.mistral, "voxtral-mini-latest", false).transcriptionFields["diarize"] == "false")
        let whisper = service(.openAI, "whisper-1", true)
        precondition(!whisper.distinguishSpeakers && whisper.transcriptionFields["response_format"] == "verbose_json")
        precondition(whisper.transcriptionFields["stream"] == nil)
        precondition(service(.openAICompatible, "gpt-transcribe", false).transcriptionFields["stream"] == nil)
        for model in ["gpt-transcribe", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", AIProvider.speakerModel] {
            precondition(service(.openAI, model, true).transcriptionFields["stream"] == "true")
        }
        var stream = TranscriptStream()
        for line in [
            #"{"type":"transcript.text.delta","delta":"你"}"#,
            #"{"type":"transcript.text.delta","delta":"好"}"#,
            #"{"type":"transcript.text.segment","speaker":"A","start":0,"end":1,"text":"你好。"}"#
        ] {
            let partial = try stream.consume(Data(line.utf8))
            precondition(partial == nil)
        }
        precondition(stream.preview == "你好")
        let done = try stream.consume(Data(#"{"type":"transcript.text.done","text":"你好。"}"#.utf8))
        precondition(done?.text == "你好。" && done?.segments?.first?.speakerID == "A")
        precondition(done?.segments?.first?.end == 1)
        expectFailure { _ = try stream.consume(Data(#"{"type":"error","message":"failed"}"#.utf8)) }
        precondition(service(.openAI, "gpt-transcribe", false).transcriptionFields["response_format"] == "json")
        for provider in [AIProvider.openAI, .openAICompatible] {
            let fields = service(provider, AIProvider.speakerModel, true).transcriptionFields
            precondition(fields["response_format"] == "diarized_json" && fields["chunking_strategy"] == "auto")
            precondition(service(provider, AIProvider.speakerModel, false).transcriptionFields["response_format"] == "json")
        }
        precondition(service(.miniMax, "asr-1.0", false).transcriptionFields["timestamp_level"] == "sentence")

        let chunk = AudioChunk(
            index: 1, fileURL: URL(fileURLWithPath: "chunk.m4a"),
            originalStart: 60, duration: 10
        )
        let json = #"{"segments":[{"text":" hello ","start":2,"end":12,"speaker":"A"}]}"#
        let response = try JSONDecoder().decode(CloudTranscriptionResponse.self, from: Data(json.utf8))
        let timed = ChunkTranscriber.globalSegments(from: response, chunk: chunk)
        precondition(timed.count == 1 && timed[0].start == 62 && timed[0].end == 70)
        precondition(timed[0].text == "hello" && timed[0].speakerID == "A" && !timed[0].estimated)

        let plain = CloudTranscriptionResponse(
            model: nil, text: "hello", language: nil, duration: nil, segments: nil
        )
        let numeric = #"{"segments":[{"text":"hello","start":1,"end":3,"speaker_id":0}]}"#
        let responseWithID = try JSONDecoder().decode(CloudTranscriptionResponse.self, from: Data(numeric.utf8))
        let labeled = ChunkTranscriber.globalSegments(from: responseWithID, chunk: chunk, multipleChunks: true)
        precondition(labeled.first?.speakerID == "2·0" && SRTBuilder.make(from: labeled).contains("[2·0] hello"))
        let stripped = ChunkTranscriber.globalSegments(from: responseWithID, chunk: chunk, distinguishSpeakers: false)
        precondition(stripped.count == 1 && stripped[0].speakerID == nil && stripped[0].attributedText == "hello")
        precondition(stripped[0].start == labeled[0].start && stripped[0].end == labeled[0].end)
        print("Model choices, provider parameters, speaker labels and SRT passed")
        let fallback = ChunkTranscriber.globalSegments(from: plain, chunk: chunk)
        precondition(fallback.count == 1 && fallback[0].estimated && fallback[0].text == "hello")
        precondition(fallback[0].start == 60 && fallback[0].end == 70)
    }

    @MainActor
    static func checkInterruptedWork(_ meeting: MeetingRecord, root: URL) throws {
        let folder = root.appendingPathComponent("early-exit")
        let store = MeetingStore(rootURL: folder)
        let empty = store.beginRecording(folderID: nil)!
        precondition(store.hasWorkInProgress && !store.hasInterruptedDrafts)
        store.cancelRecording(meetingID: empty)
        let afterCancel = try store.database!.uploadWindow(audio:true,excluding:[])
        let deleted = try store.database!.removed(RecordKey("Meeting",empty))
        precondition(store.meetings.isEmpty && afterCancel.isEmpty && !deleted)
        precondition(!store.hasWorkInProgress && !store.hasInterruptedDrafts)
        let id = store.beginRecording(folderID: nil)!
        store.recordingMeetingID = id
        store.deleteMeeting(id)
        precondition(store.selectedMeeting?.isDeleted == false)
        store.recordingMeetingID = nil
        store.clearError()
        let note = store.addBlock(to: id, text: "typed before permission was resolved")!
        store.deleteMeeting(id)
        store.permanentlyDeleteMeeting(id)
        store.emptyTrash()
        precondition(store.meetings.first?.id == id && !store.canSwitchAccount)
        store.restoreMeeting(id)
        store.cancelRecording(meetingID: id)
        let saved = MeetingStore(rootURL: folder)
        precondition(saved.selectedMeeting?.keyNoteBlocks.first?.id == note)
        precondition(saved.selectedMeeting?.status == .failed && saved.canSwitchAccount)
        let draftQueue = try saved.database!.uploadWindow(audio:true,excluding:[])
        precondition(saved.hasInterruptedDrafts && !saved.hasWorkInProgress && draftQueue.isEmpty)
    }

    @MainActor
    static func checkDatabaseFull(_ meeting: MeetingRecord, root: URL) throws {
        let db = try LibraryDatabase(url: root.appendingPathComponent("capacity.sqlite"))
        var committed = meeting
        committed.keyNoteBlocks[0].text = "preserved original"
        try db.commit(meetings: [committed])
        let name = RecordKey("Meeting",meeting.id).name
        let revision = try db.pending(name)!.revision
        var maxPages = 0
        try db.run("PRAGMA page_count") { maxPages = Int(sqlite3_column_int64($0, 0)) }
        precondition(maxPages > 0)
        try db.run("PRAGMA max_page_count = \(maxPages)") { row in
            precondition(sqlite3_column_int64(row, 0) == maxPages)
        }
        var next = committed
        next.keyNoteBlocks[0].text = "new text " + String(repeating: "storage test ", count: 32_768)
        next.touch()
        do {
            try db.commit(meetings: [next])
            fatalError("Expected the isolated page limit to reject a large update")
        } catch let failure as LibraryDatabase.DatabaseError {
            precondition(failure.code == SQLITE_FULL)
        }
        precondition(db.meetings[meeting.id] == committed)
        let reopened = try LibraryDatabase(url: db.url)
        let restored = try reopened.expanded(reopened.meetings[meeting.id]!)
        let originalJob = try reopened.pending(name)
        precondition(restored.keyNoteBlocks.first?.text == committed.keyNoteBlocks.first?.text && restored.title == committed.title && originalJob?.revision == revision)
        func matches(_ text: String) throws -> [UUID] {
            try LibraryDatabase.page(text, at: db.url, selection: .all, limit: 5, offset: 0)
        }
        let previous = try matches("preserved original")
        let rejected = try matches("new text")
        precondition(previous == [meeting.id] && rejected.isEmpty)
        try db.run("PRAGMA max_page_count = 100000")
        try db.commit(meetings: [next])
        let updatedJob = try db.pending(name)
        let latest = try matches("new text")
        precondition(updatedJob?.revision != revision && latest == [meeting.id])
        try db.run("INSERT INTO contentSearch(contentSearch,rank) VALUES('integrity-check',1)")
        try db.run("PRAGMA foreign_key_check") { _ in fatalError("Broken foreign key after capacity retry") }
        try db.run("PRAGMA integrity_check") { precondition(db.text($0, 0) == "ok") }
        print("SQLITE_FULL rolled back the note, FTS and outbox together and retry passed integrity checks")
    }

    @MainActor
    static func checkAccountLibraries(_ meeting: MeetingRecord, root: URL) throws {
        let suite = "VoiceMinutes.Tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = root.appendingPathComponent("accounts-test", isDirectory: true)
        let accounts = LibraryAccounts(current: base, defaults: defaults)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let c = String(repeating: "c", count: 64)
        let first = MeetingStore(rootURL: base).database!
        try accounts.bind(a, to: first)
        try first.commit(meetings: [meeting])
        let outbox = try first.pending(RecordKey("Meeting",meeting.id).name)!.revision
        let disabled = try first.pendingCounts(audio: false)
        let enabled = try first.pendingCounts(audio: true)
        precondition(disabled.metadata > 1 && disabled.audio == 0 && disabled.pausedAudio == 0)
        precondition(enabled.metadata == disabled.metadata && enabled.audio == 0 && enabled.pausedAudio == 0)
        let token = Data("token-A".utf8)
        try first.saveEngineState(token, for: a)
        expectFailure { try accounts.bind(b, to: first) }
        expectFailure { try first.saveEngineState(Data(), for: b) }
        expectFailure { _ = try first.engineState(for: b) }
        let target = try accounts.destination(for: b, from: first)
        precondition(target == accounts.root(b))
        let second = MeetingStore(rootURL: target).database!
        try accounts.bind(b, to: second)
        let bState = try second.engineState(for: b)
        precondition(second.meetings.isEmpty && bState == nil)
        precondition(defaults.string(forKey: CloudEntitlements.activeAccountKey) == b)
        // Defaults lost, stale or from another backup. Neither may move a library.
        defaults.removePersistentDomain(forName: suite)
        defaults.set(b, forKey: CloudEntitlements.primaryAccountKey)
        let found = try accounts.destination(for: a, from: second)
        precondition(found == base)
        expectFailure { try accounts.bind(a, to: second) }
        try accounts.bind(a, to: first)
        let recovered = try first.pending(RecordKey("Meeting",meeting.id).name)
        let state = try first.engineState(for: a)
        precondition(recovered?.revision == outbox && state == token)
        try first.run("UPDATE syncState SET value=? WHERE key='engineState'", [Data("corrupt".utf8)])
        expectFailure { _ = try first.engineState(for:a) }
        try first.saveEngineState(token, for: a)
        precondition(defaults.string(forKey: CloudEntitlements.activeAccountKey) == nil)
        let stale = MeetingStore(rootURL: accounts.root(c)).database!
        expectFailure { try accounts.bind(b, to: stale) }
        let unbound = try stale.accountOwner()
        precondition(unbound == nil)
        try accounts.bind(c, to: stale)
        let newBase = root.appendingPathComponent("partial", isDirectory: true)
        let partial = LibraryAccounts(current: newBase, defaults: defaults)
        let named = MeetingStore(rootURL: partial.root(b)).database!
        try partial.bind(b, to: named)
        defaults.removePersistentDomain(forName: suite)
        let empty = MeetingStore(rootURL: newBase).database!
        let existing = try partial.destination(for: b, from: empty)
        precondition(existing == partial.root(b))
        expectFailure { try partial.bind(b, to: empty) }
        defaults.set(a, forKey: CloudEntitlements.primaryAccountKey)
        expectFailure { try partial.bind(c, to: empty) }
        try partial.bind(a, to: empty)
        let reinstall = try empty.engineState(for: a)
        precondition(reinstall == nil)
        let retired = MeetingStore(rootURL: base)
        retired.retire()
        retired.renameMeeting(meeting.id, title: "stale window")
        let latest = MeetingStore(rootURL: base)
        precondition(latest.meetings.first?.title == meeting.title)
        let persisted = try latest.database?.pending(RecordKey("Meeting",meeting.id).name)
        precondition(persisted?.revision == outbox)
        try first.pauseAfterPurge(metadata: false, audio: true)
        try first.resetPurgedZones(localAudio: [])
        let invalidated = try first.engineState(for: a)
        precondition(invalidated == nil)
        print("Account routing, partial restores, offline outbox and engine state isolation passed")
    }

    @MainActor
    static func checkRateLimits() async throws {
        precondition(AIProvider.mistral.maximumConcurrentRequests == 1)
        func simulate(_ codes: [Int], provider: AIProvider = .mistral, header: String? = nil) async throws -> [TimeInterval] {
            var delays: [TimeInterval] = []
            var index = 0
            let result = try await CloudAIService.performRequest(
                provider: provider, sleep: { delays.append($0) }
            ) {
                defer { index += 1 }
                return (Data(), HTTPURLResponse(
                    url: URL(string: "https://example.invalid")!,
                    statusCode: codes[index], httpVersion: nil,
                    headerFields: header.map { ["Retry-After": $0] }
                )!)
            }
            precondition(index == codes.count)
            precondition((result.1 as? HTTPURLResponse)?.statusCode == codes.last)
            return delays
        }
        var config = AIProvider.openAI.defaultConfiguration
        config.transcriptionModel = AIProvider.speakerModel
        let service = CloudAIService(provider: .openAI, configuration: config, distinguishSpeakers: true)
        var attempts = 0
        var discarded = 0
        let (_, response) = try await service.performStreamingUpload(
            fileData: Data("test-audio".utf8), sleep: { _ in }, discard: { _ in discarded += 1 }
        ) { request in
            let body = String(decoding: request.httpBody!, as: UTF8.self)
            precondition(body.contains("test-audio") && body.contains("diarized_json"))
            precondition(body.contains("name=\"stream\"") == (attempts == 0))
            precondition((request.value(forHTTPHeaderField: "Accept") == "text/event-stream") == (attempts == 0))
            attempts += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: attempts == 1 ? 500 : 200,
                                            httpVersion: nil, headerFields: nil)!)
        }
        precondition(attempts == 2 && discarded == 1 && (response as? HTTPURLResponse)?.statusCode == 200)
        let transient = try await simulate([500, 503, 200], provider: .openAI, header: "3")
        let failed = try await simulate([500, 500, 500], provider: .openAI)
        let badRequest = try await simulate([400], provider: .openAI)
        precondition(transient == [3, 4] && failed == [2, 4] && badRequest.isEmpty)
        let empty = CloudAIError.http(provider: "OpenAI", statusCode: 500, message: "  ")
        precondition(empty.localizedDescription.contains(InterfaceLanguage.current.text("cloud.error.server")))
        print("OpenAI server error recovery, retry bounds and empty error detail passed")
        let recovered = try await simulate([429, 429, 200], header: "3")
        let persistent = try await simulate(Array(repeating: 429, count: 6))
        let excessive = try await simulate([429], header: "121")
        let unauthorized = try await simulate([401])
        precondition(recovered == [3, 4] && persistent == [2, 4, 8, 16, 32])
        precondition(excessive.isEmpty && unauthorized.isEmpty)
        print("Mistral rate limit recovery and retry bounds passed")
    }

    @MainActor
    static func checkImmediateEdits(_ meeting: MeetingRecord, root: URL) throws {
        let directory = root.appendingPathComponent("edits")
        let store = MeetingStore(rootURL: directory)
        try store.database!.commit(meetings:[meeting])
        try store.reloadRemote()
        let id = meeting.id
        precondition(store.meetings.first?.detailsLoaded == false)
        var signals = 0
        store.libraryDidChange = { signals += 1 }
        let note = store.addBlock(to: id, text: "draft")!
        store.updateBlockText("last keystroke", blockID: note, meetingID: id)
        store.updateMarkLabel("offline mark", markID: meeting.marks[0].id, meetingID: id)
        precondition(signals == 0)
        let db = try LibraryDatabase(url: store.database!.url)
        let restored = try db.expanded(db.meetings[id]!)
        let pending = try db.pending(RecordKey("Annotation",note).name)
        precondition(restored.keyNoteBlocks.count == meeting.keyNoteBlocks.count + 1)
        precondition(restored.keyNoteBlocks.last?.text == "last keystroke" && restored.segments.map(\.text) == meeting.segments.map(\.text))
        precondition(restored.marks[0].label == "offline mark" && pending?.removing == false)
        // A later rejected transaction must not roll back already visible typing.
        precondition(store.addMark(to: id, time: -.infinity) == nil)
        precondition(store.meetings.first?.keyNoteBlocks.last?.text == "last keystroke")
        store.flushPendingNotifications()
        precondition(signals == 1)
        store.cancelRecording(meetingID: id)
        precondition(store.meetings.first?.id == id)
        let audio = store.audioURL(for: meeting)
        let unknown = directory.appendingPathComponent("Meetings/" + UUID().uuidString + "/audio.m4a")
        for url in [audio, unknown] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        // Simulate process death immediately after the SQLite delete.
        try store.database!.commit(deletedMeetings: [id])
        let restarted = MeetingStore(rootURL: directory)
        precondition(restarted.meetings.isEmpty && !FileManager.default.fileExists(atPath: audio.path))
        precondition(FileManager.default.fileExists(atPath: unknown.path))
        print("Immediate edits on unloaded details, failed write isolation and post-crash audio cleanup passed")
    }

    @MainActor
    static func checkCurrentStorage(_ sample: MeetingRecord, root: URL) async throws {
        let path = root.appendingPathComponent("current.sqlite")
        let first = try LibraryDatabase(url:path)
        var value = sample
        value.segments = (0..<3600).map { i in
            TranscriptSegment(start:Double(i),end:Double(i+1),text:"sentence \(i)",speakerID:"Person")
        }
        try first.commit(meetings:[value])
        let second = try LibraryDatabase(url:path)
        let restored = try second.expanded(second.meetings[value.id]!)
        precondition(restored.segments == value.segments)
        var summary = second.meetings[value.id]!
        summary.title = "unloaded"
        try second.commit(meetings:[summary])
        let stillThere = try second.expanded(summary)
        precondition(stillThere.segments.count == 3600)
        var latest = stillThere
        let sentences = [TranscriptSegment(start: 0, end: 1, text: "replacement")]
        latest.replaceTranscript(sentences, model: "cloud", summarize: true)
        precondition(latest.status == .processing && latest.needsMinutesOnly)
        latest.errorMessage = "previous error"
        latest.replaceTranscript(sentences, model: "local", summarize: false)
        precondition(latest.status == .completed && latest.errorMessage == nil)
        try second.commit(meetings:[latest])
        let reopened = try LibraryDatabase(url:path)
        let replacement = try reopened.expanded(reopened.meetings[value.id]!)
        let empty = try reopened.rows("Minutes")
        precondition(replacement.status == .completed && replacement.errorMessage == nil)
        precondition(replacement.segments.count == 1 && replacement.minutesMarkdown.isEmpty && empty.isEmpty)
        let window = try reopened.uploadWindow(audio:true,excluding:[])
        precondition(window.count == 160 && window.first?.removing == true)
        let primary = RecordKey("Meeting",value.id)
        let sibling = RecordKey("Recording",value.id)
        precondition(primary.cloudID != sibling.cloudID)
        try reopened.pauseAfterPurge(metadata:true,audio:false)
        let paused = try LibraryDatabase(url:path)
        let zones = try paused.purgedZones()
        precondition(zones.metadata && !zones.audio)
        try paused.resetPurgedZones(localAudio:[])
        let fresh = try paused.purgedZones()
        precondition(!fresh.metadata && !fresh.audio)
        let rebuilt = try paused.uploadWindow(audio:false,excluding:[])
        precondition(rebuilt.contains { $0.key == primary && !$0.removing })
        let local: any LibraryStore = paused
        var m = try await local.fetch(Meeting.self,recordName:value.id)!
        let base = try RecordRow(m)
        try paused.recordAcknowledgement(primary.name,revision:paused.pending(primary.name)?.revision,
                                         fields:Data([1]),base:base.data())
        m.title = "offline edit"
        try await local.save(m)
        let incoming = try base.cloud(base:nil)
        incoming["deletedAt"] = Date()
        try paused.transaction {
            try paused.stage(incoming)
            _ = try paused.drainInbox()
        }
        let merged = try await local.fetch(Meeting.self,recordName:value.id)!
        let pending = try paused.pending(primary.name)
        precondition(merged.deletedAt != nil && merged.title == "offline edit" && pending != nil)
        print("3,600 sentences, summary edits, replacement, zone reset and field-level merge passed")
    }

    @MainActor
    static func main() async throws {
        try await checkRateLimits()
        checkRecordingControls()
        try checkLiveTranscript()
        try checkChunkTimeline()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkTranscriptRecoveryAndExports(at: root)
        let library = root.appendingPathComponent("Library")
        let fresh = MeetingStore(rootURL: library)
        precondition(fresh.isLibraryAvailable && fresh.meetings.isEmpty && fresh.folders.isEmpty)
        precondition(CloudEntitlements.supportsSync(in: "Production"))
        precondition(CloudEntitlements.supportsSync(in: "Development"))
        precondition(!CloudEntitlements.supportsSync(in: "Local"))
        precondition(!CloudEntitlements.supportsSync(in: "Unknown"))
        let accountBase = MeetingStore.accountRoot(nil)
        let secondary = MeetingStore.accountRoot(String(repeating: "a", count: 64))
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        precondition(accountBase == LibraryAccounts.root(in: support, environment: CloudEntitlements.libraryEnvironment, account: nil))
        let hash = String(repeating: "a", count: 64)
        for (environment, suffix) in [("Production", "VoiceMinutes"), ("Development", "VoiceMinutes/Development"),
                                      ("Local", "VoiceMinutes/Local")] {
            let base = LibraryAccounts.root(in: root, environment: environment, account: nil)
            let named = LibraryAccounts.root(in: root, environment: environment, account: hash)
            precondition(base.path == root.appendingPathComponent(suffix).path)
            precondition(named.path == base.appendingPathComponent("Accounts/" + hash).path)
            precondition(LibraryAccounts(current: named).root(nil).path == base.path)
            for path in [base, named] {
                let isolated = MeetingStore(rootURL: path)
                precondition(isolated.isLibraryAvailable && isolated.folders.isEmpty)
                isolated.createFolder(name: environment)
                precondition(MeetingStore(rootURL: path).folders.first?.name == environment)
            }
        }
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("VoiceMinutes/Libraries").path))
        print("Production, Development and Local primary and secondary library paths passed")
        precondition(secondary.deletingLastPathComponent().deletingLastPathComponent() == accountBase)
        precondition(MeetingStore.accountRoot("../Library") == accountBase)
        precondition(CloudEntitlements.activeAccountKey.contains(CloudEntitlements.libraryEnvironment))
        precondition(fresh.database?.url.deletingLastPathComponent().standardizedFileURL.path == library.path)
        precondition(FileManager.default.fileExists(atPath: library.appendingPathComponent("recordings.sqlite").path))
        print("Fresh Library passed")
        let url = root.appendingPathComponent("recordings.sqlite")
        let folder = MeetingFolder(name:"テスト", promptID:UUID())
        func open() throws -> LibraryDatabase {
            try LibraryDatabase(url: url)
        }
        let source = root.appendingPathComponent("input.m4a")
        let file = try AVAudioFile(forWriting: source, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100)!
        buffer.frameLength = 44100
        buffer.floatChannelData![0].update(repeating: 0, count: 44100)
        for _ in 0..<8 { try file.write(from: buffer) }
        file.close()
        let segments = SentenceSplitter.split([
            TranscriptSegment(start: 0, end: 4, text: "第一句。第二句！", speakerID: "A"),
            TranscriptSegment(start: 5, end: 8, text: "Third.", speakerID: "B")
        ], duration: 8)
        precondition(segments.count == 3 && segments[0].estimated && !segments[2].estimated)
        precondition(TranscriptSegment.activeID(in: segments, at: 4, preferred: nil) == nil)
        let interleaved = SentenceSplitter.split([
            TranscriptSegment(start: 0, end: 8, text: "第一句。第二句！", speakerID: "A"),
            TranscriptSegment(start: 1, end: 2, text: "你好。", speakerID: "B")
        ], duration: 8)
        precondition(interleaved.map(\.speakerID) == ["A", "B", "A"])
        let overlap = segments + [TranscriptSegment(start: 5.1, end: 7, text: "Overlap")]
        precondition(TranscriptSegment.activeID(in: overlap, at: 6, preferred: segments[2].id) == segments[2].id)
        var meeting = MeetingRecord(
            folderID: folder.id, title: "O'Brien\0会议", duration: 8,
            audioFileName: "audio.m4a", status: .completed, segments: segments,
            minutesMarkdown: "# Summary", marks: [MeetingMark(time: 1)],
            keyNoteBlocks: [KeyNoteBlock(text: "notes", anchorTime: 1)], errorMessage: ""
        )
        let audio = root.appendingPathComponent(meeting.audioPath)
        let duration = try await AudioFileStore.install(source, at: audio)
        precondition(abs(duration - 8) < 0.1)
        let original = try Data(contentsOf: source)
        precondition(!AudioFileStore.validName("../audio.m4a"))
        let player = MeetingAudioPlayer()
        player.load(url: audio)
        for sentence in segments.dropFirst() {
            player.seekAndPlay(to: sentence.start, sentenceID: sentence.id)
            precondition(player.isPlaying && abs(player.currentTime - sentence.start) < 0.2,
                         "playback: \(player.isPlaying), position: \(player.currentTime), expected: \(sentence.start), duration: \(player.duration), error: \(player.errorMessage ?? "-")")
            try await Task.sleep(for: .milliseconds(250))
        }
        player.stop()

        let database = try open()
        let prompt = MinutesPrompt(id:folder.promptID!,name:"项目",body:"summary")
        try database.savePrompts([prompt])
        meeting.keyNoteBlocks[0].analysis = "current"
        try database.commit(folders:[folder],meetings:[meeting])
        let local: any LibraryStore = database
        let stored = try await local.fetch(Meeting.self,recordName:meeting.id)
        precondition(stored?.folder == folder.id && stored?.title == meeting.title)
        let recording = try await local.fetch(Recording.self,recordName:meeting.id)!
        let localFile = try await local.fileURL(for:recording.asset)
        let restoredBytes = try Data(contentsOf:localFile)
        precondition(restoredBytes == original)
        let disabled = try database.pendingCounts(audio:false)
        precondition(disabled.pausedAudio == 1)
        let remote = try LibraryDatabase(url:root.appendingPathComponent("remote.sqlite"))
        var records = [CKRecord]()
        for type in RecordKey.order {
            let rows = try database.rows(type)
            precondition(!rows.isEmpty)
            for row in rows {
                let record = try row.cloud(base:nil,file:audio)
                let roundTrip = try RecordRow(cloud:record)
                precondition(row.key == roundTrip.key)
                if type == "Meeting" {
                    precondition(record["title"] == nil && record.encryptedValues["title"] as? String == meeting.title)
                    precondition((record["folder"] as? CKRecord.Reference)?.recordID.recordName == folder.id.uuidString)
                }
                records.append(record)
            }
        }
        let asset = try await CloudSyncController.verifiedAsset(records.last!,id:meeting.id,expected:recording.sha256)
        precondition(asset.digest == recording.sha256)
        for record in records.reversed() {
            try remote.transaction {
                try remote.stage(record)
                _ = try remote.drainInbox()
            }
            try remote.reload()
        }
        let recovered = try remote.expanded(remote.meetings[meeting.id]!)
        precondition(recovered.marks.count == 1 && recovered.keyNoteBlocks.first?.analysis == "current")
        precondition(recovered.segments.map(\.text) == segments.map(\.text) && recovered.minutesMarkdown == "# Summary")
        let empty = try remote.failures()
        let counts = try remote.pendingCounts(audio:true)
        precondition(empty.isEmpty && counts.metadata == 0 && counts.audio == 0)
        let hits = try LibraryDatabase.page("current",at:remote.url,selection:.all,limit:20,offset:0)
        precondition(hits == [meeting.id])
        let staged = records.filter { $0.recordType == "Sentence" }.sorted {
            ($0["position"] as! Int64) < ($1["position"] as! Int64)
        }
        for (index,record) in staged.prefix(2).enumerated() {
            record["position"] = Int64(1-index)
            try remote.transaction {
                try remote.stage(record)
                _ = try remote.drainInbox()
            }
        }
        let reordered = try remote.expanded(remote.meetings[meeting.id]!)
        precondition(reordered.segments.map(\.id) == [segments[1].id,segments[0].id,segments[2].id])
        let pendingAfterSwap = try remote.failures()
        precondition(pendingAfterSwap.isEmpty)
        let keyForMeeting = RecordKey("Meeting",meeting.id)
        let previous = try database.pending(keyForMeeting.name)!
        meeting.title = "newest"
        meeting.touch()
        try database.commit(meetings:[meeting])
        try database.recordAcknowledgement(keyForMeeting.name,revision:previous.revision)
        let next = try database.pending(keyForMeeting.name)
        precondition(next != nil && next?.revision != previous.revision)
        let promptKey = RecordKey("Prompt",prompt.id)
        try remote.transaction { try remote.erase(promptKey,remote:true) }
        let detached = try await remote.fetch(Folder.self,recordName:folder.id)
        precondition(detached != nil && detached?.prompt == nil)
        var soft = detached!
        soft.deletedAt = Date()
        try await remote.save(soft)
        let hidden = try await remote.fetch(Folder.self,recordName:folder.id)
        precondition(hidden?.deletedAt != nil && remote.folders.isEmpty)
        let digest = records.last!["sha256"] as! String
        records.last!["sha256"] = String(repeating:"0",count:64)
        do {
            _ = try await CloudSyncController.verifiedAsset(records.last!,id:meeting.id,expected:nil)
            fatalError("accepted damaged recording")
        } catch {}
        records.last!["sha256"] = digest
        print("Position swaps, stale receipts, prompt deletion, soft folders and invalid audio passed")
        meeting.replaceMinutes("new",model:"test")
        meeting.keyNoteBlocks[0].analysis = "new reply"
        meeting.touch()
        try database.commit(meetings:[meeting])
        let reopened = try open()
        let latest = try reopened.expanded(reopened.meetings[meeting.id]!)
        let summaries = try reopened.rows("Minutes")
        precondition(summaries.count == 1 && latest.minutesMarkdown == "new" && latest.keyNoteBlocks.first?.analysis == "new reply")
        let speaker = try reopened.rows("Speaker").first!
        try await reopened.delete(Speaker.self,recordName:speaker.key.id)
        let sentences = try reopened.rows("Sentence")
        precondition(sentences.count == segments.count)
        try reopened.commit(deletedMeetings:[meeting.id])
        let key = RecordKey("Recording",meeting.id)
        try reopened.recordAcknowledgement(key.name,revision:"late",fields:Data([1]))
        let cleanup = try reopened.pending(key.name)
        precondition(cleanup?.removing == true)
        try reopened.run("PRAGMA foreign_key_check") { _ in fatalError("foreign key") }
        meeting.folderID = nil
        try checkImmediateEdits(meeting, root:root)
        try await checkCurrentStorage(meeting, root:root)
        try checkInterruptedWork(meeting,root:root)
        try checkDatabaseFull(meeting,root:root)
        try checkAccountLibraries(meeting,root:root)
        print("Eight record types, encrypted fields, references, reverse delivery, current-only data, audio and deletion passed")
    }
}
