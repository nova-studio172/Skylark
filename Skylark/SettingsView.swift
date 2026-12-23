import SwiftUI
import UniformTypeIdentifiers
import WebKit

// Settings root, modeled on iOS Settings > Safari: AI providers,
// Search, General, Privacy & Security, History & Website Data.
// Sub-pages live below in this file. English source strings;
// zh-Hans localization is added separately.

struct SettingsView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings
    @ObservedObject private var providerStore = AIProviderStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var dataStatus: String?
    @State private var importingData = false
    @State private var showExportSheet = false
    @State private var exportData: Data?
    @State private var exportFilename = ""
    @State private var exportingFile = false
    @State private var showExportSuccess = false
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupText = ""
    @State private var confirmClearHistory = false
    @State private var confirmClearWebsiteData = false

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        AIProvidersView()
                    } label: {
                        HStack {
                            Label("AI Providers", systemImage: "sparkles")
                            Spacer()
                            Text(providerStore.activeProvider?.name
                                 ?? String(localized: "None"))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } header: {
                    Text("AI Model Services")
                } footer: {
                    Text("The first enabled provider with an enabled API key answers AI requests.")
                }

                Section("Search") {
                    NavigationLink {
                        SearchSettingsView(store: store)
                    } label: {
                        HStack {
                            Label("Search Engine", systemImage: "magnifyingglass")
                            Spacer()
                            Text(settings.searchEngine.label)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("General") {
                    NavigationLink {
                        AutofillView(store: store)
                    } label: {
                        Label("AutoFill", systemImage: "person.text.rectangle")
                    }
                    Toggle(isOn: $settings.quickDialOnStart) {
                        Label("Show Quick Dial on Start Page",
                              systemImage: "square.grid.2x2")
                    }
                    NavigationLink {
                        DownloadsSettingsView(store: store)
                    } label: {
                        Label("Downloads", systemImage: "arrow.down.circle")
                    }
                    Picker(selection: $settings.closeTabsAfter) {
                        Text("Manually").tag("manual")
                        Text("After One Day").tag("day")
                        Text("After One Week").tag("week")
                        Text("After One Month").tag("month")
                    } label: {
                        Label("Close Tabs", systemImage: "square.on.square")
                    }
                    .onChange(of: settings.closeTabsAfter) { _, _ in
                        store.closeStaleTabs()
                    }
                    Picker(selection: $settings.uaPreset) {
                        ForEach(UAPreset.allCases) { preset in
                            Text(LocalizedStringKey(preset.label)).tag(preset)
                        }
                    } label: {
                        Label("User Agent", systemImage: "safari")
                    }
                    .onChange(of: settings.uaPreset) { _, _ in
                        store.refreshAllWebViews()
                    }
                    if settings.uaPreset == .custom {
                        TextField("Custom User Agent", text: $settings.customUA,
                                  axis: .vertical)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                            .onSubmit { store.refreshAllWebViews() }
                    }
                }

                Section("Privacy & Security") {
                    NavigationLink {
                        WebsiteSettingsView(store: store)
                    } label: {
                        Label("Website Settings", systemImage: "globe")
                    }
                    Toggle(isOn: $settings.blockPopups) {
                        Label("Block Pop-ups", systemImage: "rectangle.on.rectangle.slash")
                    }
                    .onChange(of: settings.blockPopups) { _, _ in
                        store.refreshAllWebViews()
                    }
                    NavigationLink {
                        ContentBlockingView(store: store)
                    } label: {
                        HStack {
                            Label("Content Blocking", systemImage: "shield")
                            Spacer()
                            Text(settings.adBlockEnabled
                                 ? String(localized: "On")
                                 : String(localized: "Off"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $settings.preventCrossSiteTracking) {
                        Label("Prevent Cross-Site Tracking", systemImage: "eye.slash")
                    }
                    .onChange(of: settings.preventCrossSiteTracking) { _, _ in
                        store.refreshAllWebViews()
                    }
                    Toggle(isOn: $settings.faceIDForPrivate) {
                        Label("Require Face ID for Private Browsing",
                              systemImage: "faceid")
                    }
                    NavigationLink {
                        SecureDNSView(store: store)
                    } label: {
                        HStack {
                            Label("Use Secure DNS", systemImage: "lock.shield")
                            Spacer()
                            Text(settings.secureDNSMode == "custom"
                                 ? String(localized: "Custom")
                                 : String(localized: "System"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $settings.disableWebRTC) {
                        Label("Disable WebRTC", systemImage: "video.slash")
                    }
                    .onChange(of: settings.disableWebRTC) { _, _ in
                        store.refreshAllWebViews()
                    }
                    Toggle(isOn: $settings.blockAppRedirects) {
                        Label("Block App Redirects", systemImage: "arrow.up.forward.app")
                    }
                    .onChange(of: settings.blockAppRedirects) { _, _ in
                        store.refreshAllWebViews()
                    }
                    Toggle(isOn: $settings.doNotTrack) {
                        Label("Do Not Track", systemImage: "hand.raised.slash")
                    }
                    .onChange(of: settings.doNotTrack) { _, _ in
                        store.refreshAllWebViews()
                    }
                }

                Section {
                    Button {
                        importingData = true
                    } label: {
                        Label("Import Browsing Data", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        showExportSheet = true
                    } label: {
                        Label("Export Browsing Data", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        confirmClearHistory = true
                    } label: {
                        Label("Clear History", systemImage: "clock.arrow.circlepath")
                    }
                    Button(role: .destructive) {
                        confirmClearWebsiteData = true
                    } label: {
                        Label("Clear Website Data", systemImage: "trash")
                    }
                    if let dataStatus {
                        Text(dataStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("History & Website Data")
                } footer: {
                    Text("Import and export use Safari's browsing-data format (ZIP with bookmarks, history, passwords and payment cards). Exporting passwords or cards requires Face ID.")
                }

                Section {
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
                } header: {
                    Text("Skylark Backup")
                } footer: {
                    Text("A backup includes bookmarks, history, userscripts and settings — never passwords, cards or AI API keys.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showExportSheet) {
                ExportDataSheet(store: store) { kinds in
                    showExportSheet = false
                    startExport(kinds: kinds)
                }
            }
            .sheet(isPresented: $showExportSuccess) {
                ExportSuccessSheet(filename: exportFilename)
            }
            .fileImporter(isPresented: $importingData,
                          allowedContentTypes: [.zip, .html, .commaSeparatedText,
                                                .json, .plainText]) { result in
                handleImport(result)
            }
            .fileExporter(isPresented: $exportingFile,
                          document: DataFileDocument(data: exportData ?? Data()),
                          contentType: .zip,
                          defaultFilename: (exportFilename as NSString)
                              .deletingPathExtension) { result in
                switch result {
                case .success:
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showExportSuccess = true
                    }
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        dataStatus = error.localizedDescription
                    }
                }
            }
            .fileExporter(isPresented: $exportingBackup,
                          document: TextFileDocument(text: backupText),
                          contentType: .json,
                          defaultFilename: "Skylark Backup") { result in
                if case .failure(let error) = result,
                   (error as NSError).code != NSUserCancelledError {
                    dataStatus = error.localizedDescription
                }
            }
            .fileImporter(isPresented: $importingBackup,
                          allowedContentTypes: [.json, .plainText]) { result in
                switch result {
                case .success(let url):
                    do {
                        dataStatus = try DataTransfer.importBackup(from: url,
                                                                   into: store).message
                    } catch {
                        dataStatus = error.localizedDescription
                    }
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        dataStatus = error.localizedDescription
                    }
                }
            }
            .confirmationDialog("Clear History?",
                                isPresented: $confirmClearHistory,
                                titleVisibility: .visible) {
                Button("Clear History", role: .destructive) {
                    store.clearHistory()
                    store.showToast(String(localized: "History cleared"))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("History and recent searches will be removed. Bookmarks are kept.")
            }
            .confirmationDialog("Clear Website Data?",
                                isPresented: $confirmClearWebsiteData,
                                titleVisibility: .visible) {
                Button("Clear Website Data", role: .destructive) {
                    clearWebsiteData()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Cookies, caches and local storage for all websites will be removed. You will be signed out of websites.")
            }
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let summary = try SafariTransfer.importData(
                    data, filename: url.lastPathComponent, into: store)
                dataStatus = summary.message
                store.showToast(summary.message)
            } catch {
                dataStatus = error.localizedDescription
            }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                dataStatus = error.localizedDescription
            }
        }
    }

    private func startExport(kinds: Set<SafariExportKind>) {
        guard !kinds.isEmpty else { return }
        Task { @MainActor in
            // Face ID after selecting what to export, like Safari.
            guard await BiometricAuth.authenticate(
                reason: String(localized: "Export browsing data"))
            else { return }
            do {
                let export = try SafariTransfer.makeExport(store: store, kinds: kinds)
                exportFilename = export.filename
                exportData = export.data
                // Let the export sheet finish dismissing first.
                try? await Task.sleep(nanoseconds: 400_000_000)
                exportingFile = true
            } catch {
                dataStatus = error.localizedDescription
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

/// ZIP document for the browsing-data fileExporter.
struct DataFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.zip, .data] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Export sheet (Safari-style)

struct ExportDataSheet: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var vault = Vault.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<SafariExportKind> = [.bookmarks, .history, .browserSettings]
    let onSave: (Set<SafariExportKind>) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Export Browsing Data")
                        .font(.title3.bold())
                    Text("The exported file contains the data you select below. Anyone with the file can read it, including passwords and payment cards, so keep it somewhere safe.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)

                List {
                    exportRow(.bookmarks, icon: "bookmark",
                              count: store.bookmarks.count)
                    exportRow(.history, icon: "clock",
                              count: store.history.count)
                    exportRow(.cards, icon: "creditcard",
                              count: vault.cards.count)
                    exportRow(.passwords, icon: "key",
                              count: vault.passwords.count)
                    exportRow(.browserSettings, icon: "gearshape",
                              count: nil)
                }
                .listStyle(.insetGrouped)

                Button {
                    onSave(selected)
                } label: {
                    Text("Save to Downloads")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(selected.isEmpty)
                .padding()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func exportRow(_ kind: SafariExportKind, icon: String,
                           count: Int?) -> some View {
        Button {
            if selected.contains(kind) {
                selected.remove(kind)
            } else {
                selected.insert(kind)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected.contains(kind)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(kind)
                                     ? Color.accentColor : .secondary)
                    .font(.title3)
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(LocalizedStringKey(kindLabel(kind)))
                Spacer()
                if let count {
                    Text("\(count)")
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func kindLabel(_ kind: SafariExportKind) -> String {
        switch kind {
        case .bookmarks: return "Bookmarks"
        case .history: return "History"
        case .cards: return "Payment Cards"
        case .passwords: return "Passwords"
        case .browserSettings: return "Browser Settings"
        }
    }
}

struct ExportSuccessSheet: View {
    let filename: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text("Export Successful")
                .font(.title2.bold())
            Text(filename)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                dismiss()
            } label: {
                Text("Done").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
        .presentationDetents([.height(380)])
    }
}

// MARK: - AI providers list

struct AIProvidersView: View {
    @ObservedObject private var providerStore = AIProviderStore.shared
    @State private var searchText = ""
    @State private var editingProvider: AIProvider?

    private var filtered: [AIProvider] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return providerStore.providers }
        return providerStore.providers.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.baseURL.localizedCaseInsensitiveContains(query)
                || $0.model.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            let enabled = filtered.filter(\.enabled)
            let disabled = filtered.filter { !$0.enabled }
            if !enabled.isEmpty {
                Section("Enabled") {
                    ForEach(enabled) { providerRow($0) }
                        .onDelete { deleteProviders(enabled, at: $0) }
                }
            }
            if !disabled.isEmpty {
                Section("Disabled") {
                    ForEach(disabled) { providerRow($0) }
                        .onDelete { deleteProviders(disabled, at: $0) }
                }
            }
            Section {
                Button {
                    editingProvider = providerStore.addProvider()
                } label: {
                    Label("Add AI Provider", systemImage: "plus.circle")
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Search Providers")
        .navigationTitle("AI Providers")
        .navigationDestination(item: $editingProvider) { provider in
            ProviderEditView(providerID: provider.id)
        }
    }

    private func providerRow(_ provider: AIProvider) -> some View {
        Button {
            editingProvider = provider
        } label: {
            HStack(spacing: 12) {
                providerAvatar(provider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.name.isEmpty
                         ? String(localized: "Untitled Provider")
                         : provider.name)
                        .foregroundStyle(.primary)
                    Text("\(provider.model) · \(provider.enabledKeyCount)/\(provider.keys.count) "
                         + String(localized: "keys enabled"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func deleteProviders(_ list: [AIProvider], at offsets: IndexSet) {
        for index in offsets {
            providerStore.delete(list[index])
        }
    }
}

/// Circular initials avatar shared by the list and editor.
func providerAvatar(_ provider: AIProvider, size: CGFloat = 40) -> some View {
    Text(provider.initials)
        .font(.system(size: size * 0.38, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(Color.accentColor, in: Circle())
}

// MARK: - AI provider editor

struct ProviderEditView: View {
    let providerID: UUID
    @ObservedObject private var providerStore = AIProviderStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURL: String
    @State private var model: String
    @State private var enabled: Bool
    @State private var keys: [AIKey]
    @State private var keyValues: [UUID: String]
    @State private var fetchedModels: [String] = []
    @State private var fetchingModels = false
    @State private var testing = false
    @State private var testResult: String?
    @State private var testSucceeded = false
    @State private var confirmDelete = false
    @State private var copiedRequestURL = false

    init(providerID: UUID) {
        self.providerID = providerID
        let provider = AIProviderStore.shared.provider(id: providerID)
            ?? AIProvider(id: providerID)
        _name = State(initialValue: provider.name)
        _baseURL = State(initialValue: provider.baseURL)
        _model = State(initialValue: provider.model)
        _enabled = State(initialValue: provider.enabled)
        _keys = State(initialValue: provider.keys)
        var values: [UUID: String] = [:]
        for key in provider.keys {
            values[key.id] = AIProviderStore.shared.keyValue(for: key)
        }
        _keyValues = State(initialValue: values)
    }

    private var current: AIProvider {
        AIProvider(id: providerID, name: name, baseURL: baseURL,
                   model: model, enabled: enabled, keys: keys)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    providerAvatar(current, size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name.isEmpty
                             ? String(localized: "Untitled Provider") : name)
                            .font(.headline)
                        Text(baseURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                Toggle("Enabled", isOn: $enabled)
            }

            Section("Provider") {
                TextField("Provider Name", text: $name)
                    .autocorrectionDisabled()
                TextField("Base URL", text: $baseURL)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                LabeledContent("Protocol", value: "OpenAI Chat")
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Request URL")
                        Text(current.requestURLString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button {
                        UIPasteboard.general.string = current.requestURLString
                        copiedRequestURL = true
                    } label: {
                        Image(systemName: copiedRequestURL
                              ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Copy Request URL"))
                }
            }

            Section {
                ForEach($keys) { $key in
                    VStack(spacing: 8) {
                        HStack {
                            TextField("Key Name", text: $key.name)
                                .autocorrectionDisabled()
                            Toggle("", isOn: $key.enabled)
                                .labelsHidden()
                            Button(role: .destructive) {
                                deleteKey(key)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        SecureField("API Key", text: keyValueBinding(key))
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)
                }
                Button {
                    let key = AIKey(name: "Key \(keys.count + 1)", enabled: true)
                    keys.append(key)
                    keyValues[key.id] = ""
                    save()
                } label: {
                    Label("Add API Key", systemImage: "plus.circle")
                }
            } header: {
                Text("API Keys")
            } footer: {
                Text("Enabled \(keys.filter(\.enabled).count) of \(keys.count). Key values are stored in the Keychain, never in backups.")
            }

            Section {
                HStack {
                    TextField("Model", text: $model)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    if !fetchedModels.isEmpty {
                        Menu {
                            ForEach(fetchedModels, id: \.self) { fetched in
                                Button(fetched) { model = fetched }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                    }
                }
                Button {
                    fetchModels()
                } label: {
                    if fetchingModels {
                        HStack { ProgressView(); Text("Fetching Models") }
                    } else {
                        Text("Fetch Models")
                    }
                }
                .disabled(fetchingModels)
                Button {
                    testConnection()
                } label: {
                    if testing {
                        HStack { ProgressView(); Text("Testing") }
                    } else {
                        Text("Test Connection")
                    }
                }
                .disabled(testing)
                if let testResult {
                    Label(testResult,
                          systemImage: testSucceeded
                              ? "checkmark.circle.fill"
                              : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(testSucceeded ? .green : .red)
                }
            } header: {
                Text("Model Check")
            } footer: {
                Text("Fetch Models reads the provider's /models list; Test Connection sends a one-word chat request with the first enabled key.")
            }

            Section {
                Button("Delete Provider", role: .destructive) {
                    confirmDelete = true
                }
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(name.isEmpty
                         ? String(localized: "AI Provider") : name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: name) { _, _ in save() }
        .onChange(of: baseURL) { _, _ in save() }
        .onChange(of: model) { _, _ in save() }
        .onChange(of: enabled) { _, _ in save() }
        .onChange(of: keys) { _, _ in save() }
        .confirmationDialog("Delete this provider?",
                            isPresented: $confirmDelete,
                            titleVisibility: .visible) {
            Button("Delete Provider", role: .destructive) {
                providerStore.delete(current)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its API keys will be removed from the Keychain.")
        }
    }

    private func keyValueBinding(_ key: AIKey) -> Binding<String> {
        Binding(
            get: { keyValues[key.id] ?? "" },
            set: { value in
                keyValues[key.id] = value
                providerStore.setKeyValue(value, for: key)
            })
    }

    private func deleteKey(_ key: AIKey) {
        providerStore.setKeyValue("", for: key)
        keyValues[key.id] = nil
        keys.removeAll { $0.id == key.id }
        save()
    }

    private func save() {
        // Don't resurrect a provider that was just deleted.
        guard providerStore.provider(id: providerID) != nil else { return }
        providerStore.update(current)
    }

    private func fetchModels() {
        fetchingModels = true
        testResult = nil
        let provider = current
        Task { @MainActor in
            let models = await AIService.fetchModels(provider: provider)
            fetchingModels = false
            if models.isEmpty {
                testSucceeded = false
                testResult = String(localized: "No models returned. Check the base URL and API key, or type the model name.")
            } else {
                fetchedModels = models
                testSucceeded = true
                testResult = String(localized: "Models fetched") + ": \(models.count)"
            }
        }
    }

    private func testConnection() {
        guard let key = keys.first(where: {
            $0.enabled && !(keyValues[$0.id] ?? "").isEmpty
        }) else {
            testSucceeded = false
            testResult = String(localized: "Add an enabled API key first.")
            return
        }
        testing = true
        testResult = nil
        let provider = current
        let keyValue = keyValues[key.id] ?? ""
        let modelName = model
        Task { @MainActor in
            defer { testing = false }
            do {
                let reply = try await AIService.test(provider: provider,
                                                     key: keyValue,
                                                     model: modelName)
                testSucceeded = true
                testResult = String(localized: "Connection OK")
                    + ": " + String(reply.prefix(80))
            } catch {
                testSucceeded = false
                testResult = error.localizedDescription
            }
        }
    }
}

// MARK: - Search settings

struct SearchSettingsView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                Picker("Search Engine", selection: $settings.searchEngine) {
                    ForEach(SearchEngine.allCases) { engine in
                        Text(engine.label).tag(engine)
                    }
                }
                Toggle("Use Same Engine for Private Browsing",
                       isOn: $settings.privateUsesSameEngine)
                if !settings.privateUsesSameEngine {
                    Picker("Private Search Engine",
                           selection: $settings.privateSearchEngine) {
                        ForEach(SearchEngine.allCases) { engine in
                            Text(engine.label).tag(engine)
                        }
                    }
                }
            }
            Section {
                Toggle("Search Suggestions",
                       isOn: $settings.searchSuggestionsEnabled)
                Toggle("Show Recent Searches",
                       isOn: $settings.showRecentSearches)
                Toggle("Preload Top Result",
                       isOn: $settings.preloadTopResult)
                if !store.recentSearches.isEmpty {
                    Button("Clear Recent Searches", role: .destructive) {
                        store.clearRecentSearches()
                    }
                }
            } footer: {
                Text("Suggestions are fetched from the search engine as you type. Preloading warms the top suggested result so opening it is faster; it never runs in private tabs.")
            }
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - AutoFill (cards / addresses / passwords)

struct AutofillView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings
    @ObservedObject private var vault = Vault.shared
    @State private var editingCard: PaymentCard?
    @State private var editingAddress: PostalAddress?
    @State private var revealedCardIDs: Set<UUID> = []

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Credit Cards", isOn: $settings.autofillCards)
                if settings.autofillCards {
                    ForEach(vault.cards) { card in
                        HStack(spacing: 12) {
                            Image(systemName: "creditcard")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(card.name.isEmpty
                                     ? String(localized: "Card") : card.name)
                                Text(revealedCardIDs.contains(card.id)
                                     ? groupedNumber(card.digits)
                                     : "•••• \(card.last4)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                toggleReveal(card)
                            } label: {
                                Image(systemName: revealedCardIDs.contains(card.id)
                                      ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("Show Card Number"))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { editCard(card) }
                    }
                    .onDelete { vault.deleteCards(at: $0) }
                    Button {
                        editingCard = PaymentCard()
                    } label: {
                        Label("Add Card", systemImage: "plus.circle")
                    }
                }
            } header: {
                Text("Credit Cards")
            } footer: {
                Text("Cards are stored in the Keychain. Showing or editing a card number requires Face ID.")
            }

            Section {
                Toggle("Addresses", isOn: $settings.autofillAddresses)
                if settings.autofillAddresses {
                    ForEach(vault.addresses) { address in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(address.name.isEmpty
                                 ? String(localized: "Address") : address.name)
                            Text([address.street, address.city, address.country]
                                .filter { !$0.isEmpty }
                                .joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { editingAddress = address }
                    }
                    .onDelete { vault.deleteAddresses(at: $0) }
                    Button {
                        editingAddress = PostalAddress()
                    } label: {
                        Label("Add Address", systemImage: "plus.circle")
                    }
                }
            } header: {
                Text("Addresses")
            }

            Section {
                Toggle("Save Passwords", isOn: $settings.savePasswords)
                NavigationLink {
                    SavedPasswordsView()
                } label: {
                    HStack {
                        Text("Saved Passwords")
                        Spacer()
                        Text("\(vault.passwords.count)")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Passwords")
            } footer: {
                Text("When you sign in, Skylark offers to save the password in the Keychain and fills it on later visits.")
            }
        }
        .navigationTitle("AutoFill")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingCard) { card in
            CardEditorView(card: card)
        }
        .sheet(item: $editingAddress) { address in
            AddressEditorView(address: address)
        }
    }

    private func groupedNumber(_ digits: String) -> String {
        stride(from: 0, to: digits.count, by: 4).map { offset in
            let start = digits.index(digits.startIndex, offsetBy: offset)
            let end = digits.index(start, offsetBy: min(4, digits.count - offset))
            return String(digits[start..<end])
        }.joined(separator: " ")
    }

    private func toggleReveal(_ card: PaymentCard) {
        if revealedCardIDs.contains(card.id) {
            revealedCardIDs.remove(card.id)
            return
        }
        Task { @MainActor in
            if await BiometricAuth.authenticate(
                reason: String(localized: "Show card number")) {
                revealedCardIDs.insert(card.id)
            }
        }
    }

    private func editCard(_ card: PaymentCard) {
        Task { @MainActor in
            if await BiometricAuth.authenticate(
                reason: String(localized: "Edit card")) {
                editingCard = card
            }
        }
    }
}

struct CardEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var card: PaymentCard
    @State private var expiryMonthText: String
    @State private var expiryYearText: String

    init(card: PaymentCard) {
        _card = State(initialValue: card)
        _expiryMonthText = State(initialValue: card.expiryMonth > 0
                                 ? String(card.expiryMonth) : "")
        _expiryYearText = State(initialValue: card.expiryYear > 0
                                ? String(card.expiryYear) : "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Card") {
                    TextField("Name on Card", text: $card.name)
                        .autocapitalization(.words)
                    TextField("Card Number", text: $card.number)
                        .keyboardType(.numberPad)
                        .autocorrectionDisabled()
                    HStack {
                        TextField("Expiry Month (MM)", text: $expiryMonthText)
                            .keyboardType(.numberPad)
                        TextField("Expiry Year (YYYY)", text: $expiryYearText)
                            .keyboardType(.numberPad)
                    }
                    SecureField("Security Code (CVC)", text: $card.cvc)
                        .keyboardType(.numberPad)
                }
            }
            .navigationTitle(card.number.isEmpty
                             ? String(localized: "Add Card")
                             : String(localized: "Edit Card"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        card.expiryMonth = min(12, max(0, Int(expiryMonthText) ?? 0))
                        var year = Int(expiryYearText) ?? 0
                        if year > 0, year < 100 { year += 2000 }
                        card.expiryYear = year
                        Vault.shared.addCard(card)
                        dismiss()
                    }
                    .disabled(card.digits.count < 12)
                }
            }
        }
    }
}

struct AddressEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var address: PostalAddress

    private static let countries = [
        "China", "United States", "United Kingdom", "Japan", "South Korea",
        "Germany", "France", "Spain", "Italy", "Netherlands", "Russia",
        "Canada", "Australia", "India", "Brazil", "Singapore", "Hong Kong",
        "Taiwan", "Malaysia", "Thailand", "Vietnam", "Indonesia",
        "Philippines", "New Zealand", "Switzerland", "Sweden", "Norway",
        "Denmark", "Finland", "Poland", "Turkey", "United Arab Emirates",
        "Saudi Arabia", "Mexico", "Argentina", "Chile", "South Africa",
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Country/Region", selection: $address.country) {
                        Text("Select").tag("")
                        ForEach(countryOptions, id: \.self) { country in
                            Text(LocalizedStringKey(country)).tag(country)
                        }
                    }
                    TextField("Name", text: $address.name)
                        .autocapitalization(.words)
                    TextField("Organization", text: $address.organization)
                        .autocapitalization(.words)
                    TextField("Street", text: $address.street)
                        .autocapitalization(.words)
                    TextField("City", text: $address.city)
                        .autocapitalization(.words)
                    HStack {
                        TextField("State", text: $address.state)
                            .autocapitalization(.words)
                        TextField("ZIP / Postal Code", text: $address.zip)
                            .autocapitalization(.allCharacters)
                            .autocorrectionDisabled()
                    }
                    TextField("Phone", text: $address.phone)
                        .keyboardType(.phonePad)
                    TextField("Email", text: $address.email)
                        .keyboardType(.emailAddress)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle(address.name.isEmpty && address.street.isEmpty
                             ? String(localized: "Add Address")
                             : String(localized: "Edit Address"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Vault.shared.addAddress(address)
                        dismiss()
                    }
                    .disabled(address.name.isEmpty && address.street.isEmpty)
                }
            }
        }
    }

    private var countryOptions: [String] {
        if address.country.isEmpty
            || Self.countries.contains(address.country) {
            return Self.countries
        }
        return [address.country] + Self.countries
    }
}

struct SavedPasswordsView: View {
    @ObservedObject private var vault = Vault.shared
    @State private var revealedIDs: Set<UUID> = []

    var body: some View {
        List {
            ForEach(vault.passwords) { password in
                HStack(spacing: 12) {
                    Image(systemName: "key")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(password.title.isEmpty
                             ? (password.host ?? password.url)
                             : password.title)
                            .lineLimit(1)
                        Text(revealedIDs.contains(password.id)
                             ? password.password
                             : password.username)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        toggleReveal(password)
                    } label: {
                        Image(systemName: revealedIDs.contains(password.id)
                              ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Show Password"))
                }
            }
            .onDelete { vault.deletePasswords(at: $0) }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if vault.passwords.isEmpty {
                ContentUnavailableView("No Saved Passwords", systemImage: "key")
            }
        }
        .navigationTitle("Saved Passwords")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggleReveal(_ password: SavedPassword) {
        if revealedIDs.contains(password.id) {
            revealedIDs.remove(password.id)
            return
        }
        Task { @MainActor in
            if await BiometricAuth.authenticate(
                reason: String(localized: "Show password")) {
                revealedIDs.insert(password.id)
            }
        }
    }
}

// MARK: - Downloads settings

struct DownloadsSettingsView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Segmented Downloads",
                       isOn: $settings.segmentedDownloadsEnabled)
                Stepper(value: $settings.downloadConnections, in: 1...16) {
                    HStack {
                        Text("Connections")
                        Spacer()
                        Text("\(settings.downloadConnections)")
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!settings.segmentedDownloadsEnabled)
            } footer: {
                Text("Files over 5 MB from servers that support ranges download in parallel segments in the background, with progress in a Live Activity. Other downloads use a single background connection.")
            }

            Section {
                Picker("Download Location", selection: $settings.downloadLocation) {
                    Text("iCloud Drive").tag("icloud")
                    Text("On My iPhone").tag("downloads")
                    Text("Private Folder").tag("private")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Location")
            } footer: {
                Text("iCloud Drive uses Skylark's iCloud container when available and falls back to the private folder otherwise. On My iPhone saves to Skylark's Documents folder, visible in Files when file sharing is enabled for the app.")
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Website settings

/// Settings > Website Settings, following the reference list:
/// Content (always request desktop site), then Permissions with a
/// global default per kind, then Exception Websites.
struct WebsiteSettingsView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section("Content") {
                Toggle(isOn: $settings.alwaysRequestDesktop) {
                    Label("Always Request Desktop Website",
                          systemImage: "desktopcomputer")
                }
                .onChange(of: settings.alwaysRequestDesktop) { _, _ in
                    store.refreshAllWebViews()
                }
            }

            Section("Permissions") {
                ForEach(SitePermissionKind.all) { kind in
                    PermissionDefaultRow(store: store, kind: kind)
                }
            }

            Section {
                NavigationLink {
                    ExceptionWebsitesView(store: store)
                } label: {
                    HStack {
                        Label("Exception Websites", systemImage: "globe")
                        Spacer()
                        Text("\(store.exceptionHosts.count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Website Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One permission kind with its global default. The subtitle is
/// the current default, like the reference list.
struct PermissionDefaultRow: View {
    @ObservedObject var store: BrowserStore
    let kind: SitePermissionKind

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: kind.icon)
                .frame(width: 26)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(kind.label))
                Text(LocalizedStringKey(subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: Binding(
                get: { store.defaultDecision(kind: kind.id) },
                set: { store.setDefaultDecision(kind: kind.id, decision: $0) }
            )) {
                Text("Ask Every Time").tag("ask")
                Text("Allow").tag("allow")
                Text("Block").tag("deny")
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    private var subtitle: String {
        switch store.defaultDecision(kind: kind.id) {
        case "allow":
            return kind.id == "autoplay"
                ? "Allow Audio and Video" : "Allow"
        case "deny": return "Block"
        default: return "Ask Every Time"
        }
    }
}

/// Sites with any exception (permission decision or desktop
/// override). Tap to edit, swipe to delete the whole exception.
struct ExceptionWebsitesView: View {
    @ObservedObject var store: BrowserStore
    @State private var confirmResetAll = false

    var body: some View {
        List {
            if store.exceptionHosts.isEmpty {
                ContentUnavailableView(
                    "No Exception Websites",
                    systemImage: "globe",
                    description: Text("When you change a permission or the desktop setting for a specific website, it will appear here."))
            }
            ForEach(store.exceptionHosts, id: \.self) { host in
                NavigationLink {
                    SiteSettingsDetailView(store: store, host: host)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host)
                        Text(exceptionSummary(host: host))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        store.removeExceptions(host: host)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            if !store.exceptionHosts.isEmpty {
                Section {
                    Button("Reset All Exceptions", role: .destructive) {
                        confirmResetAll = true
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Exception Websites")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Reset all website exceptions?",
                            isPresented: $confirmResetAll,
                            titleVisibility: .visible) {
            Button("Reset All", role: .destructive) {
                store.resetAllPermissions()
                store.refreshAllWebViews()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Websites will use the global defaults again.")
        }
    }

    private func exceptionSummary(host: String) -> String {
        let kinds = store.sitePermissions[host] ?? [:]
        let parts = kinds.keys.sorted().map { kind -> String in
            let name: String
            switch kind {
            case "desktop": name = String(localized: "Desktop Website")
            case "autoplay": name = String(localized: "Autoplay")
            case "camera": name = String(localized: "Camera")
            case "location": name = String(localized: "Location")
            case "microphone": name = String(localized: "Microphone")
            case "notifications": name = String(localized: "Notifications")
            case "persistentStorage":
                name = String(localized: "Persistent Storage")
            case "crossSiteCookies":
                name = String(localized: "Cross-Site Cookies")
            case "drm": name = String(localized: "DRM-Controlled Content")
            case "deviceServices":
                name = String(localized: "Device Apps and Services")
            case "localNetwork":
                name = String(localized: "Local Network Devices")
            default: name = kind
            }
            let value = kinds[kind] == "allow"
                ? String(localized: "Allow") : String(localized: "Block")
            return "\(name): \(value)"
        }
        return parts.joined(separator: " · ")
    }
}

/// Per-site settings: desktop override plus a decision per
/// permission kind. "Ask Every Time" removes the exception so
/// the global default applies. Used from Exception Websites and
/// from the browser menu for the current site.
struct SiteSettingsDetailView: View {
    @ObservedObject var store: BrowserStore
    let host: String

    var body: some View {
        Form {
            Section("Content") {
                Toggle(isOn: Binding(
                    get: {
                        store.effectiveDesktopMode(
                            host: host,
                            tabDesktop: store.selectedTab?.desktopMode ?? false)
                    },
                    set: { newValue in
                        store.setDesktopOverride(host: host, desktop: newValue)
                        store.refreshAllWebViews()
                    }
                )) {
                    Label("Request Desktop Website",
                          systemImage: "desktopcomputer")
                }
                if store.desktopOverride(host: host) != nil {
                    Button("Use Global Default") {
                        store.setDesktopOverride(host: host, desktop: nil)
                        store.refreshAllWebViews()
                    }
                }
            }

            Section("Permissions") {
                ForEach(SitePermissionKind.all) { kind in
                    HStack(spacing: 12) {
                        Image(systemName: kind.icon)
                            .frame(width: 26)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(kind.label))
                            Text(subtitle(for: kind))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: {
                                store.permissionDecision(host: host,
                                                         kind: kind.id)
                                    ?? "ask"
                            },
                            set: { newValue in
                                if newValue == "ask" {
                                    store.resetPermission(host: host,
                                                          kind: kind.id)
                                } else {
                                    store.recordPermission(
                                        host: host, kind: kind.id,
                                        decision: newValue)
                                }
                                store.refreshAllWebViews()
                            }
                        )) {
                            Text("Ask Every Time").tag("ask")
                            Text("Allow").tag("allow")
                            Text("Block").tag("deny")
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }
            }

            if store.sitePermissions[host] != nil {
                Section {
                    Button("Delete Exception", role: .destructive) {
                        store.removeExceptions(host: host)
                    }
                }
            }
        }
        .navigationTitle(host)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func subtitle(for kind: SitePermissionKind) -> String {
        if store.permissionDecision(host: host, kind: kind.id) != nil {
            return String(localized: "Exception for this website")
        }
        switch store.defaultDecision(kind: kind.id) {
        case "allow": return String(localized: "Default: Allow")
        case "deny": return String(localized: "Default: Block")
        default: return String(localized: "Default: Ask Every Time")
        }
    }
}

// MARK: - Content blocking

struct ContentBlockingView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings
    @State private var updatingFilters = false
    @State private var filterStatus: String?
    @State private var diagnosticsText: String?

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Content Blocking", isOn: $settings.adBlockEnabled)
                    .font(.headline)
            } footer: {
                Text("Blocks ads, trackers and malicious content while you browse. Reload the page after changing these settings.")
            }

            Section {
                VStack(spacing: 8) {
                    Image(systemName: "shield")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Based on AdGuard")
                        .font(.headline)
                    Text("Filter lists from AdGuard, updated automatically when stale.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section("Categories") {
                categoryToggle("Block Search Ads and Self-Promotion",
                               isOn: $settings.blockSearchAds)
                categoryToggle("Phishing and Malware Protection",
                               isOn: $settings.phishingProtection)
                categoryToggle("Ad Blocking",
                               isOn: $settings.adCategoryEnabled)
                categoryToggle("Privacy Filtering",
                               isOn: $settings.privacyCategoryEnabled)
                categoryToggle("Security Protection",
                               isOn: $settings.securityCategoryEnabled)
                categoryToggle("Cosmetic Filtering",
                               isOn: $settings.cosmeticFilteringEnabled)
            }
            .disabled(!settings.adBlockEnabled)

            Section {
                NavigationLink {
                    TrackingProtectionView(store: store)
                } label: {
                    Label("Tracking Protection", systemImage: "eye.slash")
                }
                NavigationLink {
                    LanguageFiltersView(store: store)
                } label: {
                    HStack {
                        Label("Language-Specific Filters",
                              systemImage: "character.bubble")
                        Spacer()
                        Text(settings.languageFilters.isEmpty
                             ? String(localized: "None")
                             : settings.languageFilters.joined(separator: ", "))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .disabled(!settings.adBlockEnabled)

            Section {
                if let diagnosticsText {
                    Text(diagnosticsText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button {
                    updateFilters()
                } label: {
                    if updatingFilters {
                        HStack { ProgressView(); Text("Updating Filters") }
                    } else {
                        Text("Update Filters Now")
                    }
                }
                .disabled(updatingFilters || !settings.adBlockEnabled)
                if let filterStatus {
                    Text(filterStatus).font(.footnote).foregroundStyle(.secondary)
                }
                TextField("Filter Update URL", text: $settings.filterUpdateURL)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote)
            } header: {
                Text("Filters")
            } footer: {
                Text("The update URL is an additional filter list fetched together with the built-in AdGuard categories.")
            }
        }
        .navigationTitle("Content Blocking")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshDiagnostics() }
        .onChange(of: settings.adBlockEnabled) { _, _ in refreshWebViews() }
    }

    private func categoryToggle(_ title: String,
                                isOn: Binding<Bool>) -> some View {
        Toggle(LocalizedStringKey(title), isOn: isOn)
            .onChange(of: isOn.wrappedValue) { _, _ in refreshWebViews() }
    }

    private func refreshWebViews() {
        store.refreshAllWebViews()
    }

    private func refreshDiagnostics() {
        let diagnostics = AdBlock.diagnostics()
        let updated = diagnostics.3.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium,
                                          timeStyle: .short)
        } ?? String(localized: "Bundled")
        diagnosticsText = String(localized: "Domain rules") + ": \(diagnostics.0)"
            + " · " + String(localized: "Cosmetic rules") + ": \(diagnostics.1)"
            + " · " + String(localized: "Scriptlet rules") + ": \(diagnostics.2)"
            + "\n" + String(localized: "Last updated") + ": " + updated
    }

    private func updateFilters() {
        updatingFilters = true
        filterStatus = nil
        Task { @MainActor in
            defer { updatingFilters = false }
            do {
                let count = try await AdBlock.updateFilters(settings: settings)
                store.refreshAllWebViews()
                refreshDiagnostics()
                filterStatus = String(localized: "Filters updated")
                    + ": \(count) " + String(localized: "rules")
            } catch {
                filterStatus = error.localizedDescription
            }
        }
    }
}

struct TrackingProtectionView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                trackingToggle("Block Trackers", isOn: $settings.blockTrackers)
                trackingToggle("Strip Tracking Parameters from URLs",
                               isOn: $settings.stripTrackingParams)
                trackingToggle("Block Fingerprinting",
                               isOn: $settings.blockFingerprinting)
                trackingToggle("Hide Search Queries",
                               isOn: $settings.hideSearchQueries)
                trackingToggle("Ask Websites Not to Track Me",
                               isOn: $settings.askNotToTrack)
            } footer: {
                Text("Tracking parameters such as utm_source are removed from links. Hiding search queries keeps your search terms out of the address other sites can see.")
            }
        }
        .navigationTitle("Tracking Protection")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func trackingToggle(_ title: String,
                                isOn: Binding<Bool>) -> some View {
        Toggle(LocalizedStringKey(title), isOn: isOn)
            .onChange(of: isOn.wrappedValue) { _, _ in
                store.refreshAllWebViews()
            }
    }
}

struct LanguageFiltersView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings

    private static let languages: [(code: String, label: String)] = [
        ("zh", "Chinese"),
        ("ja", "Japanese"),
        ("de", "German"),
        ("fr", "French"),
        ("es", "Spanish"),
        ("ru", "Russian"),
        ("ko", "Korean"),
    ]

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        List {
            Section {
                ForEach(Self.languages, id: \.code) { language in
                    Button {
                        toggle(language.code)
                    } label: {
                        HStack {
                            Text(LocalizedStringKey(language.label))
                                .foregroundStyle(.primary)
                            Spacer()
                            if settings.languageFilters.contains(language.code) {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .font(.body.bold())
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("AdGuard language-specific filter lists for sites in these languages, in addition to the general lists.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Language-Specific Filters")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ code: String) {
        if settings.languageFilters.contains(code) {
            settings.languageFilters.removeAll { $0 == code }
        } else {
            settings.languageFilters.append(code)
        }
        store.refreshAllWebViews()
    }
}

// MARK: - Secure DNS

struct SecureDNSView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject private var settings: Settings
    @State private var testing = false
    @State private var testResult: String?

    init(store: BrowserStore) {
        self.store = store
        _settings = ObservedObject(wrappedValue: store.settings)
    }

    var body: some View {
        Form {
            Section {
                Picker("Secure DNS", selection: $settings.secureDNSMode) {
                    Text("System Default").tag("system")
                    Text("Custom Provider").tag("custom")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            if settings.secureDNSMode == "custom" {
                Section {
                    TextField("DNS-over-HTTPS URL",
                              text: $settings.secureDNSProvider)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        testProvider()
                    } label: {
                        if testing {
                            HStack { ProgressView(); Text("Testing") }
                        } else {
                            Text("Test Provider")
                        }
                    }
                    .disabled(testing)
                    if let testResult {
                        Text(testResult)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Provider")
                } footer: {
                    Text("For example https://dns.adguard-dns.com/dns-query or https://cloudflare-dns.com/dns-query.")
                }
            }

            Section {
                Text("Skylark resolves names through the configured provider ahead of navigation and search suggestions to warm caches and check reachability. Pages themselves still use the system resolver, which iOS does not let apps replace.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Secure DNS")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func testProvider() {
        testing = true
        testResult = nil
        Task { @MainActor in
            let addresses = await store.resolveViaDoH(host: "example.com")
            testing = false
            testResult = addresses.isEmpty
                ? String(localized: "No answer from this provider. Check the URL.")
                : String(localized: "Provider answered")
                    + ": example.com → " + addresses.joined(separator: ", ")
        }
    }
}
