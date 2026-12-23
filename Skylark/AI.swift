import SwiftUI
import WebKit

// MARK: - AI providers
//
// A provider is an OpenAI-compatible endpoint (base URL + model) with
// one or more API keys. Provider metadata persists as JSON in
// UserDefaults; key *values* never do — each lives in the Keychain
// under "aiKey-<keyID>". The legacy single-endpoint settings
// (aiBaseURL / aiModel / Keychain "aiAPIKey") migrate once into a
// provider named "Default".

struct AIKey: Identifiable, Codable, Equatable, Hashable {
    var id = UUID()
    var name: String = ""
    var enabled: Bool = true
}

struct AIProvider: Identifiable, Codable, Equatable, Hashable {
    var id = UUID()
    var name: String = ""
    var baseURL: String = "https://api.openai.com/v1"
    var model: String = "gpt-4o-mini"
    var enabled: Bool = true
    var keys: [AIKey] = []

    /// Base URL with whitespace and trailing slashes removed.
    var normalizedBaseURL: String {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    /// Full chat-completions request address derived from the base URL.
    /// A base that already ends in /chat/completions is used as-is.
    var requestURLString: String {
        let base = normalizedBaseURL
        if base.hasSuffix("/chat/completions") { return base }
        return base + "/chat/completions"
    }

    var modelsURLString: String {
        var base = normalizedBaseURL
        if base.hasSuffix("/chat/completions") {
            base = String(base.dropLast("/chat/completions".count))
        }
        return base + "/models"
    }

    var enabledKeyCount: Int { keys.filter(\.enabled).count }

    /// Two-letter avatar initials from the provider name.
    var initials: String {
        let words = name.split(separator: " ").prefix(2)
        let letters = words.compactMap { $0.first }
        if letters.isEmpty { return "AI" }
        return String(letters).uppercased()
    }
}

@MainActor
final class AIProviderStore: ObservableObject {
    static let shared = AIProviderStore()

    @Published var providers: [AIProvider] = [] {
        didSet { persist() }
    }

    private let defaults = UserDefaults.standard
    private var loading = true

    init() {
        if let data = defaults.data(forKey: "aiProviders"),
           let decoded = try? JSONDecoder().decode([AIProvider].self, from: data) {
            providers = decoded
        }
        loading = false
        if providers.isEmpty, !defaults.bool(forKey: "aiProvidersMigrated") {
            migrateLegacy()
        }
        defaults.set(true, forKey: "aiProvidersMigrated")
    }

    private func migrateLegacy() {
        let legacyBase = defaults.string(forKey: "aiBaseURL") ?? "https://api.openai.com/v1"
        let legacyModel = defaults.string(forKey: "aiModel") ?? "gpt-4o-mini"
        let legacyKey = Keychain.get("aiAPIKey")
        var provider = AIProvider(name: "Default",
                                  baseURL: legacyBase,
                                  model: legacyModel,
                                  enabled: true)
        if !legacyKey.isEmpty {
            let key = AIKey(name: "Default", enabled: true)
            provider.keys = [key]
            Keychain.set(legacyKey, for: Self.keychainKey(for: key.id))
        }
        providers = [provider]
    }

    private func persist() {
        guard !loading else { return }
        if let data = try? JSONEncoder().encode(providers) {
            defaults.set(data, forKey: "aiProviders")
        }
        // Keep the legacy fields pointing at the active provider so a
        // backup/restore round-trip still carries a sane endpoint.
        if let active = activeProvider {
            defaults.set(active.baseURL, forKey: "aiBaseURL")
            defaults.set(active.model, forKey: "aiModel")
        }
    }

    static func keychainKey(for keyID: UUID) -> String { "aiKey-\(keyID.uuidString)" }

    func keyValue(for key: AIKey) -> String {
        Keychain.get(Self.keychainKey(for: key.id))
    }

    func setKeyValue(_ value: String, for key: AIKey) {
        Keychain.set(value, for: Self.keychainKey(for: key.id))
        objectWillChange.send()
    }

    /// First enabled provider that has an enabled key with a value.
    var activeProvider: AIProvider? {
        providers.first { provider in
            provider.enabled && provider.keys.contains {
                $0.enabled && !keyValue(for: $0).isEmpty
            }
        }
    }

    /// Active provider plus its first enabled, non-empty key value.
    func activeCredentials() -> (provider: AIProvider, keyValue: String)? {
        guard let provider = activeProvider,
              let key = provider.keys.first(where: {
                  $0.enabled && !keyValue(for: $0).isEmpty
              }) else { return nil }
        return (provider, keyValue(for: key))
    }

    @discardableResult
    func addProvider() -> AIProvider {
        let provider = AIProvider(name: String(localized: "New Provider"))
        providers.append(provider)
        return provider
    }

    func provider(id: UUID) -> AIProvider? {
        providers.first { $0.id == id }
    }

    /// Insert or replace by id.
    func update(_ provider: AIProvider) {
        if let index = providers.firstIndex(where: { $0.id == provider.id }) {
            // Removing a key row must also remove its Keychain value.
            let kept = Set(provider.keys.map(\.id))
            for old in providers[index].keys where !kept.contains(old.id) {
                Keychain.set("", for: Self.keychainKey(for: old.id))
            }
            providers[index] = provider
        } else {
            providers.append(provider)
        }
    }

    func delete(_ provider: AIProvider) {
        for key in provider.keys {
            Keychain.set("", for: Self.keychainKey(for: key.id))
        }
        providers.removeAll { $0.id == provider.id }
    }

    @discardableResult
    func addKey(to providerID: UUID) -> AIKey? {
        guard let index = providers.firstIndex(where: { $0.id == providerID })
        else { return nil }
        let key = AIKey(name: "Key \(providers[index].keys.count + 1)", enabled: true)
        providers[index].keys.append(key)
        return key
    }

    func deleteKey(_ key: AIKey, from providerID: UUID) {
        Keychain.set("", for: Self.keychainKey(for: key.id))
        guard let index = providers.firstIndex(where: { $0.id == providerID })
        else { return }
        providers[index].keys.removeAll { $0.id == key.id }
    }
}

// MARK: - AI service

enum AIService {
    struct ChatMessage: Codable {
        var role: String
        var content: String
    }

    private struct RequestBody: Codable {
        var model: String
        var messages: [ChatMessage]
        var stream: Bool
    }

    private struct ResponseBody: Codable {
        struct Choice: Codable {
            struct Message: Codable { var content: String? }
            var message: Message?
        }
        var choices: [Choice]?
    }

    private struct ModelsResponse: Codable {
        struct Model: Codable { var id: String }
        var data: [Model]?
    }

    enum AIError: LocalizedError {
        case notConfigured
        case http(Int, String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return String(localized: "AI is not configured. Add an AI provider with an API key in Settings.")
            case .http(let code, let body):
                return "HTTP \(code): \(body.prefix(300))"
            case .badResponse:
                return String(localized: "Unexpected response from AI service")
            }
        }
    }

    /// Chat through the active provider (first enabled provider with
    /// an enabled key). The `settings` parameter is kept for call-site
    /// compatibility; endpoint/key/model now come from AIProviderStore.
    @MainActor
    static func chat(settings: Settings, messages: [ChatMessage]) async throws -> String {
        try await chat(messages: messages)
    }

    @MainActor
    static func chat(messages: [ChatMessage]) async throws -> String {
        guard let (provider, keyValue) = AIProviderStore.shared.activeCredentials() else {
            throw AIError.notConfigured
        }
        return try await performChat(provider: provider,
                                     keyValue: keyValue,
                                     model: provider.model,
                                     messages: messages)
    }

    /// One-shot connectivity/model check for the provider editor.
    /// Returns the model's reply (truncated by the caller for display).
    @MainActor
    static func test(provider: AIProvider, key: AIKey, model: String) async throws -> String {
        try await test(provider: provider,
                       key: AIProviderStore.shared.keyValue(for: key),
                       model: model)
    }

    static func test(provider: AIProvider, key: String, model: String) async throws -> String {
        try await performChat(
            provider: provider,
            keyValue: key,
            model: model.trimmingCharacters(in: .whitespaces),
            messages: [ChatMessage(role: "user", content: "Reply with: OK")],
            timeout: 30)
    }

    /// GET {baseURL}/models. Returns [] on any failure so the editor
    /// can fall back to free-text model entry.
    @MainActor
    static func fetchModels(provider: AIProvider) async -> [String] {
        let keyValue = provider.keys.first(where: \.enabled)
            .map { AIProviderStore.shared.keyValue(for: $0) } ?? ""
        return await fetchModels(provider: provider, keyValue: keyValue)
    }

    static func fetchModels(provider: AIProvider, keyValue: String) async -> [String] {
        guard let url = URL(string: provider.modelsURLString),
              url.scheme == "http" || url.scheme == "https" else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        if !keyValue.isEmpty {
            request.setValue("Bearer \(keyValue)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(ModelsResponse.self, from: data)
        else { return [] }
        return (decoded.data ?? []).map(\.id).sorted()
    }

    private static func performChat(provider: AIProvider,
                                    keyValue: String,
                                    model: String,
                                    messages: [ChatMessage],
                                    timeout: TimeInterval = 120) async throws -> String {
        let key = keyValue.trimmingCharacters(in: .whitespaces)
        let model = model.trimmingCharacters(in: .whitespaces)
        guard !provider.normalizedBaseURL.isEmpty, !key.isEmpty, !model.isEmpty,
              let url = URL(string: provider.requestURLString),
              url.scheme == "http" || url.scheme == "https" else {
            throw AIError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(
            RequestBody(model: model, messages: messages, stream: false))
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw AIError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let decoded = try? JSONDecoder().decode(ResponseBody.self, from: data),
              let content = decoded.choices?.first?.message?.content, !content.isEmpty else {
            throw AIError.badResponse
        }
        return content
    }

    @MainActor
    static func extractPageText(_ webView: WKWebView) async -> String {
        let js = """
        (function() {
          var t = document.body ? document.body.innerText : '';
          return (document.title + '\\n' + location.href + '\\n\\n' + t).slice(0, 12000);
        })()
        """
        let result = try? await webView.evaluateJavaScript(js)
        return (result as? String) ?? ""
    }

    @MainActor
    static func extractSelection(_ webView: WKWebView) async -> String {
        let result = try? await webView.evaluateJavaScript("window.getSelection().toString()")
        return (result as? String) ?? ""
    }
}

// MARK: - AI panel

struct AIPanelView: View {
    @ObservedObject var store: BrowserStore
    /// Page menu's 翻译网站… entry: run the translate flow as soon
    /// as the panel appears instead of waiting for the button.
    var autoTranslate = false
    @ObservedObject private var providerStore = AIProviderStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var answer = ""
    @State private var isWorking = false
    @State private var errorText: String?
    @State private var didAutoTranslate = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let active = providerStore.activeProvider {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.secondary)
                        Text("\(active.name) · \(active.model)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                } else {
                    Label("No AI provider is enabled. Add one in Settings > AI Providers.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button {
                        run(prompt: String(localized: "Summarize this page concisely, keeping key facts, numbers and conclusions."))
                    } label: {
                        Label("Summarize Page", systemImage: "text.alignleft")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        translate()
                    } label: {
                        Label("Translate", systemImage: "character.bubble")
                    }
                    .buttonStyle(.bordered)
                }
                .disabled(isWorking)

                HStack(spacing: 8) {
                    TextField("Ask about this page", text: $question)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.send)
                        .onSubmit { ask() }
                    Button("Ask") { ask() }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking || question.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if isWorking {
                    ProgressView()
                }
                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ScrollView {
                    Text(answer.isEmpty
                         ? String(localized: "AI answers appear here. Configure an AI provider in Settings first.")
                         : answer)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .navigationTitle("AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if autoTranslate, !didAutoTranslate {
                didAutoTranslate = true
                translate()
            }
        }
    }

    private func ask() {
        let q = question.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        run(prompt: q)
    }

    private func translate() {
        Task { @MainActor in
            guard let webView = store.selectedWebView else { return }
            let selection = await AIService.extractSelection(webView)
            if selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                run(prompt: String(localized: "Translate this page into the user's language, keeping structure and meaning."))
            } else {
                await perform(messages: [
                    .init(role: "system", content: "You are a translator. Translate the user's text into their language; if it is already Chinese, translate to English, otherwise translate to Chinese. Output only the translation."),
                    .init(role: "user", content: selection),
                ])
            }
        }
    }

    private func run(prompt: String) {
        Task { @MainActor in
            guard let webView = store.selectedWebView else {
                errorText = String(localized: "No page is open")
                return
            }
            let pageText = await AIService.extractPageText(webView)
            await perform(messages: [
                .init(role: "system", content: "You are a helpful assistant inside a web browser. Answer based on the page content provided. Reply in the user's language."),
                .init(role: "user", content: "\(prompt)\n\n--- Page content ---\n\(pageText)"),
            ])
        }
    }

    @MainActor
    private func perform(messages: [AIService.ChatMessage]) async {
        isWorking = true
        errorText = nil
        defer { isWorking = false }
        do {
            answer = try await AIService.chat(settings: store.settings, messages: messages)
        } catch {
            errorText = error.localizedDescription
        }
    }
}
