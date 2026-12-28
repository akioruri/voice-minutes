import Foundation

/// Never forward meeting content or credentials to a redirected endpoint.
nonisolated final class AITransport: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: AITransport(), delegateQueue: nil)
    }()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Handles cloud transcription and Markdown summary requests for one provider.
struct CloudAIService: Sendable {
    let provider: AIProvider
    let configuration: ProviderConfiguration
    let distinguishSpeakers: Bool
    let promptTemplate: String
    /// AI responses follow the interface language.
    let responseLanguage: String

    init(
        provider: AIProvider,
        configuration: ProviderConfiguration,
        distinguishSpeakers: Bool = false,
        promptTemplate: String = AppSettings.defaultPrompt,
        responseLanguage: String = InterfaceLanguage.current.aiLanguageName
    ) {
        self.provider = provider
        let configuration = configuration.normalized
        self.configuration = configuration
        self.distinguishSpeakers = distinguishSpeakers && provider.supportsSpeakers(model: configuration.transcriptionModel)
        self.promptTemplate = promptTemplate
        self.responseLanguage = responseLanguage
    }

    var transcriptionFields: [String: String] {
        let model = configuration.transcriptionModel
        var fields = ["model": model]
        switch provider {
        case .mistral:
            fields["language"] = "zh"
            fields["diarize"] = String(distinguishSpeakers)
            fields["timestamp_granularities"] = "segment"
        case .openAI, .openAICompatible:
            let name = model.lowercased()
            if name != "gpt-transcribe" { fields["language"] = "zh" }
            if name == AIProvider.speakerModel {
                fields["response_format"] = distinguishSpeakers ? "diarized_json" : "json"
                fields["chunking_strategy"] = "auto"
            } else if name.contains("whisper") {
                fields["response_format"] = "verbose_json"
                fields["timestamp_granularities[]"] = "segment"
            } else if name == "gpt-transcribe" || name.hasPrefix("gpt-4o-transcribe") || name.hasPrefix("gpt-4o-mini-transcribe") {
                fields["response_format"] = "json"
            } else {
                fields["response_format"] = "srt"
            }
        case .miniMax:
            // MiniMax returns speakers with the sentence timings needed for playback.
            fields["response_format"] = "verbose_json"
            fields["timestamp_level"] = "sentence"
            fields["stream"] = "false"
        }
        if provider == .openAI, ["json", "diarized_json"].contains(fields["response_format"] ?? "") {
            fields["stream"] = "true"
        }
        return fields
    }

    func transcribe(
        fileURL: URL,
        onPreview: @escaping @MainActor @Sendable (String) -> Void = { _ in }
    ) async throws -> CloudTranscriptionResponse {
        guard !configuration.apiKey.isEmpty else {
            throw CloudAIError.missingAPIKey(provider.displayName)
        }

        let fileData = try Data(contentsOf: fileURL)
        let model = configuration.transcriptionModel
        let data: Data
        if transcriptionFields["stream"] == "true" {
            let (bytes, response) = try await performStreamingUpload(
                fileData: fileData, discard: { $0.task.cancel() }
            ) { request in
                try await AITransport.session.bytes(for: request)
            }
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               http.mimeType == "text/event-stream" {
                var stream = TranscriptStream()
                var nextUpdate = ContinuousClock.now
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    guard line.hasPrefix("data:") else { continue }
                    let event = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if event == "[DONE]" { break }
                    if let result = try stream.consume(Data(event.utf8)) {
                        guard hasTranscriptionContent(result) else {
                            throw CloudAIError.emptyTranscription(provider: provider.displayName, model: model)
                        }
                        return result
                    }
                    if ContinuousClock.now >= nextUpdate, !stream.preview.isEmpty {
                        onPreview(stream.preview)
                        nextUpdate = .now + .milliseconds(100)
                    }
                }
                throw URLError(.networkConnectionLost)
            }
            // Preserve HTTP diagnostics and accept servers returning ordinary JSON.
            var buffer = Data()
            for try await byte in bytes { buffer.append(byte) }
            try validate(response: response, data: buffer)
            data = buffer
        } else {
            data = try await send(transcriptionRequest(fileData: fileData, streaming: false))
        }

        return try decodeTranscript(data)
    }

    // Only retry before consuming any events. Keep the same model and speaker format.
    func performStreamingUpload<Payload>(
        fileData: Data,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        discard: (Payload) -> Void,
        send: (URLRequest) async throws -> (Payload, URLResponse)
    ) async throws -> (Payload, URLResponse) {
        var streaming = true
        return try await Self.performRequest(provider: provider, sleep: sleep, discard: {
            discard($0)
            streaming = false
        }) {
            try await send(transcriptionRequest(fileData: fileData, streaming: streaming))
        }
    }

    private func transcriptionRequest(fileData: Data, streaming: Bool) throws -> URLRequest {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func append(_ value: String) {
            body.append(Data(value.utf8))
        }

        func appendField(_ name: String, _ value: String) {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }

        var fields = transcriptionFields
        if !streaming && provider == .openAI { fields.removeValue(forKey: "stream") }
        for (name, value) in fields {
            appendField(name, value)
        }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\n")
        append("Content-Type: audio/mp4\r\n\r\n")
        body.append(fileData)
        append("\r\n--\(boundary)--\r\n")

        let path = provider == .miniMax
            ? "speech_to_text"
            : "audio/transcriptions"
        var request = URLRequest(url: try endpoint(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        if provider == .miniMax {
            request.setValue("zh", forHTTPHeaderField: "language")
        }
        request.httpBody = body

        if streaming { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        return request
    }

    func decodeTranscript(_ data: Data) throws -> CloudTranscriptionResponse {
        let model = configuration.transcriptionModel
        if transcriptionFields["response_format"] == "srt",
           let rawSRT = String(data: data, encoding: .utf8) {
            let segments = CloudSRTParser.parse(rawSRT)
            if !segments.isEmpty {
                return CloudTranscriptionResponse(
                    model: model,
                    text: segments.map(\.text).joined(separator: "\n"),
                    language: "zh",
                    duration: nil,
                    segments: segments
                )
            }
        }

        do {
            let result = try JSONDecoder().decode(
                CloudTranscriptionResponse.self,
                from: data
            )
            guard hasTranscriptionContent(result) else {
                throw CloudAIError.emptyTranscription(
                    provider: provider.displayName,
                    model: model
                )
            }
            return result
        } catch let error as CloudAIError {
            throw error
        } catch {
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // A malformed response or gateway page must never become meeting content.
            if let text, !text.isEmpty, !text.hasPrefix("{"), !text.hasPrefix("["),
               !text.hasPrefix("<"), !text.contains("-->"), !text.hasPrefix("data:") {
                return CloudTranscriptionResponse(
                    model: model,
                    text: text,
                    language: nil,
                    duration: nil,
                    segments: nil
                )
            }
            throw CloudAIError.invalidResponse(error.localizedDescription)
        }
    }

    func summarize(transcript: String, notes: String = "") async throws -> String {
        guard !configuration.apiKey.isEmpty else {
            throw CloudAIError.missingAPIKey(provider.displayName)
        }

        // Internal scaffolding is English by design; only user-visible
        // templates are localized.
        let systemPrompt = """
        You are a rigorous meeting-minutes assistant. Use only the transcript \
        content provided by the user. Never invent people, numbers, conclusions, \
        owners, or deadlines. Output only the final Markdown — no explanations, \
        preambles, or code fences. Preserve Markdown blank lines and list line \
        breaks so the result reads correctly.
        """

        let userPrompt = """
        Organize meeting minutes according to the following requirements:

        \(promptTemplate)

        --- TRANSCRIPT START ---
        \(transcript)
        --- TRANSCRIPT END ---
        """

        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let notesSection = trimmedNotes.isEmpty ? "" : """

        --- USER KEY NOTES START ---
        \(trimmedNotes)
        --- USER KEY NOTES END ---
        These are key points the user recorded manually during the meeting; \
        the minutes must prioritize them.
        """

        let userPromptWithNotes = userPrompt + notesSection

        return try await chat(systemPrompt: systemPrompt, userPrompt: userPromptWithNotes)
    }

    /// Explains one key-note block against the full transcript. The system
    /// prompt is the fixed product wording; the block text rides in the user
    /// message alongside the transcript.
    func analyzeKeyPoint(
        transcript: String,
        keyPoint: String,
        promptTemplate: String
    ) async throws -> String {
        guard !configuration.apiKey.isEmpty else {
            throw CloudAIError.missingAPIKey(provider.displayName)
        }

        let systemPrompt = promptTemplate

        let userPrompt = """
        --- TRANSCRIPT START ---
        \(transcript)
        --- TRANSCRIPT END ---

        --- KEY POINT START ---
        \(keyPoint)
        --- KEY POINT END ---

        Use only the transcript as evidence. If the key point asks a question, answer it directly first.
        Identify anything the transcript leaves unresolved. Never invent decisions, owners or dates.
        Otherwise summarize and explain only the specified key point.
        Output only the final Markdown — no explanations, preambles, or code fences.
        """

        return try await chat(systemPrompt: systemPrompt, userPrompt: userPrompt)
    }

    /// Generates a new minutes prompt by revising the built-in base template
    /// according to the user's description. The meta-prompt is English and
    /// never shown; the generated prompt follows the response language.
    /// Generates a revised minutes prompt from a description, returning both
    /// a short title and the body. The model emits the title on the first
    /// line, a blank line, then the prompt body.
    func generatePrompt(
        description: String,
        baseTemplate: String
    ) async throws -> (name: String, body: String) {
        guard !configuration.apiKey.isEmpty else {
            throw CloudAIError.missingAPIKey(provider.displayName)
        }

        let systemPrompt = """
        You are an expert prompt engineer for meeting-minutes assistants.
        Revise the base prompt template below so it satisfies the user's description.
        Preserve the template's overall structure and output-format requirements \
        unless the description explicitly asks to change them.
        Output exactly two parts: the FIRST line is a short, descriptive title \
        for the prompt (at most 12 characters, no quotes or prefixes); after a \
        blank line, output the revised prompt body. Output nothing else — no \
        explanations, no code fences.
        """

        let userPrompt = """
        --- BASE TEMPLATE START ---
        \(baseTemplate)
        --- BASE TEMPLATE END ---

        --- USER DESCRIPTION START ---
        \(description)
        --- USER DESCRIPTION END ---
        """

        let raw = try await chat(systemPrompt: systemPrompt, userPrompt: userPrompt)
        return Self.splitTitleAndBody(raw)
    }

    /// Splits generated prompt text into its first non-empty line (title) and
    /// the remaining lines (body).
    static func splitTitleAndBody(_ raw: String) -> (name: String, body: String) {
        let lines = raw.components(separatedBy: .newlines)
        guard let titleIndex = lines.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else {
            return ("", raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let name = lines[titleIndex].trimmingCharacters(in: .whitespaces)
        let body = lines[(titleIndex + 1)...]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, body)
    }

    /// Shared chat/completions round trip for summary and key-point analysis.
    private func chat(systemPrompt: String, userPrompt: String) async throws -> String {
        let request = try chatRequest(systemPrompt: systemPrompt, userPrompt: userPrompt)
        return try Self.chatContent(from: await send(request))
    }

    func chatRequest(systemPrompt: String, userPrompt: String) throws -> URLRequest {
        let localizedSystem = systemPrompt
            + "\n\nAlways write your response in \(responseLanguage)."
        let payload = ChatCompletionRequest(
            model: configuration.summaryModel,
            reasoningEffort: provider.reasoningOptions(for: configuration.summaryModel)
                .contains(configuration.reasoningEffort) ? configuration.reasoningEffort.rawValue : nil,
            messages: [
                ChatMessage(role: "system", content: localizedSystem),
                ChatMessage(role: "user", content: userPrompt)
            ]
        )

        var request = URLRequest(url: try endpoint("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        return request
    }

    static func chatContent(from data: Data) throws -> String {
        do {
            let result = try JSONDecoder().decode(
                ChatCompletionResponse.self,
                from: data
            )
            guard let content = result.choices.first?.message.content
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !content.isEmpty else {
                throw CloudAIError.invalidResponse(
                    InterfaceLanguage.current.text("cloud.error.emptySummary")
                )
            }
            return content
        } catch let error as CloudAIError {
            throw error
        } catch {
            throw CloudAIError.invalidResponse(error.localizedDescription)
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await Self.performRequest(provider: provider) {
            try await AITransport.session.data(for: request)
        }
        try validate(response: response, data: data)
        return data
    }

    static func performRequest<Payload>(
        provider: AIProvider,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        discard: (Payload) -> Void = { _ in },
        send: () async throws -> (Payload, URLResponse)
    ) async throws -> (Payload, URLResponse) {
        // Retry only the rejected request and bound the time spent blocking the import queue.
        var remainingWait: TimeInterval = 120
        var backoff: TimeInterval = 2
        while true {
            try Task.checkCancellation()
            let result = try await send()
            guard let response = result.1 as? HTTPURLResponse else { return result }
            switch (provider, response.statusCode) {
            case (.mistral, 429) where backoff <= 32:
                break
            case (.openAI, 500), (.openAI, 502), (.openAI, 503), (.openAI, 504):
                guard backoff <= 4 else { return result }
            default:
                return result
            }

            let delay = max(backoff, retryAfter(response) ?? 0)
            guard delay <= remainingWait else { return result }
            discard(result.0)
            try await sleep(delay)
            remainingWait -= delay
            backoff *= 2
        }
    }

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = Double(value), seconds.isFinite { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)?.timeIntervalSinceNow
    }

    func modelListRequest() throws -> URLRequest {
        let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudAIError.missingAPIKey(provider.displayName) }
        let url = try endpoint("models")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    func listModels() async throws -> [String] {
        let (data, response) = try await AITransport.session.data(for: modelListRequest())
        try validate(response: response, data: data)
        return try Self.modelIDs(from: data)
    }

    static func modelIDs(from data: Data) throws -> [String] {
        struct Catalog: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        let ids = catalog.data.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Set(ids.filter { !$0.isEmpty }).sorted()
    }

    private func endpoint(_ path: String) throws -> URL {
        guard let url = configuration.serviceURL else {
            throw CloudAIError.invalidBaseURL(provider.displayName)
        }
        return url.appending(path: path)
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw CloudAIError.invalidResponse(
                InterfaceLanguage.current.text("cloud.error.noHTTPResponse")
            )
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8)
                ?? InterfaceLanguage.current.text("error.unknown")
            var context = provider.displayName
            if provider == .openAI, let path = httpResponse.url?.path {
                if path.hasSuffix("/audio/transcriptions") {
                    context += " (audio/transcriptions · " + configuration.transcriptionModel + ")"
                } else if path.hasSuffix("/chat/completions") {
                    context += " (chat/completions · " + configuration.summaryModel + ")"
                }
            }
            let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeBody = key.isEmpty ? body : body.replacingOccurrences(of: key, with: "[redacted]")
            throw CloudAIError.http(
                provider: context,
                statusCode: httpResponse.statusCode,
                message: Self.extractMessage(from: safeBody)
            )
        }
    }

    private func hasTranscriptionContent(
        _ response: CloudTranscriptionResponse
    ) -> Bool {
        let text = response.text?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        return !text.isEmpty || response.segments?.contains {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private static func extractMessage(from body: String) -> String {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(body.prefix(500))
        }

        if let message = object["message"] as? String {
            return message
        }

        if let error = object["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }

        return String(body.prefix(500))
    }
}

// MARK: - Chat completion payloads

private struct ChatCompletionRequest: Encodable {
    let model: String
    let reasoningEffort: String?
    let messages: [ChatMessage]

    enum CodingKeys: String, CodingKey {
        case model, messages
        case reasoningEffort = "reasoning_effort"
    }
}

private struct ChatMessage: Codable {
    let role: String
    let content: String
}

private struct ChatCompletionResponse: Decodable {
    let choices: [Choice]

    struct Choice: Decodable {
        let message: Reply
    }

    struct Reply: Decodable {
        let content: String

        private struct Part: Decodable {
            let type: String
            let text: String?
        }

        private enum CodingKeys: CodingKey { case content }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if let text = try? values.decode(String.self, forKey: .content) {
                content = text
            } else {
                let parts = try values.decode([Part].self, forKey: .content)
                content = parts.compactMap { $0.type == "text" ? $0.text : nil }.joined()
            }
        }
    }
}

// MARK: - Errors

enum CloudAIError: LocalizedError {
    case missingAPIKey(String)
    case invalidBaseURL(String)
    case invalidResponse(String)
    case emptyTranscription(provider: String, model: String)
    case http(provider: String, statusCode: Int, message: String)

    var errorDescription: String? {
        let language = InterfaceLanguage.current

        switch self {
        case .missingAPIKey(let provider):
            return language.format("cloud.error.missingAPIKey", provider)
        case .invalidBaseURL(let provider):
            return language.format("cloud.error.invalidBaseURL", provider)
        case .invalidResponse(let message):
            return language.format("cloud.error.invalidResponse", message)
        case .emptyTranscription(let provider, let model):
            return "\(provider) 的 \(model) 没有返回文字或时间戳。请确认音频包含语音，并检查该模型是否支持当前转写接口。"
        case .http(let provider, let statusCode, let message):
            return language.format(
                "cloud.error.http",
                provider,
                statusCode,
                message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? language.text((500...599).contains(statusCode) ? "cloud.error.server" : "error.unknown")
                    : message
            )
        }
    }
}
