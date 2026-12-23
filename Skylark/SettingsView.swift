import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct SettingsView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey: String = Keychain.get("aiAPIKey")
    @State private var filterStatus: String?
    @State private var updatingFilters = false
    @State private var dataStatus: String?
    @State private var exportingBookmarks = false
    @State private var importingBookmarks = false
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupText = ""

    private var settings: Settings { store.settings }

    var body: some View {
        NavigationStack {
            Form {
                Section("Search") {
                    Picker("Search Engine", selection: Binding(
                        get: { settings.searchEngine },
                        set: { settings.searchEngine = $0 })) {
                        ForEach(SearchEngine.allCases) { engine in
                            Text(engine.label).tag(engine)
                        }
                    }
                    Toggle("Search Suggestions", isOn: Binding(
                        get: { settings.searchSuggestionsEnabled },
                        set: { settings.searchSuggestionsEnabled = $0 }))
                }

                Section {
                    Picker("User Agent", selection: Binding(
                        get: { settings.uaPreset },
                        set: { settings.uaPreset = $0; store.refreshAllWebViews() })) {
                        ForEach(UAPreset.allCases) { preset in
                            Text(LocalizedStringKey(preset.label)).tag(preset)
                        }
                    }
                    if settings.uaPreset == .custom {
                        TextField("Custom User Agent", text: Binding(
                            get: { settings.customUA },
                            set: { settings.customUA = $0 }),
                            axis: .vertical)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                            .onSubmit { store.refreshAllWebViews() }
                    }
                } header: {
                    Text("User Agent")
                } footer: {
                    Text("Applies to all tabs. Reload the page to take effect.")
                }

                Section {
                    Toggle("Disable WebRTC", isOn: Binding(
                        get: { settings.disableWebRTC },
                        set: { settings.disableWebRTC = $0; store.refreshAllWebViews() }))
                    Toggle("Block App Redirects", isOn: Binding(
                        get: { settings.blockAppRedirects },
                        set: { settings.blockAppRedirects = $0; store.refreshAllWebViews() }))
                } header: {
                    Text("Privacy")
                }

                Section {
                    Toggle("Ad Blocking", isOn: Binding(
                        get: { settings.adBlockEnabled },
                        set: { settings.adBlockEnabled = $0; store.refreshAllWebViews() }))
                    Toggle("Cosmetic Filtering", isOn: Binding(
                        get: { settings.cosmeticFilteringEnabled },
                        set: { settings.cosmeticFilteringEnabled = $0; store.refreshAllWebViews() }))
                        .disabled(!settings.adBlockEnabled)
                    TextField("Filter Update URL", text: Binding(
                        get: { settings.filterUpdateURL },
                        set: { settings.filterUpdateURL = $0 }))
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        updateFilters()
                    } label: {
                        if updatingFilters {
                            HStack { ProgressView(); Text("Updating Filters") }
                        } else {
                            Text("Update Filters Now")
                        }
                    }
                    .disabled(updatingFilters)
                    Button("Reset to Bundled Filters") {
                        AdBlock.resetToBundled()
                        store.refreshAllWebViews()
                        filterStatus = String(localized: "Using bundled filter subset")
                    }
                    if let filterStatus {
                        Text(filterStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Content Blocking")
                } footer: {
                    Text("Ad blocking rules include domain, cosmetic and scriptlet rules, and update automatically when stale. Reload the page after changing these.")
                }

                Section {
                    TextField("API Base URL", text: Binding(
                        get: { settings.aiBaseURL },
                        set: { settings.aiBaseURL = $0 }))
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("API Key", text: $apiKey)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .onChange(of: apiKey) { _, value in
                            Keychain.set(value, for: "aiAPIKey")
                        }
                    TextField("Model", text: Binding(
                        get: { settings.aiModel },
                        set: { settings.aiModel = $0 }))
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                } header: {
                    Text("AI")
                } footer: {
                    Text("Any OpenAI-compatible endpoint. The API key is stored in the Keychain.")
                }

                Section {
                    Button("Export Bookmarks (Safari HTML)") {
                        exportingBookmarks = true
                    }
                    Button("Import Bookmarks") {
                        importingBookmarks = true
                    }
                    Button("Export Backup") {
                        do {
                            backupText = try DataTransfer.backupJSON(from: store)
                            exportingBackup = true
                        } catch {
                            dataStatus = error.localizedDescription
                        }
                    }
                    Button("Import Backup") {
                        importingBackup = true
                    }
                    if let dataStatus {
                        Text(dataStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Import / Export")
                } footer: {
                    Text("Bookmarks use the Safari/Chrome/Firefox HTML format (on Mac Safari: File > Export Bookmarks). Imports merge and skip duplicates by URL. A backup includes bookmarks, history, userscripts and settings — never the AI API key.")
                }

                Section {
                    Toggle("Segmented Downloads", isOn: Binding(
                        get: { settings.segmentedDownloadsEnabled },
                        set: { settings.segmentedDownloadsEnabled = $0 }))
                    Stepper(value: Binding(
                        get: { settings.downloadConnections },
                        set: { settings.downloadConnections = $0 }),
                        in: 1...16) {
                        HStack {
                            Text("Connections")
                            Spacer()
                            Text("\(settings.downloadConnections)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!settings.segmentedDownloadsEnabled)
                } header: {
                    Text("Downloads")
                } footer: {
                    Text("Files over 5 MB from servers that support ranges download in parallel segments in the background, with progress in a Live Activity. Other downloads use a single background connection.")
                }

                Section("Data") {
                    Button("Clear History", role: .destructive) {
                        store.clearHistory()
                        store.showToast(String(localized: "History cleared"))
                    }
                    Button("Clear Website Data", role: .destructive) {
                        clearWebsiteData()
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileExporter(isPresented: $exportingBookmarks,
                          document: TextFileDocument(
                            text: BookmarkHTML.export(store.bookmarks)),
                          contentType: .html,
                          defaultFilename: "Skylark Bookmarks") { result in
                reportExport(result)
            }
            .fileImporter(isPresented: $importingBookmarks,
                          allowedContentTypes: [.html, .plainText]) { result in
                reportImport(result) { url in
                    try DataTransfer.importBookmarks(from: url, into: store)
                }
            }
            .fileExporter(isPresented: $exportingBackup,
                          document: TextFileDocument(text: backupText),
                          contentType: .json,
                          defaultFilename: "Skylark Backup") { result in
                reportExport(result)
            }
            .fileImporter(isPresented: $importingBackup,
                          allowedContentTypes: [.json, .plainText]) { result in
                reportImport(result) { url in
                    try DataTransfer.importBackup(from: url, into: store)
                }
            }
        }
    }

    private func reportExport(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            dataStatus = String(localized: "Exported")
        case .failure(let error):
            // User cancelling the picker is not an error worth showing.
            if (error as NSError).code != NSUserCancelledError {
                dataStatus = error.localizedDescription
            }
        }
    }

    private func reportImport(_ result: Result<URL, Error>,
                              _ perform: (URL) throws -> ImportSummary) {
        switch result {
        case .success(let url):
            do {
                dataStatus = try perform(url).message
            } catch {
                dataStatus = error.localizedDescription
            }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                dataStatus = error.localizedDescription
            }
        }
    }

    private func updateFilters() {
        updatingFilters = true
        filterStatus = nil
        Task { @MainActor in
            defer { updatingFilters = false }
            do {
                let count = try await AdBlock.updateFilters(from: settings.filterUpdateURL)
                store.refreshAllWebViews()
                filterStatus = String(localized: "Filters updated") + ": \(count) " + String(localized: "rules")
            } catch {
                filterStatus = error.localizedDescription
            }
        }
    }

    private func clearWebsiteData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(
            ofTypes: types,
            modifiedSince: .distantPast
        ) {
            Task { @MainActor in
                store.showToast(String(localized: "Website data cleared"))
            }
        }
    }
}

