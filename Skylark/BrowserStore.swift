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
    let continuation: CheckedContinuation<SitePermissionPromptResult, Never>
}

/// Outcome of the in-browser site prompt, before the system check.
struct SitePermissionPromptResult {
    let allowed: Bool
    /// The user chose Allow/Deny (not Allow Once), so the decision
    /// was persisted.
    let remember: Bool
    /// The decision came from storage rather than a fresh prompt.
    let wasStored: Bool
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
    /// host -> kind -> "allow" / "deny". Per-site exceptions,
    /// including kind "desktop" for the desktop-site override.
    @Published var sitePermissions: [String: [String: String]] = [:]
    /// kind -> "allow" / "deny" / "ask": global defaults from
    /// Settings > Website Settings. Missing = built-in default.
    @Published var permissionDefaults: [String: String] = [:]
    @Published var pendingPermission: PendingPermissionRequest?
    @Published var pendingPasswordSave: PendingPasswordSave?
    /// Per-site content-blocking exception: normalized host -> whether
    /// content blockers are on for that site. Missing = follow the
    /// global Settings toggle. Set from the page menu
    /// (关闭/开启内容拦截器).
    @Published var contentBlockingOverrides: [String: Bool] = [:]
    /// Elements hidden via 隐藏干扰项目： normalized host -> CSS
    /// selectors, re-applied cosmetically on every load of that host.
    @Published var hiddenElementSelectors: [String: [String]] = [:]
    /// Fetched *.user.js waiting on the install sheet.
    @Published var pendingUserscriptInstall: PendingUserscriptInstall?
    /// URLs queued before the tab's web view exists. Published:
    /// ContentView decides start page vs web view from this, so
    /// consuming a pending load must re-render it.
    @Published var pendingLoads: [UUID: URL] = [:]
    /// Page preview thumbnails for the tab overview, keyed by tab.
    /// In-memory only (never persisted, private tabs included);
    /// refreshed on navigation finish and when the overview opens.
    @Published private(set) var tabSnapshots: [UUID: UIImage] = [:]
    private var snapshotCapturesInFlight: Set<UUID> = []

    let settings = Settings()
    private(set) var webViews: [UUID: WKWebView] = [:]
    private let defaults = UserDefaults.standard
    private var permissionQueue: [PendingPermissionRequest] = []
    private var lastPreloadedURL: String?
    private var foregroundObserver: NSObjectProtocol?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var refreshTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var persistGeneration = 0
    // Written from the background persist queue under persistLock.
    nonisolated(unsafe) private var persistWrittenGeneration = 0
    nonisolated private let persistLock = NSLock()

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
        // Evict any legacy multi-MB filter text from UserDefaults
        // before anything else reads/writes defaults: that oversized
        // value poisoned every settings write (see AdBlock).
        AdBlock.migrateLegacyFilterCache()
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
        // Flush everything when the app backgrounds or terminates, so
        // quitting right after changing a setting cannot lose it to
        // UserDefaults' asynchronous cfprefsd flush. (scenePhase is
        // not observable from here; these notifications are the
        // equivalent lifecycle points.)
        for name in [UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.flushPersistence() }
            })
        }
        if settings.adBlockEnabled {
            // Parse rules + build injected scripts + look up/compile
            // the content rule list in the background at launch, so
            // first page load and opening Settings stay responsive.
            AdBlock.prewarm()
            Task { @MainActor in
                if await AdBlock.updateIfStale(settings: settings) {
                    refreshAllWebViews()
                }
            }
        }
    }

    /// Synchronous flush of settings + library data to disk.
    func flushPersistence() {
        persistNow()
        settings.flush()
        defaults.synchronize()
    }

    // MARK: - Tabs

    /// Creates and selects a tab. The destination URL is recorded
    /// on the tab (and queued) BEFORE the tab is published or
    /// selected: ContentView shows the start page while urlString
    /// is empty and no load is pending, so publishing first let a
    /// progress update flip the new tab back to the start page,
    /// pulling its web view out of the hierarchy before the load
    /// committed — the blank-new-tab bug.
    /// `queueLoad` is false for popup tabs, where WebKit loads the
    /// request into the web view returned from createWebViewWith.
    @discardableResult
    func addTab(private isPrivate: Bool = false, url: URL? = nil,
                queueLoad: Bool = true,
                desktopMode: Bool = false) -> BrowserTab {
        var tab = BrowserTab()
        tab.isPrivate = isPrivate
        tab.desktopMode = desktopMode
        if let url {
            tab.urlString = url.absoluteString
            if queueLoad { pendingLoads[tab.id] = url }
        }
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    /// Coordinators for popup web views created in
    /// createWebViewWith, retained until SwiftUI adopts the web
    /// view and installs its own coordinator as delegate.
    var popupCoordinators: [UUID: WebView.Coordinator] = [:]

    func adoptPopup(webView: WKWebView, coordinator: WebView.Coordinator,
                    for tabID: UUID) {
        webViews[tabID] = webView
        popupCoordinators[tabID] = coordinator
    }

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
        popupCoordinators[id] = nil
        pendingLoads[id] = nil
        tabSnapshots[id] = nil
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
            popupCoordinators[tab.id] = nil
            pendingLoads[tab.id] = nil
            tabSnapshots[tab.id] = nil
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

    /// Refresh every tab's preview. Called when the tab overview
    /// opens; the selected tab's web view is still in the hierarchy
    /// behind the sheet, and background tabs keep their last
    /// rendered content, so takeSnapshot works for both. Tabs on
    /// the start page have no web view and keep the placeholder.
    func refreshTabSnapshots() {
        for tab in tabs {
            captureTabSnapshot(for: tab.id)
        }
    }

    /// Capture the top of the page as the tab's preview thumbnail.
    /// The snapshot rect is cropped to the overview card's aspect
    /// ratio (width / height = 0.95, like Safari) so the card can
    /// fill without cropping the page header away. `afterDelay`
    /// gives the page a beat to paint after navigation finish.
    func captureTabSnapshot(for tabID: UUID, afterDelay: Bool = false) {
        guard !snapshotCapturesInFlight.contains(tabID),
              let tab = tabs.first(where: { $0.id == tabID }),
              !tab.urlString.isEmpty,
              let webView = webViews[tabID],
              let expectedURL = webView.url,
              webView.bounds.width > 0, webView.bounds.height > 0
        else { return }
        snapshotCapturesInFlight.insert(tabID)
        Task { @MainActor [weak self] in
            defer { self?.snapshotCapturesInFlight.remove(tabID) }
            if afterDelay {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            guard let self,
                  self.tabs.contains(where: { $0.id == tabID }),
                  self.webViews[tabID] === webView,
                  webView.url == expectedURL else { return }
            let configuration = WKSnapshotConfiguration()
            let width = webView.bounds.width
            configuration.rect = CGRect(
                x: 0, y: 0, width: width,
                height: min(webView.bounds.height, width / 0.95))
            configuration.snapshotWidth = 420
            configuration.afterScreenUpdates = false
            guard let image = try? await webView.takeSnapshot(
                configuration: configuration),
                  self.tabs.contains(where: { $0.id == tabID }),
                  self.webViews[tabID] === webView,
                  webView.url == expectedURL else { return }
            self.tabSnapshots[tabID] = image
        }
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
        // A *.user.js address opens the install sheet, not a page.
        if UserscriptParser.isUserscriptURL(url) {
            beginUserscriptInstall(url: url)
            return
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
        if UserscriptParser.isUserscriptURL(url) {
            beginUserscriptInstall(url: url)
            return
        }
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

    // MARK: - Page menu (zoom / content blockers / hide items / notify)

    /// Page-menu zoom stepper: remember the zoom on the tab and
    /// apply it to its live web view immediately.
    func setPageZoom(_ zoom: Double, for tabID: UUID) {
        let clamped = min(max(zoom, 0.5), 3)
        updateTab(tabID) { $0.pageZoom = clamped }
        webViews[tabID]?.pageZoom = clamped
    }

    /// Whether content blockers run on `host`: the per-site
    /// exception when one is set, else the global toggle.
    func contentBlockingEnabled(forHost host: String) -> Bool {
        if let normalized = Vault.normalizedHost(host),
           let override = contentBlockingOverrides[normalized] {
            return override
        }
        return settings.adBlockEnabled
    }

    /// Record a per-site content-blocking exception and rebuild the
    /// injected scripts / rule lists on live web views. The caller
    /// reloads the page so the change is visible at once.
    func setContentBlockingEnabled(_ enabled: Bool, forHost host: String) {
        guard let normalized = Vault.normalizedHost(host) else { return }
        contentBlockingOverrides[normalized] = enabled
        if let data = try? JSONEncoder().encode(contentBlockingOverrides) {
            defaults.set(data, forKey: "contentBlockingOverrides")
        }
        refreshAllWebViews()
        showToast(enabled
            ? String(localized: "Content blockers turned on for this site")
            : String(localized: "Content blockers turned off for this site"))
    }

    func hiddenSelectors(forHost host: String) -> [String] {
        guard let normalized = Vault.normalizedHost(host) else { return [] }
        return hiddenElementSelectors[normalized] ?? []
    }

    /// Store one selector picked by 隐藏干扰项目. Page JS can post to
    /// the handler too, so the selector is length-capped and must not
    /// carry CSS-rule syntax — it is only ever used as a selector.
    @discardableResult
    func addHiddenSelector(_ selector: String, forHost host: String) -> Bool {
        guard let normalized = Vault.normalizedHost(host) else { return false }
        let cleaned = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 500,
              !cleaned.contains(where: { "{};<>".contains($0) })
        else { return false }
        var selectors = hiddenElementSelectors[normalized] ?? []
        if !selectors.contains(cleaned) {
            selectors.append(cleaned)
            hiddenElementSelectors[normalized] = selectors
            if let data = try? JSONEncoder().encode(hiddenElementSelectors) {
                defaults.set(data, forKey: "hiddenElementSelectors")
            }
        }
        showToast(String(localized: "Item hidden"))
        return true
    }

    /// 通知我 from the page menu: run the site-notification
    /// permission flow (site prompt if undecided, then the iOS
    /// authorization) for the current site and report the outcome.
    /// A stored site denial cannot be re-asked from here, so point
    /// at Website Settings instead of failing silently.
    func requestSiteNotifications(host: String) {
        Task { @MainActor in
            let allowed = await authorizePermission(
                host: host, kind: "notifications")
            if allowed {
                showToast(String(localized: "Notifications on for this site"))
                // Refresh the page shim's Notification.permission.
                selectedWebView?.evaluateJavaScript(
                    "navigator.permissions && navigator.permissions.query({name: 'notifications'})",
                    in: nil, in: .page) { _ in }
            } else if permissionDecision(host: host, kind: "notifications") == "deny" {
                showToast(String(localized: "Notifications are off for this site. Turn them on in Website Settings."))
            }
            // Otherwise authorizePermission already toasted the
            // system-permission reason, or the user just declined.
        }
    }

    // MARK: - Site permissions

    func permissionDecision(host: String, kind: String) -> String? {
        guard let normalized = Vault.normalizedHost(host) else { return nil }
        return sitePermissions[normalized]?[
            SystemPermissionGate.normalizedKind(kind)]
    }

    /// Global default for a kind ("allow" / "deny" / "ask").
    func defaultDecision(kind: String) -> String {
        let kind = SystemPermissionGate.normalizedKind(kind)
        if let stored = permissionDefaults[kind] { return stored }
        return SitePermissionKind.kind(kind)?.defaultDecision ?? "ask"
    }

    func setDefaultDecision(kind: String, decision: String) {
        permissionDefaults[SystemPermissionGate.normalizedKind(kind)] = decision
        if let data = try? JSONEncoder().encode(permissionDefaults) {
            defaults.set(data, forKey: "sitePermissionDefaults")
        }
        refreshAllWebViews()
    }

    /// Per-site exception if present, else the global default.
    /// "ask" means the user must be prompted.
    func effectiveDecision(host: String, kind: String) -> String {
        permissionDecision(host: host, kind: kind) ?? defaultDecision(kind: kind)
    }

    /// Hosts with any exception (permission or desktop override).
    var exceptionHosts: [String] {
        sitePermissions.keys.sorted()
    }

    func removeExceptions(host: String) {
        sitePermissions[host] = nil
        persistSitePermissions()
        refreshAllWebViews()
    }

    // MARK: - Desktop site (global default + per-site override)

    func desktopOverride(host: String) -> Bool? {
        switch permissionDecision(host: host, kind: "desktop") {
        case "allow": return true
        case "deny": return false
        default: return nil
        }
    }

    func setDesktopOverride(host: String, desktop: Bool?) {
        if let desktop {
            recordPermission(host: host, kind: "desktop",
                             decision: desktop ? "allow" : "deny")
        } else if let normalized = Vault.normalizedHost(host) {
            resetPermission(host: normalized, kind: "desktop")
        }
    }

    /// Effective desktop mode for a host: per-site override wins,
    /// then the global "always request desktop" default, then the
    /// tab's current mode.
    func effectiveDesktopMode(host: String?, tabDesktop: Bool) -> Bool {
        if let host, let override = desktopOverride(host: host) {
            return override
        }
        if settings.alwaysRequestDesktop { return true }
        return tabDesktop
    }

    func recordPermission(host: String, kind: String, decision: String) {
        guard let normalized = Vault.normalizedHost(host) else { return }
        sitePermissions[normalized, default: [:]][
            SystemPermissionGate.normalizedKind(kind)] = decision
        persistSitePermissions()
    }

    func resetPermission(host: String, kind: String) {
        let kind = SystemPermissionGate.normalizedKind(kind)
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

    /// Merge imported （浏览器设置.json) permission defaults and
    /// per-site exceptions over the current ones and persist both.
    func applyImportedSitePermissions(defaults importedDefaults: [String: String],
                                      exceptions: [String: [String: String]]) {
        for (kind, decision) in importedDefaults {
            permissionDefaults[SystemPermissionGate.normalizedKind(kind)] = decision
        }
        if let data = try? JSONEncoder().encode(permissionDefaults) {
            defaults.set(data, forKey: "sitePermissionDefaults")
        }
        for (host, kinds) in exceptions {
            guard let normalized = Vault.normalizedHost(host) else { continue }
            for (kind, decision) in kinds {
                sitePermissions[normalized, default: [:]][
                    SystemPermissionGate.normalizedKind(kind)] = decision
            }
        }
        persistSitePermissions()
    }

    private func persistSitePermissions() {
        if let data = try? JSONEncoder().encode(sitePermissions) {
            defaults.set(data, forKey: "sitePermissions")
        }
    }

    /// Full website-permission flow: the site's own decision first
    /// (stored, or asked via ContentView's alert), then the matching
    /// iOS authorization. The website is granted only when both
    /// allow it; a missing system permission is requested on the
    /// spot, and a denied one denies the site with a toast pointing
    /// at Settings. A fresh remembered "allow" that the system then
    /// blocks is not kept, so the site asks again once the user has
    /// enabled the system permission.
    func authorizePermission(host: String, kind: String) async -> Bool {
        let kind = SystemPermissionGate.normalizedKind(kind)
        let result = await requestPermission(host: host, kind: kind)
        guard result.allowed else { return false }
        let systemGranted = await SystemPermissionGate.shared
            .requestSystemAccess(for: kind)
        guard systemGranted else {
            if result.remember && !result.wasStored {
                resetPermission(
                    host: Vault.normalizedHost(host) ?? host, kind: kind)
            }
            showToast(Self.systemPermissionToast(for: kind))
            return false
        }
        return true
    }

    private static func systemPermissionToast(for kind: String) -> String {
        switch kind {
        case "camera":
            return String(localized: "Camera is off for Skylark. Turn it on in Settings > Privacy & Security > Camera.")
        case "microphone":
            return String(localized: "Microphone is off for Skylark. Turn it on in Settings > Privacy & Security > Microphone.")
        case "cameraAndMicrophone":
            return String(localized: "Camera or microphone is off for Skylark. Turn them on in Settings > Privacy & Security.")
        case "location":
            return String(localized: "Location is off for Skylark. Turn it on in Settings > Privacy & Security > Location Services.")
        case "notifications":
            return String(localized: "Notifications are off for Skylark. Turn them on in Settings > Notifications > Skylark.")
        default:
            return String(localized: "This permission is off for Skylark. Turn it on in Settings.")
        }
    }

    /// Ask the user (via ContentView's alert) unless a decision is
    /// already stored for this host+kind. Persisting is handled by
    /// `resolvePermission`; callers must not record again.
    func requestPermission(host: String, kind: String) async
        -> SitePermissionPromptResult {
        let kind = SystemPermissionGate.normalizedKind(kind)
        if let decision = permissionDecision(host: host, kind: kind) {
            return SitePermissionPromptResult(
                allowed: decision == "allow", remember: true, wasStored: true)
        }
        // Global default: allow skips the prompt (the system gate in
        // authorizePermission still applies), deny blocks silently,
        // ask falls through to the prompt.
        switch defaultDecision(kind: kind) {
        case "allow":
            return SitePermissionPromptResult(
                allowed: true, remember: false, wasStored: true)
        case "deny":
            return SitePermissionPromptResult(
                allowed: false, remember: false, wasStored: true)
        default:
            break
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
        request.continuation.resume(returning: SitePermissionPromptResult(
            allowed: allow, remember: remember, wasStored: false))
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
    nonisolated static func jsString(_ value: String) -> String {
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

    private var fetchingUserscriptURL: String?

    /// Fetch a *.user.js URL (navigation to it was cancelled in
    /// WebView) and present the install sheet with its metadata.
    func beginUserscriptInstall(url: URL) {
        guard fetchingUserscriptURL != url.absoluteString else { return }
        fetchingUserscriptURL = url.absoluteString
        Task { @MainActor in
            defer { fetchingUserscriptURL = nil }
            var request = URLRequest(url: url)
            request.setValue("text/plain, */*",
                             forHTTPHeaderField: "Accept")
            request.timeoutInterval = 30
            guard let (data, response) = try? await URLSession.shared
                    .data(for: request),
                  (response as? HTTPURLResponse).map({
                      (200..<300).contains($0.statusCode)
                  }) ?? true,
                  data.count <= 5_000_000,
                  let code = String(data: data, encoding: .utf8)
                      ?? String(data: data, encoding: .isoLatin1),
                  !code.trimmingCharacters(in: .whitespacesAndNewlines)
                      .isEmpty
            else {
                showToast(String(localized: "Failed to load userscript"))
                return
            }
            // Redirects (Greasy Fork → CDN) change the final URL;
            // keep the URL the user actually navigated to as the
            // source, so reinstalling from the same link dedupes.
            let script = UserscriptParser.parse(code: code, sourceURL: url)
            pendingUserscriptInstall = PendingUserscriptInstall(
                script: script,
                isUpdate: existingUserscript(for: script) != nil)
        }
    }

    /// Same source URL, or same name (case-insensitive).
    private func existingUserscript(for script: Userscript) -> Userscript? {
        userscripts.first {
            ($0.sourceURL != nil && $0.sourceURL == script.sourceURL)
                || $0.name.caseInsensitiveCompare(script.name)
                    == .orderedSame
        }
    }

    func installPendingUserscript() {
        guard let pending = pendingUserscriptInstall else { return }
        pendingUserscriptInstall = nil
        var script = pending.script
        script.enabled = true
        let isUpdate: Bool
        if let existing = existingUserscript(for: script) {
            script.id = existing.id
            isUpdate = true
        } else {
            isUpdate = false
        }
        saveUserscript(script)
        let message = isUpdate
            ? String(localized: "Userscript updated")
            : String(localized: "Userscript installed")
        showToast(message + ": \(script.name)")
    }

    func cancelPendingUserscriptInstall() {
        pendingUserscriptInstall = nil
    }

    /// Rebuild injected scripts / UA / content rules on every live web
    /// view. Coalesced: settings toggles fire this per change (and
    /// several toggles in a row, or a toggle + onChange pair, fired
    /// it repeatedly), each time rebuilding user scripts for every
    /// tab on the main thread. A 120 ms trailing debounce collapses
    /// bursts into one rebuild; script/rule changes take effect on
    /// next navigation either way.
    func refreshAllWebViews() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self else { return }
            for (id, webView) in self.webViews {
                guard let tab = self.tabs.first(where: { $0.id == id })
                else { continue }
                WebViewConfigurator.apply(to: webView, tab: tab, store: self)
            }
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
        if let data = defaults.data(forKey: "contentBlockingOverrides"),
           let value = try? decoder.decode([String: Bool].self, from: data) {
            contentBlockingOverrides = value
        }
        if let data = defaults.data(forKey: "hiddenElementSelectors"),
           let value = try? decoder.decode([String: [String]].self, from: data) {
            hiddenElementSelectors = value
        }
        if let data = defaults.data(forKey: "sitePermissionDefaults"),
           let value = try? decoder.decode([String: String].self, from: data) {
            permissionDefaults = value
        }
        if let data = defaults.data(forKey: "sitePermissions"),
           let value = try? decoder.decode([String: [String: String]].self, from: data) {
            // Earlier builds stored location under the JS API name.
            sitePermissions = value.mapValues { kinds in
                var kinds = kinds
                if let legacy = kinds.removeValue(forKey: "geolocation"),
                   kinds["location"] == nil {
                    kinds["location"] = legacy
                }
                return kinds
            }
        }
    }

    /// Coalesced persistence. The old version JSON-encoded bookmarks,
    /// 500 history entries, downloads (incl. resume data) and
    /// userscripts on the main thread on EVERY call — every
    /// navigation's history record and every download progress
    /// update. Now calls within 400 ms collapse into one encode on a
    /// background queue; `flushPersistence()` (background/terminate)
    /// writes synchronously, so nothing is lost on quit.
    func persist() {
        persistGeneration += 1
        let generation = persistGeneration
        let snapshot = (bookmarks, history, downloads, userscripts)
        persistTask?.cancel()
        persistTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            self.writePersisted(snapshot, generation: generation)
        }
    }

    /// Immediate synchronous write (lifecycle flush).
    func persistNow() {
        persistTask?.cancel()
        persistTask = nil
        persistGeneration += 1
        writePersisted((bookmarks, history, downloads, userscripts),
                       generation: persistGeneration)
    }

    private nonisolated func writePersisted(
        _ snapshot: ([Bookmark], [HistoryEntry], [DownloadItem], [Userscript]),
        generation: Int) {
        let encoder = JSONEncoder()
        let defaults = UserDefaults.standard
        let encoded: [(String, Data?)] = [
            ("bookmarks", try? encoder.encode(snapshot.0)),
            ("history", try? encoder.encode(snapshot.1)),
            ("downloads", try? encoder.encode(snapshot.2)),
            ("userscripts", try? encoder.encode(snapshot.3)),
        ]
        persistLock.lock()
        defer { persistLock.unlock() }
        // A slower older encode must never overwrite a newer write.
        guard generation > persistWrittenGeneration else { return }
        persistWrittenGeneration = generation
        for (key, data) in encoded {
            if let data { defaults.set(data, forKey: key) }
        }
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
