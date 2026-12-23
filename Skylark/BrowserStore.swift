import Foundation
import UIKit
import WebKit

/// A site-permission prompt waiting for the user's answer. ContentView
/// presents it as an alert; `resolvePermission` resumes the waiter.
/// Requests queue so a second prompt never overwrites (and leaks) the
/// first one's continuation.
struct PendingPermissionRequest: Identifiable {
    let id = UUID()
    let host: String
    /// e.g. "camera", "microphone", "location", "notifications".
    let kind: String
    let continuation: CheckedContinuation<Bool, Never>
}

/// A login captured on submit, waiting for Save / Not Now.
struct PendingPasswordSave: Identifiable {
    let id = UUID()
    let host: String
    let urlString: String
    let username: String
    let password: String
    /// Existing vault entry being updated, if any.
    let existingID: UUID?
}

@MainActor
final class BrowserStore: ObservableObject {
    @Published var tabs: [BrowserTab] = []
    @Published var selectedTabID: UUID? {
        didSet {
            guard let selectedTabID,
                  let index = tabs.firstIndex(where: { $0.id == selectedTabID })
            else { return }
            tabs[index].lastUsedAt = Date()
        }
    }
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryEntry] = []
    @Published var downloads: [DownloadItem] = []
    @Published var userscripts: [Userscript] = []
    @Published var toast: String?
    /// Most recent searches first, capped at 20. Never recorded from
    /// private tabs.
    @Published var recentSearches: [String] = []
    /// host -> kind -> "allow" / "deny".
    @Published var sitePermissions: [String: [String: String]] = [:]
    @Published var pendingPermission: PendingPermissionRequest?
    @Published var pendingPasswordSave: PendingPasswordSave?

    let settings = Settings()
    private(set) var webViews: [UUID: WKWebView] = [:]
    private let defaults = UserDefaults.standard
    private var permissionQueue: [PendingPermissionRequest] = []
    private var lastPreloadedURL: String?
    private var foregroundObserver: NSObjectProtocol?

    var selectedTab: BrowserTab? {
        tabs.first { $0.id == selectedTabID }
    }

    var selectedWebView: WKWebView? {
        guard let id = selectedTabID else { return nil }
        return webViews[id]
    }

    var quickDialBookmarks: [Bookmark] {
        bookmarks.filter { $0.quickDial == true }
    }

    init() {
        loadPersisted()
        if tabs.isEmpty {
            addTab()
        }
        closeStaleTabs()
        DownloadManager.shared.attach(store: self)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.closeStaleTabs()
                if self.settings.adBlockEnabled,
                   await AdBlock.updateIfStale(settings: self.settings) {
                    self.refreshAllWebViews()
                }
            }
        }
        if settings.adBlockEnabled {
            Task { @MainActor in
                if await AdBlock.updateIfStale(settings: settings) {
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

    func selectTab(_ id: UUID) {
        selectedTabID = id // didSet stamps lastUsedAt
    }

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

    /// Auto-close per Settings > Close Tabs. The selected tab and at
    /// least one tab always survive.
    func closeStaleTabs(now: Date = Date()) {
        let maxAge: TimeInterval
        switch settings.closeTabsAfter {
        case "day": maxAge = 24 * 3600
        case "week": maxAge = 7 * 24 * 3600
        case "month": maxAge = 30 * 24 * 3600
        default: return // "manual"
        }
        let stale = tabs.filter {
            $0.id != selectedTabID && now.timeIntervalSince($0.lastUsedAt) > maxAge
        }
        guard !stale.isEmpty, stale.count < tabs.count else { return }
        for tab in stale {
            webViews[tab.id]?.stopLoading()
            webViews[tab.id] = nil
            pendingLoads[tab.id] = nil
        }
        let staleIDs = Set(stale.map(\.id))
        tabs.removeAll { staleIDs.contains($0.id) }
        if tabs.isEmpty { addTab() }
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
        var isSearch = false
        if let direct = URL(string: trimmed), let scheme = direct.scheme,
           ["http", "https", "about", "data"].contains(scheme.lowercased()) {
            url = direct
        } else if trimmed.contains("."), !trimmed.contains(" "),
                  let direct = URL(string: "https://\(trimmed)") {
            url = direct
        } else {
            url = settings.engine(isPrivate: tab.isPrivate).searchURL(trimmed)
            isSearch = true
        }
        if isSearch, !tab.isPrivate {
            recordRecentSearch(trimmed)
        }
        updateTab(tab.id) { $0.lastUsedAt = Date() }
        if let host = url.host {
            warmDNS(host: host)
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

    // MARK: - Recent searches

    func recordRecentSearch(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recentSearches.removeAll {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        recentSearches.insert(trimmed, at: 0)
        if recentSearches.count > 20 {
            recentSearches = Array(recentSearches.prefix(20))
        }
        defaults.set(recentSearches, forKey: "recentSearches")
    }

    func clearRecentSearches() {
        recentSearches = []
        defaults.removeObject(forKey: "recentSearches")
    }

    // MARK: - History / bookmarks

    func recordHistory(title: String, urlString: String, isPrivate: Bool) {
        guard !isPrivate, urlString.hasPrefix("http") else { return }
        if let index = history.firstIndex(where: { $0.urlString == urlString }) {
            // Repeat visit: merge into the existing entry, count it,
            // and move it back to the top as most recent.
            var entry = history.remove(at: index)
            if !title.isEmpty { entry.title = title }
            entry.date = Date()
            entry.visitCount = (entry.visitCount ?? 1) + 1
            history.insert(entry, at: 0)
        } else {
            history.insert(HistoryEntry(title: title, urlString: urlString,
                                        date: Date(), visitCount: 1), at: 0)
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
                                      urlString: tab.urlString,
                                      dateAdded: Date()), at: 0)
            toast = String(localized: "Bookmark added")
        }
        persist()
    }

    func isBookmarked(_ urlString: String) -> Bool {
        bookmarks.contains { $0.urlString == urlString }
    }

    /// Add the current page to the start-page quick dial (creating the
    /// bookmark if needed, or flagging the existing one).
    func addPageToQuickDial() {
        guard let tab = selectedTab, !tab.urlString.isEmpty else { return }
        if let index = bookmarks.firstIndex(where: { $0.urlString == tab.urlString }) {
            bookmarks[index].quickDial = true
        } else {
            bookmarks.insert(Bookmark(title: tab.title.isEmpty ? tab.urlString : tab.title,
                                      urlString: tab.urlString,
                                      dateAdded: Date(),
                                      quickDial: true), at: 0)
        }
        persist()
        showToast(String(localized: "Added to Quick Dial"))
    }

    func addPageToReadingList() {
        guard let tab = selectedTab, !tab.urlString.isEmpty else { return }
        if let index = bookmarks.firstIndex(where: { $0.urlString == tab.urlString }) {
            bookmarks[index].readingList = true
        } else {
            bookmarks.insert(Bookmark(title: tab.title.isEmpty ? tab.urlString : tab.title,
                                      urlString: tab.urlString,
                                      dateAdded: Date(),
                                      readingList: true), at: 0)
        }
        persist()
        showToast(String(localized: "Added to Reading List"))
    }

    func toggleQuickDial(_ bookmark: Bookmark) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id })
        else { return }
        bookmarks[index].quickDial = !(bookmarks[index].quickDial == true)
        persist()
    }

    // MARK: - Site permissions

    func permissionDecision(host: String, kind: String) -> String? {
        guard let normalized = Vault.normalizedHost(host) else { return nil }
        return sitePermissions[normalized]?[kind]
    }

    func recordPermission(host: String, kind: String, decision: String) {
        guard let normalized = Vault.normalizedHost(host) else { return }
        sitePermissions[normalized, default: [:]][kind] = decision
        persistSitePermissions()
    }

    func resetPermission(host: String, kind: String) {
        sitePermissions[host]?[kind] = nil
        if sitePermissions[host]?.isEmpty == true {
            sitePermissions[host] = nil
        }
        persistSitePermissions()
    }

    func resetAllPermissions() {
        sitePermissions = [:]
        persistSitePermissions()
    }

    private func persistSitePermissions() {
        if let data = try? JSONEncoder().encode(sitePermissions) {
            defaults.set(data, forKey: "sitePermissions")
        }
    }

    /// Ask the user (via ContentView's alert) unless a decision is
    /// already stored for this host+kind.
    func requestPermission(host: String, kind: String) async -> Bool {
        if let decision = permissionDecision(host: host, kind: kind) {
            return decision == "allow"
        }
        return await withCheckedContinuation { continuation in
            permissionQueue.append(PendingPermissionRequest(
                host: Vault.normalizedHost(host) ?? host,
                kind: kind,
                continuation: continuation))
            if pendingPermission == nil {
                pendingPermission = permissionQueue.first
            }
        }
    }

    /// Called by ContentView's permission alert. `remember` stores the
    /// decision for the site; otherwise it applies once.
    func resolvePermission(allow: Bool, remember: Bool) {
        guard let request = pendingPermission else { return }
        if remember {
            recordPermission(host: request.host, kind: request.kind,
                             decision: allow ? "allow" : "deny")
        }
        permissionQueue.removeAll { $0.id == request.id }
        pendingPermission = permissionQueue.first
        request.continuation.resume(returning: allow)
    }

    // MARK: - Autofill

    /// Message from the page's login-form watcher (WebView forwards
    /// `webkit.messageHandlers.autofill` bodies here). Expected keys:
    /// type ("login"/"submit"), host, url, username, password.
    /// Unknown shapes are ignored rather than guessed at.
    func handleAutofillMessage(_ dict: [String: Any]) {
        guard settings.savePasswords else { return }
        guard selectedTab?.isPrivate != true else { return }
        let password = (dict["password"] as? String) ?? ""
        let username = (dict["username"] as? String) ?? ""
        guard !password.isEmpty else { return }
        let urlString = (dict["url"] as? String)
            ?? selectedTab?.urlString ?? ""
        let host = (dict["host"] as? String)
            ?? Vault.host(from: urlString) ?? ""
        guard !host.isEmpty else { return }

        let existing = Vault.shared.passwords(forHost: host)
            .first { $0.username == username }
        if let existing, existing.password == password {
            return // Already saved, unchanged.
        }
        pendingPasswordSave = PendingPasswordSave(
            host: Vault.normalizedHost(host) ?? host,
            urlString: urlString,
            username: username,
            password: password,
            existingID: existing?.id)
    }

    func confirmPasswordSave() {
        guard let pending = pendingPasswordSave else { return }
        pendingPasswordSave = nil
        var entry = SavedPassword(title: pending.host,
                                  url: pending.urlString.isEmpty
                                      ? "https://\(pending.host)"
                                      : pending.urlString,
                                  username: pending.username,
                                  password: pending.password)
        if let existingID = pending.existingID,
           let existing = Vault.shared.passwords.first(where: { $0.id == existingID }) {
            entry.id = existing.id
            entry.title = existing.title.isEmpty ? pending.host : existing.title
            entry.notes = existing.notes
            entry.otpAuth = existing.otpAuth
        }
        Vault.shared.addPassword(entry)
        showToast(String(localized: "Password saved"))
    }

    func dismissPasswordSave() {
        pendingPasswordSave = nil
    }

    /// JS that fills the first matching saved login for `host`.
    /// Returns nil when nothing is saved. Values are JSON-escaped.
    func autofillScript(forHost host: String) -> String? {
        guard let saved = Vault.shared.passwords(forHost: host).first else {
            return nil
        }
        let username = Self.jsString(saved.username)
        let password = Self.jsString(saved.password)
        return """
        (function() {
          function setValue(el, value) {
            if (!el) return false;
            var setter = Object.getOwnPropertyDescriptor(
              window.HTMLInputElement.prototype, 'value');
            if (setter && setter.set) { setter.set.call(el, value); }
            else { el.value = value; }
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            return true;
          }
          var pw = document.querySelector(
            'input[type="password"][autocomplete="current-password"], ' +
            'input[type="password"]');
          if (!pw) return false;
          var form = pw.form;
          var user = null;
          if (form) {
            user = form.querySelector(
              'input[autocomplete="username"], input[type="email"], ' +
              'input[type="text"], input:not([type])');
          }
          if (!user) {
            user = document.querySelector(
              'input[autocomplete="username"], input[type="email"]');
          }
          setValue(user, \(username));
          return setValue(pw, \(password));
        })()
        """
    }

    /// JS filling card fields by autocomplete token / name heuristics.
    func cardFillScript(_ card: PaymentCard) -> String {
        let expiry = card.expiryMonth > 0 && card.expiryYear > 0
            ? String(format: "%02d/%02d", card.expiryMonth, card.expiryYear % 100)
            : ""
        let fields: [(String, String)] = [
            ("cc-name", card.name),
            ("cc-number", card.digits),
            ("cc-exp", expiry),
            ("cc-exp-month", card.expiryMonth > 0 ? String(card.expiryMonth) : ""),
            ("cc-exp-year", card.expiryYear > 0 ? String(card.expiryYear) : ""),
            ("cc-csc", card.cvc),
        ]
        return Self.fillScript(fields: fields)
    }

    /// JS filling address fields by autocomplete token / name heuristics.
    func addressFillScript(_ address: PostalAddress) -> String {
        let fields: [(String, String)] = [
            ("name", address.name),
            ("organization", address.organization),
            ("street-address", address.street),
            ("address-line1", address.street),
            ("address-level2", address.city),
            ("address-level1", address.state),
            ("postal-code", address.zip),
            ("country-name", address.country),
            ("country", address.country),
            ("tel", address.phone),
            ("email", address.email),
        ]
        return Self.fillScript(fields: fields)
    }

    private static func fillScript(fields: [(String, String)]) -> String {
        let pairs = fields
            .filter { !$0.1.isEmpty }
            .map { "[\(jsString($0.0)), \(jsString($0.1))]" }
            .joined(separator: ",")
        return """
        (function() {
          var fields = [\(pairs)];
          function setValue(el, value) {
            var proto = el.tagName === 'TEXTAREA'
              ? window.HTMLTextAreaElement.prototype
              : window.HTMLInputElement.prototype;
            var setter = Object.getOwnPropertyDescriptor(proto, 'value');
            if (setter && setter.set) { setter.set.call(el, value); }
            else { el.value = value; }
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          var filled = 0;
          fields.forEach(function(pair) {
            var token = pair[0], value = pair[1];
            var el = document.querySelector(
              'input[autocomplete~="' + token + '"], ' +
              'textarea[autocomplete~="' + token + '"], ' +
              'select[autocomplete~="' + token + '"]');
            if (!el) {
              var inputs = document.querySelectorAll('input, textarea');
              for (var i = 0; i < inputs.length; i++) {
                var hint = ((inputs[i].name || '') + ' ' +
                            (inputs[i].id || '')).toLowerCase();
                if (hint.indexOf(token.replace(/-/g, '')) >= 0 ||
                    hint.indexOf(token) >= 0) { el = inputs[i]; break; }
              }
            }
            if (el && !el.value) { setValue(el, value); filled++; }
          });
          return filled;
        })()
        """
    }

    /// JSON-encode a string for safe embedding in generated JS.
    static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(
                withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8),
              text.count >= 2 else { return "\"\"" }
        return String(text.dropFirst().dropLast())
    }

    // MARK: - Secure DNS (DoH) + preloading
    //
    // WKWebView resolves names with the system resolver; there is no
    // public API to route its DNS through DoH. What we can honestly do
    // is resolve through the configured DoH provider ourselves to warm
    // caches / verify reachability ahead of navigation and suggestion
    // fetches. The Settings UI says the same.

    func warmDNS(host: String) {
        guard settings.secureDNSMode == "custom" else { return }
        let provider = settings.secureDNSProvider
        Task.detached(priority: .utility) {
            _ = await DoHResolver.resolve(host: host, provider: provider)
        }
    }

    func resolveViaDoH(host: String) async -> [String] {
        await DoHResolver.resolve(host: host,
                                  provider: settings.secureDNSProvider)
    }

    /// Warm the likely top search result so choosing it feels instant.
    /// Never in private tabs, only when the user enabled preloading.
    func preloadTopResult(term: String, isPrivate: Bool) {
        guard settings.preloadTopResult, !isPrivate else { return }
        let url = settings.engine(isPrivate: false).searchURL(term)
        preload(url: url, isPrivate: isPrivate)
    }

    func preload(url: URL, isPrivate: Bool) {
        guard settings.preloadTopResult, !isPrivate else { return }
        guard lastPreloadedURL != url.absoluteString else { return }
        lastPreloadedURL = url.absoluteString
        if let host = url.host { warmDNS(host: host) }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        Task.detached(priority: .utility) {
            _ = try? await URLSession.shared.data(for: request)
        }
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
        recentSearches = defaults.stringArray(forKey: "recentSearches") ?? []
        if let data = defaults.data(forKey: "sitePermissions"),
           let value = try? decoder.decode([String: [String: String]].self, from: data) {
            sitePermissions = value
        }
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
        clearRecentSearches()
        persist()
    }
}

// MARK: - DNS-over-HTTPS resolver (JSON API)

enum DoHResolver {
    /// Resolve A records via a DoH JSON endpoint
    /// (https://…/dns-query?name=host&type=A). Returns [] on failure.
    static func resolve(host: String, provider: String) async -> [String] {
        let base = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty,
              var components = URLComponents(string: base),
              components.scheme == "https" || components.scheme == "http"
        else { return [] }
        components.queryItems = [
            URLQueryItem(name: "name", value: host),
            URLQueryItem(name: "type", value: "A"),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 5
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = object["Answer"] as? [[String: Any]]
        else { return [] }
        // type 1 = A record; data is the dotted-quad address.
        return answers.compactMap { answer in
            guard (answer["type"] as? Int) == 1 else { return nil }
            return answer["data"] as? String
        }
    }
}
