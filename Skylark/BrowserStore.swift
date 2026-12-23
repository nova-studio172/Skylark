import Foundation
import WebKit

@MainActor
final class BrowserStore: ObservableObject {
    @Published var tabs: [BrowserTab] = []
    @Published var selectedTabID: UUID?
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryEntry] = []
    @Published var downloads: [DownloadItem] = []
    @Published var userscripts: [Userscript] = []
    @Published var toast: String?

    let settings = Settings()
    private(set) var webViews: [UUID: WKWebView] = [:]
    private let defaults = UserDefaults.standard

    var selectedTab: BrowserTab? {
        tabs.first { $0.id == selectedTabID }
    }

    var selectedWebView: WKWebView? {
        guard let id = selectedTabID else { return nil }
        return webViews[id]
    }

    init() {
        loadPersisted()
        if tabs.isEmpty {
            addTab()
        }
        DownloadManager.shared.attach(store: self)
        if settings.adBlockEnabled {
            AdBlock.prewarm()
            Task { @MainActor in
                if await AdBlock.updateIfStale(from: settings.filterUpdateURL) {
                    refreshAllWebViews()
                }
            }
        }
    }

    // MARK: - Tabs

    func addTab(private isPrivate: Bool = false, url: URL? = nil) {
        var tab = BrowserTab()
        tab.isPrivate = isPrivate
        tabs.append(tab)
        selectedTabID = tab.id
        if let url {
            pendingLoads[tab.id] = url
        }
    }

    /// URLs queued before the tab's web view exists.
    var pendingLoads: [UUID: URL] = [:]

    /// Safari-style address-bar swipe: move selection to adjacent tab.
    func selectAdjacentTab(offset: Int) {
        guard let current = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        let next = current + offset
        guard tabs.indices.contains(next) else { return }
        selectedTabID = tabs[next].id
    }

    func closeTab(_ id: UUID) {
        webViews[id]?.stopLoading()
        webViews[id] = nil
        pendingLoads[id] = nil
        tabs.removeAll { $0.id == id }
        if selectedTabID == id {
            selectedTabID = tabs.last?.id
        }
        if tabs.isEmpty {
            addTab()
        }
    }

    func register(webView: WKWebView, for tabID: UUID) {
        webViews[tabID] = webView
        if let url = pendingLoads.removeValue(forKey: tabID) {
            webView.load(URLRequest(url: url))
        }
    }

    func updateTab(_ id: UUID, _ mutate: (inout BrowserTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tabs[index])
    }

    // MARK: - Navigation

    func load(input: String) {
        guard let tab = selectedTab else { return }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let url: URL
        if let direct = URL(string: trimmed), let scheme = direct.scheme,
           ["http", "https", "about", "data"].contains(scheme.lowercased()) {
            url = direct
        } else if trimmed.contains("."), !trimmed.contains(" "),
                  let direct = URL(string: "https://\(trimmed)") {
            url = direct
        } else {
            url = settings.searchEngine.searchURL(trimmed)
        }
        if let webView = webViews[tab.id] {
            webView.load(URLRequest(url: url))
        } else {
            // Web view not created yet (start page): queue and flip the tab
            // out of the start-page state so the web view gets built.
            pendingLoads[tab.id] = url
            updateTab(tab.id) { $0.urlString = url.absoluteString }
        }
    }

    func openInNewTab(_ urlString: String, private isPrivate: Bool = false) {
        guard let url = URL(string: urlString) else { return }
        addTab(private: isPrivate, url: url)
    }

    // MARK: - History / bookmarks

    func recordHistory(title: String, urlString: String, isPrivate: Bool) {
        guard !isPrivate, urlString.hasPrefix("http") else { return }
        if history.first?.urlString == urlString {
            history[0].title = title
            history[0].date = Date()
        } else {
            history.insert(HistoryEntry(title: title, urlString: urlString, date: Date()), at: 0)
            if history.count > 500 { history = Array(history.prefix(500)) }
        }
        persist()
    }

    func toggleBookmarkForSelected() {
        guard let tab = selectedTab, !tab.urlString.isEmpty else { return }
        if let existing = bookmarks.first(where: { $0.urlString == tab.urlString }) {
            bookmarks.removeAll { $0.id == existing.id }
            toast = String(localized: "Bookmark removed")
        } else {
            bookmarks.insert(Bookmark(title: tab.title.isEmpty ? tab.urlString : tab.title,
                                      urlString: tab.urlString), at: 0)
            toast = String(localized: "Bookmark added")
        }
        persist()
    }

    func isBookmarked(_ urlString: String) -> Bool {
        bookmarks.contains { $0.urlString == urlString }
    }

    // MARK: - Downloads

    func addDownload(_ item: DownloadItem) {
        downloads.insert(item, at: 0)
        persist()
    }

    func updateDownload(_ id: UUID, persist shouldPersist: Bool = true,
                        _ mutate: (inout DownloadItem) -> Void) {
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        mutate(&downloads[index])
        if shouldPersist { persist() }
    }

    func removeDownload(_ item: DownloadItem) {
        DownloadManager.shared.forget(item.id)
        try? FileManager.default.removeItem(atPath: item.filePath)
        downloads.removeAll { $0.id == item.id }
        persist()
    }

    // MARK: - Userscripts

    func saveUserscript(_ script: Userscript) {
        if let index = userscripts.firstIndex(where: { $0.id == script.id }) {
            userscripts[index] = script
        } else {
            userscripts.append(script)
        }
        persist()
        refreshAllWebViews()
    }

    func deleteUserscript(_ script: Userscript) {
        userscripts.removeAll { $0.id == script.id }
        persist()
        refreshAllWebViews()
    }

    /// Rebuild injected scripts / UA / content rules on every live web view.
    func refreshAllWebViews() {
        for (id, webView) in webViews {
            guard let tab = tabs.first(where: { $0.id == id }) else { continue }
            WebViewConfigurator.apply(to: webView, tab: tab, store: self)
        }
    }

    func showToast(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if toast == message { toast = nil }
        }
    }

    // MARK: - Persistence

    private func loadPersisted() {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: "bookmarks"),
           let value = try? decoder.decode([Bookmark].self, from: data) { bookmarks = value }
        if let data = defaults.data(forKey: "history"),
           let value = try? decoder.decode([HistoryEntry].self, from: data) { history = value }
        if let data = defaults.data(forKey: "downloads"),
           let value = try? decoder.decode([DownloadItem].self, from: data) { downloads = value }
        if let data = defaults.data(forKey: "userscripts"),
           let value = try? decoder.decode([Userscript].self, from: data) { userscripts = value }
    }

    func persist() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(bookmarks) { defaults.set(data, forKey: "bookmarks") }
        if let data = try? encoder.encode(history) { defaults.set(data, forKey: "history") }
        if let data = try? encoder.encode(downloads) { defaults.set(data, forKey: "downloads") }
        if let data = try? encoder.encode(userscripts) { defaults.set(data, forKey: "userscripts") }
    }

    func clearHistory() {
        history = []
        persist()
    }
}
