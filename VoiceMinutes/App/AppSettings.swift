import CryptoKit
import Foundation
import Observation

@Observable
final class AppSettings {
    /// Localized built-in templates (user-visible, follow the interface
    /// language). Internal LLM scaffolding stays English in CloudAIService.
    static var defaultPrompt: String {
        InterfaceLanguage.current.text("prompt.builtin.minutes")
    }

    static var defaultKeyPointPrompt: String {
        InterfaceLanguage.current.text("prompt.builtin.keyPoint")
    }

    static var defaultMarkPrompt: String {
        InterfaceLanguage.current.text("prompt.builtin.mark")
    }

    private let defaults = UserDefaults.standard
    private let mirror = UbiquitousSettingsMirror()
    /// Guards against echoing remotely-applied values back to iCloud.
    private var isApplyingMirror = false

    var openModelsRequested = false
    let cloudPermissions = CloudPermissions()

    var liveAudioDestination: CloudDestination {
        CloudDestination(.liveAudio, provider: transcriptionProvider, baseURL: transcriptionBaseURL)
    }

    var audioDestination: CloudDestination {
        CloudDestination(.audio, provider: transcriptionProvider, baseURL: transcriptionBaseURL)
    }

    var textDestination: CloudDestination {
        CloudDestination(.meetingText, provider: summaryProvider, baseURL: summaryBaseURL)
    }

    var promptDestination: CloudDestination {
        CloudDestination(.prompt, provider: summaryProvider, baseURL: summaryBaseURL)
    }

    var processingDestinations: [CloudDestination] {
        var destinations: [CloudDestination] = []
        if !useLocalTranscription { destinations.append(audioDestination) }
        if isSummaryConfigured { destinations.append(textDestination) }
        return destinations
    }

    // MARK: - Persisted settings

    var interfaceLanguage: InterfaceLanguage {
        didSet {
            persistSetting(interfaceLanguage.rawValue, forKey: Keys.interfaceLanguage)
        }
    }

    var transcriptionProvider: AIProvider {
        didSet {
            persistSetting(transcriptionProvider.rawValue, forKey: Keys.transcriptionProvider)
        }
    }

    var summaryProvider: AIProvider {
        didSet {
            persistSetting(summaryProvider.rawValue, forKey: Keys.summaryProvider)
        }
    }

    var distinguishSpeakers: Bool {
        didSet { persistSetting(distinguishSpeakers, forKey: Keys.distinguishSpeakers) }
    }

    var useLocalTranscription: Bool {
        didSet {
            persistSetting(useLocalTranscription, forKey: Keys.useLocalTranscription)
        }
    }

    var localTranscriptionLocaleIdentifier: String {
        didSet {
            persistSetting(
                localTranscriptionLocaleIdentifier,
                forKey: Keys.localTranscriptionLocale
            )
        }
    }

    @ObservationIgnored var promptsChanged: (([MinutesPrompt]) throws -> Void)?
    private var loadingPrompts = false
    var minutesPrompts: [MinutesPrompt] {
        didSet {
            guard !loadingPrompts else { return }
            do { try promptsChanged?(minutesPrompts) }
            catch { minutesPrompts = oldValue }
        }
    }

    func loadPrompts(from db: LibraryDatabase?) throws {
        let prompts: [MinutesPrompt] = try db?.rows("Prompt",where:"1 ORDER BY position,recordName").map {
            let p = try $0.decode(Prompt.self)
            return MinutesPrompt(id:p.recordName,name:p.name,body:p.content)
        } ?? []
        loadingPrompts = true
        defer { loadingPrompts = false }
        if prompts != minutesPrompts { minutesPrompts = prompts }
    }

    /// Global default selection; nil means the localized built-in template.
    var defaultMinutesPromptID: UUID? {
        didSet {
            // An empty string explicitly selects the built-in template in iCloud.
            persistSetting(
                defaultMinutesPromptID?.uuidString ?? "",
                forKey: Keys.defaultMinutesPromptID
            )
        }
    }

    /// The resolved global-default minutes prompt body (library → built-in).
    var promptTemplate: String {
        resolvedDefaultPromptBody()
    }

    /// Editable system prompt for per-block key-point analysis.
    var keyPointPromptTemplate: String {
        didSet {
            let prompt = keyPointPromptTemplate
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                return
            }
            persistSetting(prompt, forKey: Keys.keyPointPromptTemplate)
        }
    }

    /// Editable system prompt for time-mark analysis (transcript window
    /// around the mark).
    var markPromptTemplate: String {
        didSet {
            let prompt = markPromptTemplate
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                return
            }
            persistSetting(prompt, forKey: Keys.markPromptTemplate)
        }
    }

    /// When on, marks are summarized automatically once the transcript is
    /// ready. Mirrored across devices.
    var autoAnalyzeMarks: Bool {
        didSet {
            persistSetting(autoAnalyzeMarks, forKey: Keys.autoAnalyzeMarks)
        }
    }

    /// Device-local master switch for iCloud sync. Never mirrored, so every
    /// device opts in explicitly and an upgrade never uploads silently.
    var syncEnabled: Bool {
        didSet {
            defaults.set(syncEnabled, forKey: Keys.syncEnabled)
        }
    }

    /// Device-local recording upload preference.
    var syncAudioEnabled: Bool {
        didSet {
            defaults.set(syncAudioEnabled, forKey: Keys.syncAudioEnabled)
        }
    }

    private var providerConfigurations: [AIProvider: ProviderConfiguration]

    /// Set when a settings change could not be written to the Keychain, so the
    /// settings window can report it next to the field that caused it.
    var lastPersistenceError: String?

    // MARK: - Lifecycle

    init() {
        interfaceLanguage = InterfaceLanguage(
            rawValue: defaults.string(forKey: Keys.interfaceLanguage) ?? ""
        ) ?? InterfaceLanguage.preferredForSystem
        transcriptionProvider = AIProvider(
            rawValue: defaults.string(forKey: Keys.transcriptionProvider) ?? ""
        ) ?? .mistral
        summaryProvider = AIProvider(
            rawValue: defaults.string(forKey: Keys.summaryProvider) ?? ""
        ) ?? .mistral
        distinguishSpeakers = defaults.bool(forKey: Keys.distinguishSpeakers)
        useLocalTranscription = defaults.object(
            forKey: Keys.useLocalTranscription
        ) as? Bool ?? false
        localTranscriptionLocaleIdentifier = defaults.string(
            forKey: Keys.localTranscriptionLocale
        ) ?? "zh-CN"
        minutesPrompts = []
        defaultMinutesPromptID = defaults.string(forKey: Keys.defaultMinutesPromptID)
            .flatMap(UUID.init(uuidString:))
        keyPointPromptTemplate = defaults.string(forKey: Keys.keyPointPromptTemplate)
            ?? Self.defaultKeyPointPrompt
        markPromptTemplate = defaults.string(forKey: Keys.markPromptTemplate)
            ?? Self.defaultMarkPrompt
        autoAnalyzeMarks = defaults.object(forKey: Keys.autoAnalyzeMarks) as? Bool ?? true
        // Carry forward an existing opt-in only when this environment already
        // has an account. An opt-out of uploading recordings must always survive.
        if defaults.object(forKey: Keys.syncEnabled) == nil {
            let known = defaults.string(forKey: CloudEntitlements.primaryAccountKey) != nil
            defaults.set(known && defaults.bool(forKey: "sync.enabled"), forKey: Keys.syncEnabled)
            if defaults.object(forKey: Keys.syncAudioEnabled) == nil {
                defaults.set(defaults.object(forKey: "sync.audioEnabled") as? Bool ?? true,
                             forKey: Keys.syncAudioEnabled)
            }
        }
        syncEnabled = defaults.object(forKey: Keys.syncEnabled) as? Bool ?? false
        syncAudioEnabled = defaults.object(forKey: Keys.syncAudioEnabled) as? Bool ?? true

        var configurations: [AIProvider: ProviderConfiguration] = [:]
        for provider in AIProvider.allCases {
            var configuration = provider.defaultConfiguration
            let prefix = "provider.\(provider.rawValue)"

            configuration.baseURL = defaults.string(forKey: "\(prefix).baseURL")
                ?? configuration.baseURL
            configuration.transcriptionModel = defaults.string(forKey: "\(prefix).transcriptionModel")
                ?? configuration.transcriptionModel
            configuration.summaryModel = defaults.string(forKey: "\(prefix).summaryModel")
                ?? configuration.summaryModel

            configuration.apiKey = APIKeyStore.read(
                service: Self.keychainService(for: provider),
                account: "api-key"
            ) ?? ""

            configurations[provider] = configuration
        }
        providerConfigurations = configurations
        reconcileWithMirror()
    }

    var transcriptionConfiguration: ProviderConfiguration {
        configuration(for: transcriptionProvider)
    }

    var summaryConfiguration: ProviderConfiguration {
        var configuration = configuration(for: summaryProvider)
        configuration.reasoningEffort = summaryEffort
        return configuration
    }

    private var savedEfforts = UserDefaults.standard.dictionary(forKey: "summary.reasoningEfforts") as? [String: String] ?? [:]

    private var effortKey: String {
        summaryProvider.rawValue + "/" + summaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var summaryEffort: ReasoningEffort {
        get {
            guard let raw = savedEfforts[effortKey], let effort = ReasoningEffort(rawValue: raw),
                  summaryProvider.reasoningOptions(for: summaryModel).contains(effort) else { return .automatic }
            return effort
        }
        set {
            savedEfforts[effortKey] = newValue == .automatic ? nil : newValue.rawValue
            defaults.set(savedEfforts, forKey: "summary.reasoningEfforts")
        }
    }

    var transcriptionBaseURL: String {
        get { configuration(for: transcriptionProvider).baseURL }
        set {
            updateConfiguration(for: transcriptionProvider) {
                $0.baseURL = newValue
            }
        }
    }

    var transcriptionModel: String {
        get { configuration(for: transcriptionProvider).transcriptionModel }
        set {
            updateConfiguration(for: transcriptionProvider) {
                $0.transcriptionModel = newValue
            }
        }
    }

    var transcriptionAPIKey: String {
        get { configuration(for: transcriptionProvider).apiKey }
        set {
            updateConfiguration(for: transcriptionProvider) {
                $0.apiKey = newValue
            }
        }
    }

    var summaryBaseURL: String {
        get { configuration(for: summaryProvider).baseURL }
        set {
            updateConfiguration(for: summaryProvider) {
                $0.baseURL = newValue
            }
        }
    }

    var summaryModel: String {
        get { configuration(for: summaryProvider).summaryModel }
        set {
            updateConfiguration(for: summaryProvider) {
                $0.summaryModel = newValue
            }
        }
    }

    var summaryAPIKey: String {
        get { configuration(for: summaryProvider).apiKey }
        set {
            updateConfiguration(for: summaryProvider) {
                $0.apiKey = newValue
            }
        }
    }

    var isTranscriptionConfigured: Bool {
        if useLocalTranscription {
            return !localTranscriptionLocaleIdentifier
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        }
        return transcriptionConfiguration.isConfigured(for: \.transcriptionModel)
    }

    var isSummaryConfigured: Bool {
        summaryConfiguration.isConfigured(for: \.summaryModel)
    }

    func configuration(for provider: AIProvider) -> ProviderConfiguration {
        providerConfigurations[provider] ?? provider.defaultConfiguration
    }

    // MARK: - Persistence

    private func updateConfiguration(
        for provider: AIProvider,
        update: (inout ProviderConfiguration) -> Void
    ) {
        let previous = configuration(for: provider)
        var configuration = previous
        update(&configuration)
        providerConfigurations[provider] = configuration
        let prefix = "provider.\(provider.rawValue)"
        storeDefault(configuration.baseURL, forKey: "\(prefix).baseURL")
        storeDefault(
            configuration.transcriptionModel,
            forKey: "\(prefix).transcriptionModel"
        )
        storeDefault(configuration.summaryModel, forKey: "\(prefix).summaryModel")

        // Editing a URL or model must never clear a credential that couldn't be read.
        guard configuration.apiKey != previous.apiKey else { return }
        do {
            try APIKeyStore.save(
                configuration.apiKey,
                service: Self.keychainService(for: provider),
                account: "api-key"
            )
            // Only touch the error when it actually changes, so an ordinary
            // keystroke never publishes an update from inside a view update.
            if lastPersistenceError != nil {
                lastPersistenceError = nil
            }
        } catch {
            lastPersistenceError = error.localizedDescription
        }
    }

    private static func keychainService(for provider: AIProvider) -> String {
        "voice-minutes.provider.\(provider.rawValue)"
    }

    private func storeDefault(_ value: String, forKey key: String) {
        if value.isEmpty {
            defaults.removeObject(forKey: key)
            if !isApplyingMirror {
                mirror.set(nil, forKey: key)
            }
        } else {
            defaults.set(value, forKey: key)
            if !isApplyingMirror {
                mirror.set(value, forKey: key)
            }
        }
    }

    // MARK: - Minutes prompt library

    func resolvedDefaultPromptBody() -> String {
        MinutesPromptResolver.body(
            folderPromptID: nil,
            defaultPromptID: defaultMinutesPromptID,
            library: minutesPrompts,
            builtIn: Self.defaultPrompt
        )
    }

    @discardableResult
    func addMinutesPrompt(name: String, body: String) -> UUID {
        let unique = MinutesPromptResolver.uniqueName(
            name,
            in: minutesPrompts,
            fallback: InterfaceLanguage.current.text("settings.untitledPrompt")
        )
        let prompt = MinutesPrompt(name: unique, body: body)
        minutesPrompts.append(prompt)
        return prompt.id
    }

    /// Renames a prompt, auto-suffixing to keep names unique. Returns the
    /// final name so the editor can sync its draft.
    @discardableResult
    func renameMinutesPrompt(_ id: UUID, to name: String) -> String {
        guard let index = minutesPrompts.firstIndex(where: { $0.id == id }) else {
            return name
        }
        let unique = MinutesPromptResolver.uniqueName(
            name,
            in: minutesPrompts,
            excluding: id,
            fallback: InterfaceLanguage.current.text("settings.untitledPrompt")
        )
        minutesPrompts[index].name = unique
        return unique
    }

    func updateMinutesPrompt(_ id: UUID, body: String) {
        guard let index = minutesPrompts.firstIndex(where: { $0.id == id }) else {
            return
        }
        minutesPrompts[index].body = body
    }

    func deleteMinutesPrompt(_ id: UUID) {
        minutesPrompts.removeAll { $0.id == id }
        if defaultMinutesPromptID == id {
            defaultMinutesPromptID = nil
        }
    }

    // MARK: - iCloud settings mirror

    /// Writes a mirrored setting locally and to iCloud. Remote-applied values
    /// are written locally only, so they never echo back.
    private func persistSetting(_ value: Any?, forKey key: String) {
        defaults.set(value, forKey: key)
        if !isApplyingMirror {
            mirror.set(value, forKey: key)
        }
    }

    /// On launch: remote values win where they exist; local-only values seed
    /// iCloud. Then reload the observable properties from the merged defaults.
    private func reconcileWithMirror() {
        isApplyingMirror = true
        for key in UbiquitousSettingsMirror.mirroredKeys {
            if let remoteValue = mirror.object(forKey: key) {
                defaults.set(remoteValue, forKey: key)
            } else if let localValue = defaults.object(forKey: key) {
                mirror.set(localValue, forKey: key)
            }
        }
        reloadMirroredProperties()
        isApplyingMirror = false

        mirror.onRemoteChange = { [weak self] keys in
            self?.applyMirrorChanges(keys)
        }
        mirror.start()
    }

    private func applyMirrorChanges(_ keys: [String]) {
        isApplyingMirror = true
        for key in keys {
            if let value = mirror.object(forKey: key) {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        reloadMirroredProperties()
        isApplyingMirror = false
    }

    /// Re-reads mirrored values from UserDefaults into the observable
    /// properties. API keys are preserved: they never leave the Keychain.
    private func reloadMirroredProperties() {
        interfaceLanguage = InterfaceLanguage(
            rawValue: defaults.string(forKey: Keys.interfaceLanguage) ?? ""
        ) ?? InterfaceLanguage.preferredForSystem
        transcriptionProvider = AIProvider(
            rawValue: defaults.string(forKey: Keys.transcriptionProvider) ?? ""
        ) ?? .mistral
        summaryProvider = AIProvider(
            rawValue: defaults.string(forKey: Keys.summaryProvider) ?? ""
        ) ?? .mistral
        distinguishSpeakers = defaults.bool(forKey: Keys.distinguishSpeakers)
        useLocalTranscription = defaults.object(
            forKey: Keys.useLocalTranscription
        ) as? Bool ?? false
        localTranscriptionLocaleIdentifier = defaults.string(
            forKey: Keys.localTranscriptionLocale
        ) ?? "zh-CN"
        defaultMinutesPromptID = defaults.string(forKey: Keys.defaultMinutesPromptID)
            .flatMap(UUID.init(uuidString:))
        keyPointPromptTemplate = defaults.string(forKey: Keys.keyPointPromptTemplate)
            ?? Self.defaultKeyPointPrompt
        markPromptTemplate = defaults.string(forKey: Keys.markPromptTemplate)
            ?? Self.defaultMarkPrompt
        autoAnalyzeMarks = defaults.object(forKey: Keys.autoAnalyzeMarks) as? Bool ?? true
        syncAudioEnabled = defaults.object(forKey: Keys.syncAudioEnabled) as? Bool ?? true

        for provider in AIProvider.allCases {
            let prefix = "provider.\(provider.rawValue)"
            var configuration = providerConfigurations[provider]
                ?? provider.defaultConfiguration
            configuration.baseURL = defaults.string(forKey: "\(prefix).baseURL")
                ?? configuration.baseURL
            configuration.transcriptionModel = defaults.string(
                forKey: "\(prefix).transcriptionModel"
            ) ?? configuration.transcriptionModel
            configuration.summaryModel = defaults.string(forKey: "\(prefix).summaryModel")
                ?? configuration.summaryModel
            providerConfigurations[provider] = configuration
        }
    }

    private enum Keys {
        static let interfaceLanguage = InterfaceLanguage.storageKey
        static let transcriptionProvider = "provider.transcription"
        static let summaryProvider = "provider.summary"
        static let distinguishSpeakers = "transcription.distinguishSpeakers"
        static let useLocalTranscription = "transcription.useAppleLocal"
        static let localTranscriptionLocale = "transcription.localLocale"
        static let defaultMinutesPromptID = "minutes.defaultPromptID"
        static let keyPointPromptTemplate = "analysis.keyPointPromptTemplate"
        static let markPromptTemplate = "analysis.markPromptTemplate"
        static let autoAnalyzeMarks = "analysis.autoAnalyzeMarks"
        static let syncEnabled = CloudEntitlements.syncEnabledKey
        static let syncAudioEnabled = CloudEntitlements.uploadAudioKey
    }
}

enum SettingsError: LocalizedError {
    case keychain(OSStatus)

    var errorDescription: String? {
        let language = InterfaceLanguage.current

        switch self {
        case .keychain(let status):
            return language.format("settings.error.keychain", status)
        }
    }
}

// MARK: - Device-local cloud permissions

/// Keep authorization specific to both the data being shared and its destination.
/// Neither credentials nor URLs are stored in the permission list.
struct CloudDestination: Equatable {
    enum Purpose: String { case audio, liveAudio, meetingText, prompt }

    let purpose: Purpose
    let name: String
    let fingerprint: String

    init(_ purpose: Purpose, provider: AIProvider, baseURL: String) {
        self.purpose = purpose
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = URLComponents(string: address)?.host
        name = host.map { "\(provider.displayName) (\($0))" } ?? provider.displayName
        let scope = [purpose.rawValue, provider.rawValue, address].joined(separator: "\n")
        fingerprint = Data(SHA256.hash(data: Data(scope.utf8))).base64EncodedString()
    }

    var disclosure: String {
        InterfaceLanguage.current.format("consent.\(purpose.rawValue)", name)
    }
}

@Observable
final class CloudPermissions {
    struct Request: Identifiable {
        let id = UUID()
        let destinations: [CloudDestination]
        let localTranscription: Bool

        var message: String {
            var lines = destinations.map(\.disclosure)
            if localTranscription {
                lines.insert(InterfaceLanguage.current.text("consent.local"), at: 0)
            }
            lines.append(InterfaceLanguage.current.text("consent.remember"))
            return lines.joined(separator: "\n\n")
        }
    }

    private let defaults: UserDefaults
    private let key = "device.cloudPermissions"
    private(set) var approved: Set<String>
    private(set) var pending: Request?
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        approved = Set(defaults.stringArray(forKey: key) ?? [])
    }

    func allows(_ destination: CloudDestination) -> Bool {
        approved.contains(destination.fingerprint)
    }

    func reset() {
        approved.removeAll()
        defaults.removeObject(forKey: key)
    }

    func approve(_ destinations: [CloudDestination]) {
        approved.formUnion(destinations.map(\.fingerprint))
        defaults.set(approved.sorted(), forKey: key)
    }

    /// Concurrent analyses share the dialog. Recheck the live endpoints after
    /// each suspension, since the user can edit settings in a second window.
    func authorize(localTranscription: Bool = false, destinations: () -> [CloudDestination]) async -> Bool {
        while !Task.isCancelled {
            let targets = destinations()
            if targets.allSatisfy(allows) { return true }
            if pending == nil {
                pending = Request(destinations: targets, localTranscription: localTranscription)
            }
            let accepted = await withCheckedContinuation { waiters.append($0) }
            if !accepted { return false }
        }
        return false
    }

    func resolve(_ request: Request, allow: Bool) {
        guard request.id == pending?.id else { return }
        if allow { approve(request.destinations) }
        pending = nil
        let completions = waiters
        waiters.removeAll()
        for completion in completions { completion.resume(returning: allow) }
    }
}
