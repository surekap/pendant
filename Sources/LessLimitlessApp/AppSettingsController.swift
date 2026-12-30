import Combine
import Domain
import Foundation
import PendantKit
import Security

enum SummaryProviderKind: String, CaseIterable, Identifiable {
    case appleIntelligence
    case httpEndpoint
    case claudeCLI
    case codexCLI

    var id: Self { self }
    var title: String {
        switch self {
        case .appleIntelligence: "Apple Intelligence (on this Mac)"
        case .httpEndpoint: "OpenAI-compatible endpoint"
        case .claudeCLI: "Claude CLI (subscription)"
        case .codexCLI: "Codex CLI (subscription)"
        }
    }
}

/// Where speech is turned into text.
enum TranscriptionMode: String, CaseIterable, Identifiable {
    case local, online
    var id: Self { self }
    var title: String { self == .local ? "On this Mac" : "Online (ElevenLabs)" }
}

/// How one transcription runs: whisper.cpp on this Mac, or an online service the user agreed to send audio to.
enum TranscriptionChoice {
    case local(LocalTranscriptionJob)
    case online(ElevenLabsTranscriber, spokenLanguages: [String])

    var allowsPrivate: Bool {
        if case .local = self { return true }
        return false
    }
}

@MainActor
final class AppSettingsController: ObservableObject {
    @Published var whisperExecutablePath: String { didSet { defaults.set(whisperExecutablePath, forKey: Keys.whisperExecutable) } }
    @Published var whisperModelPath: String { didSet { defaults.set(whisperModelPath, forKey: Keys.whisperModel) } }
    @Published var transcriptionLanguage: TranscriptionLanguage { didSet { defaults.set(transcriptionLanguage.rawValue, forKey: Keys.transcriptionLanguage) } }
    /// The languages to choose from when whisper is not sure of one. Used with Auto-detect.
    @Published var spokenLanguages: [String] { didSet { defaults.set(spokenLanguages, forKey: Keys.spokenLanguages) } }
    /// Minutes of silence after which the next pendant audio starts a new recording.
    @Published var encounterGapMinutes: Double { didSet { defaults.set(encounterGapMinutes, forKey: Keys.encounterGapMinutes) } }
    /// After a sync, tell the pendant to free the pages that are safely stored here.
    @Published var freePendantStorageAfterSync: Bool { didSet { defaults.set(freePendantStorageAfterSync, forKey: Keys.freePendantStorage) } }
    /// Sync by itself when the pendant connects, and now and then while it stays connected.
    @Published var autoSyncPendant: Bool { didSet { defaults.set(autoSyncPendant, forKey: Keys.autoSyncPendant) } }
    /// Hours without a good sync after which the app sends one notification. 0 turns it off.
    @Published var staleSyncLimitHours: Double { didSet { defaults.set(staleSyncLimitHours, forKey: Keys.staleSyncLimitHours) } }
    /// Mac audio capture has its own sidebar tab; on by default, can be hidden.
    @Published var showMacRecording: Bool { didSet { defaults.set(showMacRecording, forKey: Keys.showMacRecording) } }
    @Published var providerDraft: ProviderDraft
    @Published private(set) var llmConfiguration: OptionalLLMConfiguration?
    private var appliedProvider: ProviderDraft
    private struct SavedProvider: Codable { let endpoint: String, model: String, account: String? }
    @Published var autoSummarize: Bool { didSet { defaults.set(autoSummarize, forKey: Keys.autoSummarize) } }
    /// Automatic summaries wait until the speakers have names.
    @Published var waitForSpeakerNames: Bool { didSet { defaults.set(waitForSpeakerNames, forKey: Keys.waitForSpeakerNames) } }
    /// Write Cleanly and Translate rewrite every line, which small models do badly, so they can use another provider
    /// than the summary. Nil: the same one.
    @Published var rewriteProviderKind: SummaryProviderKind? {
        didSet { defaults.set(rewriteProviderKind?.rawValue ?? "", forKey: Keys.rewriteProviderKind); fillMissingCLIPath() }
    }
    @Published var summaryProviderKind: SummaryProviderKind {
        didSet {
            defaults.set(summaryProviderKind.rawValue, forKey: Keys.summaryProviderKind)
            fillMissingCLIPath()
        }
    }
    @Published var claudeExecutablePath: String { didSet { defaults.set(claudeExecutablePath, forKey: Keys.claudeExecutable) } }
    @Published var codexExecutablePath: String { didSet { defaults.set(codexExecutablePath, forKey: Keys.codexExecutable) } }
    @Published var transcriptionMode: TranscriptionMode { didSet { defaults.set(transcriptionMode.rawValue, forKey: Keys.transcriptionMode) } }
    @Published var onlineModel: String { didSet { defaults.set(onlineModel, forKey: Keys.onlineModel) } }
    /// The host the user agreed to upload audio to. Online transcription stays off until this matches the service's host.
    @Published var onlineAudioAcknowledgedHost: String { didSet { defaults.set(onlineAudioAcknowledgedHost, forKey: Keys.onlineAcknowledgedHost) } }
    @Published var onlineKeyDraft = ""
    @Published private var savedOnlineKey = ""
    @Published private(set) var statusMessage: String?
    @Published private(set) var downloadingModel: WhisperModel?
    /// True while what is downloading is the model's Core ML encoder, not the model itself.
    @Published private(set) var downloadingEncoder = false
    @Published private(set) var downloadProgress = 0.0
    /// True while whisper.cpp loads the Core ML encoder once so macOS compiles it, instead of the first transcription doing it.
    @Published private(set) var preparingModel = false

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let warmedEncoder = "LessLimitless.warmedEncoder"
        static let whisperExecutable = "LessLimitless.whisperExecutable"
        static let whisperModel = "LessLimitless.whisperModel"
        static let transcriptionLanguage = "LessLimitless.transcriptionLanguage"
        static let spokenLanguages = "Pendant.spokenLanguages"
        static let encounterGapMinutes = "LessLimitless.encounterGapMinutes"
        static let freePendantStorage = "LessLimitless.freePendantStorageAfterSync"
        static let autoSyncPendant = "LessLimitless.autoSyncPendant"
        static let staleSyncLimitHours = "Pendant.staleSyncLimitHours"
        static let showMacRecording = "LessLimitless.showMacRecording"
        static let llmEndpoint = "LessLimitless.llmEndpoint"
        static let llmModel = "LessLimitless.llmModel"
        static let autoSummarize = "LessLimitless.autoSummarize"
        static let waitForSpeakerNames = "LessLimitless.waitForSpeakerNames"
        static let summaryProviderKind = "LessLimitless.summaryProviderKind"
        static let rewriteProviderKind = "LessLimitless.rewriteProviderKind"
        static let claudeExecutable = "LessLimitless.claudeExecutable"
        static let codexExecutable = "LessLimitless.codexExecutable"
        static let transcriptionMode = "LessLimitless.transcriptionMode"
        static let onlineModel = "LessLimitless.onlineTranscriptionModel"
        static let onlineAcknowledgedHost = "LessLimitless.onlineAudioAcknowledgedHost"
        static let onlineKeyAccount = "elevenlabs-api-key"
        static let provider = "Chinwaggle.httpProvider"
        static let service = AppIdentity.bundleIdentifier
    }

    init() {
        let savedExecutable = defaults.string(forKey: Keys.whisperExecutable)
        // A saved path to a copy of whisper that is gone (an app rebuilt without it, a moved file) is no use:
        // use the one bundled in the app instead.
        whisperExecutablePath = savedExecutable.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? Self.bundledWhisperExecutablePath ?? savedExecutable ?? ""
        // The saved path can point at a model that no longer exists (e.g. the
        // model that used to be bundled in the app) — fall back to the best
        // downloaded one, or empty to trigger the first-run download prompt.
        let savedModel = defaults.string(forKey: Keys.whisperModel)
            .flatMap { FileManager.default.isReadableFile(atPath: $0) ? $0 : nil }
        whisperModelPath = savedModel ?? Self.modelStore.bestInstalled().map { Self.modelStore.url(for: $0).path } ?? ""
        transcriptionLanguage = defaults.string(forKey: Keys.transcriptionLanguage).flatMap(TranscriptionLanguage.init) ?? .auto
        spokenLanguages = SpokenLanguages.valid(defaults.stringArray(forKey: Keys.spokenLanguages), mac: Locale.preferredLanguages)
        let savedGap = defaults.double(forKey: Keys.encounterGapMinutes)
        encounterGapMinutes = savedGap > 0 ? savedGap : Double(PendantSessionAssembler.defaultEncounterGapMilliseconds) / 60_000
        freePendantStorageAfterSync = defaults.bool(forKey: Keys.freePendantStorage)
        autoSyncPendant = defaults.object(forKey: Keys.autoSyncPendant) as? Bool ?? true
        staleSyncLimitHours = defaults.object(forKey: Keys.staleSyncLimitHours) as? Double ?? StaleSyncAlert.defaultLimitHours
        showMacRecording = defaults.object(forKey: Keys.showMacRecording) as? Bool ?? true
        let profile = defaults.data(forKey: Keys.provider).flatMap { try? JSONDecoder().decode(SavedProvider.self, from: $0) }
        var draft = ProviderDraft(endpoint: profile?.endpoint ?? defaults.string(forKey: Keys.llmEndpoint) ?? "http://localhost:11434/v1/chat/completions",
                                  model: profile?.model ?? defaults.string(forKey: Keys.llmModel) ?? "")
        // The legacy key has no trustworthy origin. It stays in Keychain but must be re-entered.
        if let account = profile?.account, account == draft.account {
            draft.key = Keychain.value(service: Keys.service, account: account) ?? ""
        }
        providerDraft = draft
        appliedProvider = draft
        let confirmed = profile != nil && (profile?.account == nil || !draft.key.isEmpty)
        llmConfiguration = confirmed ? draft.configuration : nil
        // Summaries now also produce a title and a todo list, and no recording
        // is ever sent anywhere until a provider is actually configured below
        // (llmConfiguration/CLI resolution stays nil otherwise) — so defaulting
        // on costs nothing for an unconfigured install.
        autoSummarize = defaults.object(forKey: Keys.autoSummarize) as? Bool ?? true
        waitForSpeakerNames = defaults.object(forKey: Keys.waitForSpeakerNames) as? Bool ?? true
        // First launch: the model built into the Mac when it can run, unless an endpoint was already set up.
        summaryProviderKind = defaults.string(forKey: Keys.summaryProviderKind).flatMap(SummaryProviderKind.init)
            ?? (draft.model.isEmpty && AppleIntelligenceBackend.availability == nil ? .appleIntelligence : .httpEndpoint)
        rewriteProviderKind = defaults.string(forKey: Keys.rewriteProviderKind).flatMap(SummaryProviderKind.init)
        let savedClaude = defaults.string(forKey: Keys.claudeExecutable)
        claudeExecutablePath = (savedClaude?.isEmpty == false ? savedClaude : nil) ?? Self.resolveExecutable("claude") ?? ""
        let savedCodex = defaults.string(forKey: Keys.codexExecutable)
        codexExecutablePath = (savedCodex?.isEmpty == false ? savedCodex : nil) ?? Self.resolveExecutable("codex") ?? ""
        transcriptionMode = defaults.string(forKey: Keys.transcriptionMode).flatMap(TranscriptionMode.init) ?? .local
        onlineModel = defaults.string(forKey: Keys.onlineModel) ?? ElevenLabsTranscriber.defaultModel
        onlineAudioAcknowledgedHost = defaults.string(forKey: Keys.onlineAcknowledgedHost) ?? ""
        let saved = Keychain.value(service: Keys.service, account: Keys.onlineKeyAccount) ?? ""
        onlineKeyDraft = saved
        savedOnlineKey = saved
        fillMissingCLIPath()
    }

    /// Choosing the Claude or Codex CLI picks its executable by itself when the saved path is missing or
    /// no longer runs (it was moved or uninstalled). A path the user chose that still works is left alone.
    private func fillMissingCLIPath() {
        switch summaryProviderKind {
        case .claudeCLI:
            if !FileManager.default.isExecutableFile(atPath: claudeExecutablePath), let found = Self.resolveExecutable("claude") { claudeExecutablePath = found }
        case .codexCLI:
            if !FileManager.default.isExecutableFile(atPath: codexExecutablePath), let found = Self.resolveExecutable("codex") { codexExecutablePath = found }
        case .httpEndpoint, .appleIntelligence:
            break
        }
    }

    /// Where the Claude or Codex CLI, or the bundled whisper, is found without any setting: for "Use Detected".
    func detectedExecutable(_ tool: DetectableTool) -> String? {
        switch tool {
        case .claude: Self.resolveExecutable("claude")
        case .codex: Self.resolveExecutable("codex")
        case .whisper: Self.bundledWhisperExecutablePath
        }
    }

    enum DetectableTool { case claude, codex, whisper }

    func cancelProviderChanges() { providerDraft = appliedProvider }

    func applyProvider() {
        let draft = providerDraft
        guard let account = draft.account, let config = draft.configuration else {
            statusMessage = "Enter a valid provider address and model."
            return
        }
        do {
            let profile = try JSONEncoder().encode(SavedProvider(endpoint: draft.endpoint, model: draft.model, account: draft.key.isEmpty ? nil : account))
            try Keychain.save(draft.key, service: Keys.service, account: account)
            defaults.set(profile, forKey: Keys.provider)
            llmConfiguration = config
            appliedProvider = draft
            statusMessage = "Provider settings saved."
        } catch { statusMessage = "Could not save provider settings." }
    }

    func saveOnlineKey() {
        do {
            try Keychain.save(onlineKeyDraft, service: Keys.service, account: Keys.onlineKeyAccount)
            savedOnlineKey = onlineKeyDraft
            statusMessage = "Transcription key saved in Keychain"
        } catch {
            statusMessage = "Could not save the transcription key"
        }
    }

    /// The host audio would be uploaded to when Online is chosen.
    var onlineHost: String { ElevenLabsTranscriber.defaultEndpoint.host ?? "" }

    /// The user has agreed to upload audio to the online service's host.
    var onlineAudioAcknowledged: Bool { onlineAudioAcknowledgedHost == onlineHost }

    /// What every Transcribe control uses; nil when the chosen way is not ready (no whisper model, or Online
    /// without a key or without the user's agreement), so nothing can start, and nothing is uploaded unasked.
    var transcriptionChoice: TranscriptionChoice? {
        switch transcriptionMode {
        case .local:
            return transcriptionJobTemplate.map(TranscriptionChoice.local)
        case .online:
            guard let permission = uploadPermission else { return nil }
            let backend = ElevenLabsTranscriber(apiKey: permission.key, model: permission.model).checking { [weak self] in
                try permission.require(await self?.uploadPermission)
            }
            return .online(backend, spokenLanguages: spokenLanguages)
        }
    }

    private var uploadPermission: ElevenLabsTranscriber.Permission? {
        .init(online: transcriptionMode == .online, acknowledged: onlineAudioAcknowledged, savedKey: savedOnlineKey, model: onlineModel)
    }

    var encounterGapMilliseconds: UInt64 { UInt64(encounterGapMinutes * 60_000) }

    /// The backend `generateSummary` should use, or nil when the selected
    /// provider isn't configured/installed. GUI apps launched from Finder don't
    /// inherit a login shell's PATH, so CLI paths are resolved once at launch
    /// (`resolveExecutable`) and can be overridden here like the whisper paths.
    var summaryBackend: (any SummaryBackend)? { backend(for: summaryProviderKind) }

    var automaticSummaryBackend: (any SummaryBackend)? {
        guard autoSummarize, let backend = summaryBackend else { return nil }
        if backend is AppleIntelligenceBackend { return backend }
        return backend.checking { [weak self] in
            guard await self?.autoSummarize == true else { throw RecordingAccess.Denied.provider }
        }
    }

    /// For Write Cleanly and Translate: the rewrite provider, or the summary provider when none is chosen.
    var rewriteBackend: (any SummaryBackend)? { backend(for: rewriteProviderKind ?? summaryProviderKind, rewrite: true) }

    private func backend(for kind: SummaryProviderKind, rewrite: Bool = false) -> (any SummaryBackend)? {
        let selected = providerIdentity(kind)
        let check: SendCheck = { [weak self] in
            guard await self?.currentProvider(rewrite: rewrite) == selected else { throw RecordingAccess.Denied.provider }
        }
        switch kind {
        case .appleIntelligence:
            return AppleIntelligenceBackend.availability == nil ? AppleIntelligenceBackend() : nil
        case .httpEndpoint:
            guard let configuration = llmConfiguration else { return nil }
            return HTTPSummaryBackend(configuration: configuration).checking(check)
        case .claudeCLI:
            guard !claudeExecutablePath.isEmpty else { return nil }
            return CLISummaryBackend(tool: .claude, executableURL: URL(fileURLWithPath: claudeExecutablePath)).checking(check)
        case .codexCLI:
            guard !codexExecutablePath.isEmpty else { return nil }
            return CLISummaryBackend(tool: .codex, executableURL: URL(fileURLWithPath: codexExecutablePath)).checking(check)
        }
    }

    private enum ProviderIdentity: Equatable, Sendable {
        case apple, http(OptionalLLMConfiguration?), claude(String), codex(String)
    }

    private func currentProvider(rewrite: Bool) -> ProviderIdentity {
        providerIdentity(rewrite ? (rewriteProviderKind ?? summaryProviderKind) : summaryProviderKind)
    }

    private func providerIdentity(_ kind: SummaryProviderKind) -> ProviderIdentity {
        switch kind {
        case .appleIntelligence: .apple
        case .httpEndpoint: .http(llmConfiguration)
        case .claudeCLI: .claude(claudeExecutablePath)
        case .codexCLI: .codex(codexExecutablePath)
        }
    }

    /// Who the summary provider sends text to, or nil when it stays on this Mac (or none is set up).
    var summaryDestination: String? { destination(of: summaryProviderKind) }

    /// Who Write Cleanly and Translate send text to, or nil when it stays on this Mac (or none is set up).
    var rewriteDestination: String? { destination(of: rewriteProviderKind ?? summaryProviderKind) }

    /// For the confirmations of Write Cleanly and Translate.
    var rewritePrivacyText: String {
        rewriteDestination.map { "The transcript text is sent to \($0)." } ?? "The text stays on this Mac."
    }

    private func destination(of kind: SummaryProviderKind) -> String? {
        guard backend(for: kind) != nil else { return nil }
        switch kind {
        case .appleIntelligence: return nil
        case .httpEndpoint:
            let host = llmConfiguration?.endpoint.host?.lowercased() ?? ""
            return OptionalLLMProvider.isLoopback(host) ? nil : host
        case .claudeCLI: return "Anthropic"
        case .codexCLI: return "OpenAI"
        }
    }

    /// What the sidebar footer says about where transcript text can go. Audio and
    /// transcription stay on the Mac unless Online transcription is on; summaries
    /// can only go to the configured provider.
    /// Where transcript text can go (to the summary provider), for the confirmations that send text and the conversation finder.
    var summaryPrivacyStatus: (text: String, symbol: String) {
        guard let destination = summaryDestination else { return (text: "Local only", symbol: "lock.fill") }
        let text = autoSummarize ? "Summaries sent to \(destination)" : "Summaries sent to \(destination) on request"
        return (text, "icloud.and.arrow.up")
    }

    /// The sidebar footer: where audio goes (only if Online transcription is on) and where transcript text can go.
    var privacyStatus: (text: String, symbol: String) {
        var summaries = summaryPrivacyStatus
        if summaryDestination == nil, let rewrites = rewriteDestination { summaries = ("Rewrites sent to \(rewrites) on request", "icloud.and.arrow.up") }
        guard transcriptionMode == .online, onlineAudioAcknowledged else {
            return summaries.text == "Local only" ? ("Local processing", summaries.symbol) : summaries
        }
        let audio = "Audio sent to \(onlineHost)"
        return (summaries.text == "Local only" ? audio : "\(audio) · \(summaries.text)", "icloud.and.arrow.up")
    }

    private static func resolveExecutable(_ name: String) -> String? {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let searchDirectories = envPath.split(separator: ":").map(String.init)
            + ["\(NSHomeDirectory())/.local/bin", "\(NSHomeDirectory())/.claude/local", "\(NSHomeDirectory())/.npm-global/bin",
               "\(NSHomeDirectory())/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return searchDirectories
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var transcriptionJobTemplate: LocalTranscriptionJob? {
        guard whisperExecutableIsUsable, !whisperModelPath.isEmpty else { return nil }
        let executable = URL(fileURLWithPath: whisperExecutablePath)
        let model = URL(fileURLWithPath: whisperModelPath)
        // VAD deliberately not wired in: whisper.cpp's --vad reliably segfaults on
        // real pendant audio (upstream bug, e.g. ggml-org/whisper.cpp#3595) when a
        // stretch has no detected speech. Repeat loops are cleaned up afterwards by
        // collapsingHallucinatedRepeats; re-enable vadModelURL once that's fixed upstream.
        var job = LocalTranscriptionJob.whisperCPP(
            executableURL: executable,
            modelURL: model,
            audioURL: URL(fileURLWithPath: "/placeholder.wav"),
            additionalArguments: ["-l", transcriptionLanguage.whisperCode, "-pp"] // -pp: print progress, shown while it runs
        )
        job.spokenLanguages = spokenLanguages
        return job
    }

    /// The whisper.cpp CLI bundled into Contents/Resources by scripts/build-macos.sh, if present.
    static var bundledWhisperExecutablePath: String? {
        Bundle.main.url(forResource: "whisper-cli", withExtension: nil)?.path
    }

    static let modelStore = WhisperModelStore(
        directory: AppIdentity.libraryRoot().appendingPathComponent("models", isDirectory: true)
    )

    /// First run: the engine ships with the app but no model has been downloaded yet.
    var whisperExecutableIsUsable: Bool { FileManager.default.isExecutableFile(atPath: whisperExecutablePath) }

    /// Why transcription cannot run, when a model is chosen but whisper.cpp itself is missing. Nil otherwise.
    var transcriptionSetupProblem: String? {
        guard !whisperModelPath.isEmpty, !whisperExecutableIsUsable else { return nil }
        return whisperExecutablePath.isEmpty
            ? "Transcription needs whisper.cpp, and none is set."
            : "Transcription can't start: whisper.cpp was not found at \(whisperExecutablePath)."
    }

    var needsModel: Bool { !whisperExecutablePath.isEmpty && whisperModelPath.isEmpty }

    func isInstalled(_ model: WhisperModel) -> Bool { Self.modelStore.isInstalled(model) }

    func isSelected(_ model: WhisperModel) -> Bool { whisperModelPath == Self.modelStore.url(for: model).path }

    /// Selects `model`, downloading it first if needed. Larger models hallucinate
    /// non-Latin gibberish on noisy/silent pendant audio noticeably less
    /// (confirmed by A/B testing small vs medium on real recordings).
    func useModel(_ model: WhisperModel) async {
        guard downloadingModel == nil else { return }
        if !isInstalled(model) {
            downloadingModel = model
            downloadProgress = 0
            statusMessage = "Downloading \(model.title) model (\(model.sizeLabel))…"
            defer { downloadingModel = nil }
            do {
                try await Self.modelStore.download(model) { [weak self] fraction in
                    Task { @MainActor in self?.downloadProgress = fraction }
                }
            } catch WhisperModelError.checksumMismatch {
                statusMessage = "Downloaded model failed verification, try again"
                return
            } catch {
                statusMessage = "Could not download the \(model.title) model"
                return
            }
        }
        whisperModelPath = Self.modelStore.url(for: model).path
        statusMessage = "\(model.title) model selected"
    }

    func isEncoderInstalled(_ model: WhisperModel) -> Bool { Self.modelStore.isEncoderInstalled(model) }

    /// Downloads the Core ML encoder that sits next to `model`: whisper.cpp then runs its encoder on the Neural Engine,
    /// which is about twice as fast overall. Only when the user asks (Speed Up): without it the GPU (Metal) is used,
    /// so a failure here costs speed and nothing else.
    func downloadEncoder(_ model: WhisperModel) async {
        guard downloadingModel == nil else { return }
        downloadingModel = model
        downloadingEncoder = true
        downloadProgress = 0
        statusMessage = "Downloading the Neural Engine encoder (\(model.encoderSizeLabel))…"
        defer { downloadingModel = nil; downloadingEncoder = false }
        do {
            try await Self.modelStore.downloadEncoder(model) { [weak self] fraction in
                Task { @MainActor in self?.downloadProgress = fraction }
            }
        } catch {
            statusMessage = "Could not download the Neural Engine encoder; transcription will use the GPU"
            return
        }
        statusMessage = "Neural Engine encoder installed"
        await warmUpEncoderIfNeeded()
    }

    /// The first time the encoder is used, macOS compiles it for the Neural Engine, which takes about half a minute and
    /// is kept for this macOS version. Doing it here, in the background, keeps that wait out of a transcription. It runs
    /// again after a macOS update, which is when the kept copy is gone.
    func warmUpEncoderIfNeeded() async {
        guard !preparingModel, whisperExecutableIsUsable, !whisperModelPath.isEmpty,
              let model = WhisperModel.allCases.first(where: isSelected), Self.modelStore.isEncoderInstalled(model) else { return }
        let marker = "\(ProcessInfo.processInfo.operatingSystemVersionString)|\(model.fileName)"
        guard defaults.string(forKey: Keys.warmedEncoder) != marker else { return }
        preparingModel = true
        defer { preparingModel = false }
        let executable = URL(fileURLWithPath: whisperExecutablePath), modelPath = whisperModelPath
        let done = await Task.detached(priority: .utility) { () -> Bool in
            // A second of silence is enough: whisper.cpp loads the encoder before it looks at the audio.
            let wav = FileManager.default.temporaryDirectory.appendingPathComponent("warm-up-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            guard (try? WhisperLanguageDetector.wavFile(pcm16: Data(count: 32_000), sampleRate: 16_000).write(to: wav)) != nil else { return false }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["-m", modelPath, "-f", wav.path, "-l", "en", "-nt", "-np"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
        if done { defaults.set(marker, forKey: Keys.warmedEncoder) }
    }
}
private enum Keychain {
    static func value(service: String, account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String, service: String, account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data(value.utf8)
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
        } else if status != errSecSuccess {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
