import Foundation

/// A cloud vendor that can provide transcription, meeting summaries, or both.
enum AIProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case mistral
    case openAI
    case miniMax
    case openAICompatible

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mistral:
            return "Mistral"
        case .openAI:
            return "OpenAI"
        case .miniMax:
            return "MiniMax"
        case .openAICompatible:
            return InterfaceLanguage.current.text("provider.openAICompatible")
        }
    }

    var defaultConfiguration: ProviderConfiguration {
        switch self {
        case .mistral:
            return ProviderConfiguration(
                baseURL: "https://api.mistral.ai/v1",
                transcriptionModel: "voxtral-mini-latest",
                summaryModel: "mistral-small-latest",
                apiKey: ""
            )
        case .openAI:
            return ProviderConfiguration(
                baseURL: "https://api.openai.com/v1",
                transcriptionModel: "whisper-1",
                summaryModel: "gpt-5.4-mini",
                apiKey: ""
            )
        case .miniMax:
            return ProviderConfiguration(
                baseURL: "https://api.minimax.io/v1",
                transcriptionModel: "asr-1.0",
                summaryModel: "MiniMax-M3.1-Flash",
                apiKey: ""
            )
        case .openAICompatible:
            return ProviderConfiguration(
                baseURL: "",
                transcriptionModel: "whisper-1",
                summaryModel: "gpt-5.4-mini",
                apiKey: ""
            )
        }
    }

    static let speakerModel = "gpt-4o-transcribe-diarize"

    func supportsSpeakers(model: String) -> Bool {
        switch self {
        case .mistral, .miniMax: return true
        case .openAI, .openAICompatible: return model.lowercased() == Self.speakerModel
        }
    }

    var maximumChunkDuration: TimeInterval {
        switch self {
        case .miniMax:
            // MiniMax ASR currently rejects audio longer than 500 seconds.
            return 8 * 60
        case .openAI:
            return 5 * 60
        case .mistral, .openAICompatible:
            return 15 * 60
        }
    }

    var maximumConcurrentRequests: Int {
        switch self {
        case .miniMax:
            return 2
        case .mistral, .openAI:
            return 1
        case .openAICompatible:
            return 3
        }
    }
}

struct ProviderConfiguration: Sendable {
    var baseURL: String
    var transcriptionModel: String
    var summaryModel: String
    var apiKey: String
    var reasoningEffort: ReasoningEffort = .automatic

    var serviceURL: URL? {
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    var normalized: Self {
        Self(baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
             transcriptionModel: transcriptionModel.trimmingCharacters(in: .whitespacesAndNewlines),
             summaryModel: summaryModel.trimmingCharacters(in: .whitespacesAndNewlines),
             apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
             reasoningEffort: reasoningEffort)
    }

    func isConfigured(for model: KeyPath<Self, String>) -> Bool {
        let value = normalized
        return value.serviceURL != nil && !value.apiKey.isEmpty && !value[keyPath: model].isEmpty
    }
}

enum ReasoningEffort: String, CaseIterable, Sendable {
    case automatic, none, minimal, low, medium, high, xhigh, max
}

extension AIProvider {
    /// Chat Completions accepts different effort values from Responses.
    func reasoningOptions(for model: String) -> [ReasoningEffort] {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"-\d{4}-\d{2}-\d{2}$"#, with: "", options: .regularExpression)
        guard !name.isEmpty else { return [] }
        switch self {
        case .openAI, .openAICompatible:
            switch name {
            case "gpt-5", "gpt-5-mini", "gpt-5-nano":
                return [.minimal, .low, .medium, .high]
            case "gpt-5.1":
                return [.none, .low, .medium, .high]
            case "gpt-5.2", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.5",
                 "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
                 "gpt-6-sol", "gpt-6.1-terra":
                return [.none, .low, .medium, .high, .xhigh]
            case "gpt-6-astra", "gpt-6.1-sol", "gpt-6.3-astra":
                return [.low, .medium, .high, .xhigh]
            case "o1", "o3", "o3-mini", "o4-mini":
                return [.low, .medium, .high]
            default:
                return self == .openAICompatible ? ReasoningEffort.allCases.filter { $0 != .automatic } : []
            }
        case .mistral:
            switch name {
            case "mistral-small-latest", "mistral-small-2603", "mistral-small-4",
                 "mistral-medium-latest", "mistral-medium-3-5":
                return [.none, .high]
            case "mistral-large-4", "mistral-large-4-0", "mistral-large-latest":
                return [.low, .medium, .high]
            case "zai-glm-5-3", "zai-glm-5-3-flash":
                return [.low, .high, .max]
            default: return []
            }
        case .miniMax:
            switch name {
            case "minimax-m3.1-flash", "minimax-m4", "minimax-m4-highspeed":
                return [.low, .medium, .high, .xhigh, .max]
            case "deepseek-flash":
                return [.none, .low, .medium, .high, .xhigh, .max]
            default: return []
            }
        }
    }
}
