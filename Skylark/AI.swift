import SwiftUI
import WebKit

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

    enum AIError: LocalizedError {
        case notConfigured
        case http(Int, String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return String(localized: "AI is not configured. Set the API base URL, API key and model in Settings.")
            case .http(let code, let body):
                return "HTTP \(code): \(body.prefix(300))"
            case .badResponse:
                return String(localized: "Unexpected response from AI service")
            }
        }
    }

    /// OpenAI-compatible POST {baseURL}/chat/completions (non-streaming).
    static func chat(settings: Settings, messages: [ChatMessage]) async throws -> String {
        let base = settings.aiBaseURL.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = Keychain.get("aiAPIKey")
        let model = settings.aiModel.trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty, !key.isEmpty, !model.isEmpty,
              let url = URL(string: "\(base)/chat/completions") else {
            throw AIError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(
            RequestBody(model: model, messages: messages, stream: false))
        request.timeoutInterval = 120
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

struct AIPanelView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var answer = ""
    @State private var isWorking = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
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
                         ? String(localized: "AI answers appear here. Configure the API in Settings first.")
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
