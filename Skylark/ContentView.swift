import SwiftUI
import UIKit
import WebKit

struct ContentView: View {
    @ObservedObject var store: BrowserStore
    @State private var addressText = ""
    @State private var editingAddress = false
    @State private var suggestions: [Suggestion] = []
    @State private var suggestionTask: Task<Void, Never>?
    @State private var showTabs = false
    @State private var showMenu = false
    @State private var showShare = false
    @State private var showSettings = false
    @State private var showSiteSettings = false
    @State private var showHistory = false
    @State private var showBookmarks = false
    @State private var showDownloads = false
    @State private var showUserscripts = false
    @State private var showAI = false
    /// AI panel opened from 翻译网站… runs its translate flow at once.
    @State private var aiAutoTranslate = false
    /// 将书签添加到… submenu expanded inside the page-menu popover.
    @State private var showAddBookmarkTo = false
    /// Guards the popover anchor: tapping the menu button to dismiss
    /// must not immediately re-present it.
    @State private var menuDismissedAt = Date.distantPast
    @State private var showFillCard = false
    @State private var showFillAddress = false
    @ObservedObject private var vault = Vault.shared
    @StateObject private var voiceSearch = VoiceSearch()
    @State private var showFind = false
    @State private var findText = ""
    @FocusState private var addressFocused: Bool

    private var tab: BrowserTab? { store.selectedTab }

    struct Suggestion: Identifiable, Equatable {
        enum Kind { case history, bookmark, search, recent }
        let kind: Kind
        let title: String
        let subtitle: String
        /// URL to open directly, or nil to search for `title`.
        let urlString: String?
        var id: String { "\(kind)-\(urlString ?? title)" }
        var icon: String {
            switch kind {
            case .history: return "clock"
            case .bookmark: return "bookmark"
            case .search: return "magnifyingglass"
            case .recent: return "clock.arrow.circlepath"
            }
        }
    }

    var body: some View {
        // The bottom bar floats OVER the page (Safari-style): web content
        // extends underneath the glass capsule/circles and shows through
        // the blur. No opaque container behind the bar.
        ZStack(alignment: .bottom) {
            ZStack {
                ForEach(store.tabs) { item in
                    if item.id == store.selectedTabID {
                        if item.urlString.isEmpty && store.pendingLoads[item.id] == nil {
                            startPage
                        } else {
                            WebView(tab: item, store: store)
                        }
                    }
                }
                if let toast = store.toast {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.footnote)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassCapsuleBackground()
                            .padding(.bottom, 84)
                    }
                    .transition(.opacity)
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)

            VStack(spacing: 0) {
                if editingAddress, !suggestions.isEmpty {
                    suggestionList
                }
                if showFind {
                    findBar
                }
                bottomBar
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.toast)
        .onAppear { wireVoiceSearch() }
        .onChange(of: store.selectedTabID) { _, _ in
            voiceSearch.cancel()
            editingAddress = false
            suggestions = []
            syncAddress()
        }
        .onChange(of: tab?.urlString) { _, _ in
            if !editingAddress { syncAddress() }
        }
        .onChange(of: addressText) { _, value in
            if editingAddress { updateSuggestions(for: value) }
        }
        .onChange(of: addressFocused) { _, focused in
            if !focused, editingAddress {
                // Focus lost without submitting (e.g. tapping the page):
                // collapse back to the domain capsule like Safari.
                editingAddress = false
                suggestions = []
                syncAddress()
            }
        }
        .sheet(isPresented: $showTabs) { TabsView(store: store).presentationDragIndicator(.visible) }
        .sheet(isPresented: $showShare) {
            if let url = URL(string: tab?.urlString ?? "") {
                ShareSheet(items: [url])
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .sheet(isPresented: $showSiteSettings) {
            NavigationStack {
                if let host = URL(string: tab?.urlString ?? "")?.host {
                    SiteSettingsDetailView(store: store, host: host)
                }
            }
        }
        .sheet(isPresented: $showHistory) { HistoryView(store: store) }
        .sheet(isPresented: $showBookmarks) { BookmarksView(store: store) }
        .sheet(isPresented: $showDownloads) { DownloadsView(store: store) }
        .sheet(isPresented: $showUserscripts) { UserscriptsView(store: store) }
        .sheet(item: Binding(
            get: { store.pendingUserscriptInstall },
            set: { if $0 == nil { store.cancelPendingUserscriptInstall() } })
        ) { pending in
            UserscriptInstallSheet(store: store, pending: pending)
        }
        .sheet(isPresented: $showAI, onDismiss: { aiAutoTranslate = false }) {
            AIPanelView(store: store, autoTranslate: aiAutoTranslate)
        }
        .sheet(isPresented: $showFillCard) { fillCardSheet }
        .sheet(isPresented: $showFillAddress) { fillAddressSheet }
        // Site-permission prompt. The isPresented setter is a no-op:
        // the buttons resolve the request (which advances the queue),
        // and alert dismissal must not resolve the next request.
        .alert("Site Permission",
               isPresented: Binding(
                   get: { store.pendingPermission != nil },
                   set: { _ in }),
               presenting: store.pendingPermission) { _ in
            Button("Allow") { store.resolvePermission(allow: true, remember: true) }
            Button("Allow Once") { store.resolvePermission(allow: true, remember: false) }
            Button("Deny", role: .cancel) {
                store.resolvePermission(allow: false, remember: true)
            }
        } message: { request in
            Text("\(request.host) wants to use \(permissionKindLabel(request.kind)).")
        }
        .alert("Save Password?",
               isPresented: Binding(
                   get: { store.pendingPasswordSave != nil },
                   set: { _ in }),
               presenting: store.pendingPasswordSave) { _ in
            Button("Save") { store.confirmPasswordSave() }
            Button("Not Now", role: .cancel) { store.dismissPasswordSave() }
        } message: { pending in
            Text(pending.username.isEmpty
                 ? "Save the password for \(pending.host)?"
                 : "Save the password for \(pending.username) on \(pending.host)?")
        }
    }

    // MARK: - Start page (quick dial only)

    private var startPage: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "paperplane")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Skylark")
                .font(.largeTitle.bold())
            if tab?.isPrivate == true {
                Label("Private Tab", systemImage: "eyeglasses")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if store.settings.quickDialOnStart,
               !store.quickDialBookmarks.isEmpty {
                ScrollView(showsIndicators: false) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                       count: 4),
                        spacing: 16
                    ) {
                        ForEach(store.quickDialBookmarks) { bookmark in
                            Button {
                                store.load(input: bookmark.urlString)
                            } label: {
                                VStack(spacing: 6) {
                                    Text(quickDialInitial(bookmark))
                                        .font(.title3.bold())
                                        .frame(width: 56, height: 56)
                                        .glassTileBackground()
                                    Text(bookmark.title)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .frame(width: 72)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    store.toggleQuickDial(bookmark)
                                } label: {
                                    Label("Remove from Quick Dial",
                                          systemImage: "pin.slash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                }
                .frame(maxHeight: 360)
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private func quickDialInitial(_ bookmark: Bookmark) -> String {
        let host = URL(string: bookmark.urlString)?.host ?? bookmark.title
        let cleaned = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return String(cleaned.first ?? "S").uppercased()
    }

    // MARK: - Find in page (bottom, Safari-style)

    private var findBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Find in Page", text: $findText)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { findInPage(backwards: false) }
                if !findText.isEmpty {
                    Button {
                        findText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassCapsuleBackground()
            Button { findInPage(backwards: true) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(findText.isEmpty)
            Button { findInPage(backwards: false) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(findText.isEmpty)
            Button("Done") {
                showFind = false
                store.selectedWebView?.evaluateJavaScript(
                    "window.getSelection().removeAllRanges()", completionHandler: nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - Suggestions

    private var suggestionList: some View {
        VStack(spacing: 0) {
            ForEach(suggestions) { suggestion in
                Button {
                    choose(suggestion)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: suggestion.icon)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(suggestion.title).lineLimit(1)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if suggestion.id != suggestions.last?.id {
                    Divider().padding(.leading, 44)
                }
            }
        }
        .glassBarBackground(cornerRadius: 18)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func choose(_ suggestion: Suggestion) {
        editingAddress = false
        addressFocused = false
        suggestions = []
        if let urlString = suggestion.urlString {
            store.load(input: urlString)
        } else {
            store.load(input: suggestion.title)
        }
    }

    private func updateSuggestions(for rawValue: String) {
        suggestionTask?.cancel()
        let query = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            // Empty field: recent searches (never in private tabs).
            if store.settings.showRecentSearches, tab?.isPrivate != true {
                suggestions = store.recentSearches.prefix(8).map {
                    Suggestion(kind: .recent, title: $0, subtitle: "",
                               urlString: nil)
                }
            } else {
                suggestions = []
            }
            return
        }
        let local = localMatches(for: query)
        suggestions = local
        // Remote suggestions only for search terms and only when the
        // user left suggestions on. Private tabs use the private
        // engine (Settings > Search) when one is set.
        guard store.settings.searchSuggestionsEnabled,
              isSearchTerm(query) else { return }
        let engine = store.settings.engine(isPrivate: tab?.isPrivate == true)
        if let host = engine.suggestionsURL(query)?.host {
            store.warmDNS(host: host)
        }
        suggestionTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled,
                  let url = engine.suggestionsURL(query) else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  !Task.isCancelled,
                  editingAddress,
                  addressText.trimmingCharacters(in: .whitespacesAndNewlines) == query
            else { return }
            let remote = Self.parseSuggestions(data, engine: engine)
                .filter { term in
                    !local.contains { $0.title.caseInsensitiveCompare(term) == .orderedSame }
                }
                .prefix(8)
                .map { Suggestion(kind: .search, title: $0, subtitle: "", urlString: nil) }
            suggestions = local + Array(remote)
            if let top = remote.first {
                store.preloadTopResult(term: top.title,
                                       isPrivate: tab?.isPrivate == true)
            }
        }
    }

    private func isSearchTerm(_ query: String) -> Bool {
        if query.contains(" ") { return true }
        if query.contains("://") { return false }
        // A bare domain is an address, not a search term.
        return !query.contains(".")
    }

    private func localMatches(for query: String) -> [Suggestion] {
        var result: [Suggestion] = []
        var seen = Set<String>()
        for bookmark in store.bookmarks
        where bookmark.title.localizedCaseInsensitiveContains(query)
            || bookmark.urlString.localizedCaseInsensitiveContains(query) {
            guard seen.insert(bookmark.urlString).inserted else { continue }
            result.append(Suggestion(kind: .bookmark, title: bookmark.title,
                                     subtitle: bookmark.urlString,
                                     urlString: bookmark.urlString))
            if result.count >= 5 { return result }
        }
        // History/recent matches obey 显示最近搜索 (and never appear
        // in private tabs); bookmarks and remote suggestions don't.
        guard store.settings.showRecentSearches, tab?.isPrivate != true
        else { return result }
        for entry in store.history
        where entry.title.localizedCaseInsensitiveContains(query)
            || entry.urlString.localizedCaseInsensitiveContains(query) {
            guard seen.insert(entry.urlString).inserted else { continue }
            result.append(Suggestion(kind: .history, title: entry.title,
                                     subtitle: entry.urlString,
                                     urlString: entry.urlString))
            if result.count >= 5 { return result }
        }
        return result
    }

    static func parseSuggestions(_ data: Data, engine: SearchEngine) -> [String] {
        switch engine {
        case .google, .bing, .duckduckgo:
            if let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                // ["query", ["suggestion", …], …]
                if array.count > 1, let list = array[1] as? [String] {
                    return list
                }
                // [{"phrase": "…"}, …]
                return array.compactMap { ($0 as? [String: Any])?["phrase"] as? String }
            }
            return []
        case .baidu:
            // {"q":"…","s":["…", …]} possibly JSONP-wrapped.
            guard let text = String(data: data, encoding: .utf8),
                  let start = text.firstIndex(of: "{"),
                  let end = text.lastIndex(of: "}"),
                  let jsonData = String(text[start...end]).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
            else { return [] }
            if let list = object["s"] as? [String] { return list }
            if let groups = object["g"] as? [[String: Any]] {
                return groups.compactMap { $0["q"] as? String }
            }
            return []
        }
    }

    // MARK: - Bottom bar (Safari-style capsule)

    private var displayDomain: String {
        guard let tab, !tab.urlString.isEmpty,
              let host = URL(string: tab.urlString)?.host else {
            return String(localized: "Search or enter address")
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var bottomBar: some View {
        Group {
            if editingAddress {
                editingBar
            } else {
                browsingBar
            }
        }
        .padding(.horizontal, 10)
        // Extra room below the capsule for the loading bar that hangs
        // underneath it (see capsuleLoadingBar), so it never overlaps
        // the home indicator and the bar does not jump when loading starts.
        .padding(.bottom, 12)
        .padding(.top, 2)
    }

    /// Thin rounded loading bar on the capsule's bottommost edge line.
    /// It spans only the straight segment of that edge (parallel to the
    /// x-axis, between where the rounded corners begin): the capsule is
    /// 48pt tall, so its corner radius is 24pt and the bar is inset by
    /// that radius on both sides.
    private var capsuleLoadingBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(Color.blue)
                    .frame(width: geo.size.width
                           * min(max(tab?.progress ?? 0, 0), 1))
            }
        }
        .frame(height: 3)
        .padding(.horizontal, 24)
        .opacity(tab?.isLoading == true ? 1 : 0)
        .animation(.linear(duration: 0.2), value: tab?.progress)
        .allowsHitTesting(false)
    }

    /// Back | capsule (menu · domain · mic) | tabs. Reload is
    /// pull-to-refresh on the page, like Safari. Swipe the capsule
    /// sideways to switch tabs, like Safari.
    private var browsingBar: some View {
        HStack(spacing: 10) {
            Button {
                store.selectedWebView?.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .glassCapsuleBackground()
            }
            .opacity((tab?.canGoBack ?? false) ? 1 : 0.35)
            .contextMenu {
                Button {
                    store.selectedWebView?.goForward()
                } label: { Label("Forward", systemImage: "chevron.right") }
                    .disabled(!(tab?.canGoForward ?? false))
                Button {
                    store.selectedWebView?.reload()
                } label: { Label("Reload", systemImage: "arrow.clockwise") }
            }

            HStack(spacing: 4) {
                Button {
                    // Tapping the anchor while the popover is up
                    // dismisses it natively; don't re-present.
                    guard Date().timeIntervalSince(menuDismissedAt) > 0.35
                    else { return }
                    showAddBookmarkTo = false
                    showMenu = true
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("More"))
                // Safari page menu: UIKit popover anchored to this
                // button with NO arrow (SwiftUI's arrowEdge: nil
                // still draws the tail on iPhone).
                .background {
                    ArrowlessPopoverPresenter(isPresented: $showMenu) {
                        pageMenu
                    }
                }
                .onChange(of: showMenu) { _, isPresented in
                    if !isPresented { menuDismissedAt = Date() }
                }

                Button {
                    beginEditingAddress()
                } label: {
                    HStack(spacing: 5) {
                        if tab?.isPrivate == true {
                            Image(systemName: "eyeglasses")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if !(tab?.urlString.isEmpty ?? true) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(displayDomain)
                            .lineLimit(1)
                            .foregroundStyle(
                                (tab?.urlString.isEmpty ?? true) ? .secondary : .primary)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                micButton
            }
            .padding(.horizontal, 6)
            .frame(height: 48)
            .glassCapsuleBackground()
            .overlay(alignment: .bottom) {
                capsuleLoadingBar.offset(y: 1.5)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 48)
                    .onEnded { value in
                        guard abs(value.translation.width) > abs(value.translation.height) * 1.5
                        else { return }
                        store.selectAdjacentTab(offset: value.translation.width < 0 ? 1 : -1)
                    }
            )

            Button {
                showTabs = true
            } label: {
                Image(systemName: "square.on.square")
                    .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
                .glassCapsuleBackground()
            }
            .accessibilityLabel(Text("Tabs"))
        }
    }

    /// Editing: full URL in the capsule plus Cancel, like Safari.
    private var editingBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Search or enter address", text: $addressText)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        editingAddress = false
                        suggestions = []
                        store.load(input: addressText)
                    }
                if !addressText.isEmpty {
                    Button {
                        addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                micButton
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .glassCapsuleBackground()
            .overlay(alignment: .bottom) {
                capsuleLoadingBar.offset(y: 1.5)
            }

            Button("Cancel") {
                voiceSearch.cancel()
                editingAddress = false
                addressFocused = false
                suggestions = []
                syncAddress()
            }
        }
    }


    /// Safari capsule mic (SF Symbol): tap to dictate a search,
    /// tap again to finish. While listening it fills and turns red.
    private var micButton: some View {
        Button {
            if voiceSearch.isListening {
                voiceSearch.toggle()
            } else {
                // Dictation lands in the editing capsule, like Safari.
                if !editingAddress {
                    addressText = ""
                    editingAddress = true
                    suggestions = []
                }
                voiceSearch.start()
            }
        } label: {
            Image(systemName: voiceSearch.isListening ? "mic.fill" : "mic")
                .font(.body.weight(.medium))
                .foregroundStyle(voiceSearch.isListening ? Color.red : Color.primary)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
                .symbolEffect(.pulse, isActive: voiceSearch.isListening)
        }
        .accessibilityLabel(Text("Voice Search"))
    }

    private func wireVoiceSearch() {
        voiceSearch.onTranscript = { text in
            addressText = text
        }
        voiceSearch.onFinal = { text in
            guard !text.isEmpty else {
                // Nothing heard: stay in the field for typing.
                addressFocused = true
                return
            }
            addressText = text
            editingAddress = false
            addressFocused = false
            suggestions = []
            store.load(input: text)
        }
        voiceSearch.onUnavailable = {
            // No permission / no recognizer for this locale:
            // fall back to typing in the focused field.
            store.showToast(String(localized:
                "Voice search is unavailable. Check microphone and speech recognition permissions in Settings."))
            addressFocused = true
        }
    }

    private func beginEditingAddress() {
        addressText = tab?.urlString ?? ""
        editingAddress = true
        suggestions = []
        if addressText.isEmpty {
            updateSuggestions(for: "")
        }
        DispatchQueue.main.async {
            addressFocused = true
            // Select the whole URL so typing replaces it, like Safari.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
            }
        }
    }

    // MARK: - Page menu (native popover, Safari-style)
    //
    // Presented as a SwiftUI .popover anchored to the capsule's
    // menu button (compact adaptation forced to .popover, so iPhone
    // gets the compact card, not a sheet), containing a native List
    // with grouped Sections. Icon+label rows, scrollable when the
    // full page menu exceeds the popover height. On the start page
    // page-specific items are hidden outright, never greyed out.

    /// Host of the current page, nil on the start page.
    private var pageHost: String? {
        guard let tab, !tab.urlString.isEmpty,
              let url = URL(string: tab.urlString),
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return url.host
    }

    private var pageMenu: some View {
        let host = pageHost
        let hasPage = host != nil
        let blockingOn = host.map {
            store.contentBlockingEnabled(forHost: $0)
        } ?? store.settings.adBlockEnabled
        return List {
            if hasPage {
                Section {
                    menuRow("Translate Website…", icon: "character.bubble") {
                        aiAutoTranslate = true
                        showAI = true
                    }
                    menuRow("Share", icon: "square.and.arrow.up") {
                        showShare = true
                    }
                    menuRow(store.isBookmarked(tab?.urlString ?? "")
                                ? "Remove Bookmark" : "Add to Bookmarks",
                            icon: "bookmark") {
                        store.toggleBookmarkForSelected()
                    }
                    DisclosureGroup(isExpanded: $showAddBookmarkTo) {
                        menuRow("Desktop", icon: "house", indented: true) {
                            // iOS gives apps no API to pin a web page
                            // to the Home Screen; the native share
                            // sheet is the route.
                            showShare = true
                            store.showToast(String(localized: "Choose Add to Home Screen in the share sheet"))
                        }
                        menuRow("Quick Dial", icon: "square.grid.2x2",
                                indented: true) {
                            store.addPageToQuickDial()
                        }
                        menuRow("Bookmarks", icon: "bookmark",
                                indented: true) {
                            if !store.isBookmarked(tab?.urlString ?? "") {
                                store.toggleBookmarkForSelected()
                            } else {
                                store.showToast(String(localized: "Bookmark added"))
                            }
                        }
                    } label: {
                        menuRowLabel("Add Bookmark to…",
                                     icon: "plus.square.on.square")
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 7, leading: 20,
                                              bottom: 7, trailing: 20))
                    .listRowBackground(Color.clear)
                    menuRow("Find in Page", icon: "magnifyingglass") {
                        showFind = true
                    }
                    pageZoomRow
                    menuRow(blockingOn
                                ? "Turn Off Content Blockers"
                                : "Turn On Content Blockers",
                            icon: blockingOn ? "shield" : "shield.slash") {
                        guard let host else { return }
                        store.setContentBlockingEnabled(!blockingOn,
                                                        forHost: host)
                        store.selectedWebView?.reload()
                    }
                    menuRow("Hide Distracting Items", icon: "eye.slash") {
                        startHideDistractingItems()
                    }
                }
            }
            Section {
                menuRow("Bookmarks", icon: "bookmark.fill") {
                    showBookmarks = true
                }
                menuRow("History", icon: "clock") { showHistory = true }
                menuRow("Downloads", icon: "arrow.down.circle") {
                    showDownloads = true
                }
            }
            Section {
                if hasPage {
                    menuRow(tab?.desktopMode == true
                                ? "Mobile Site" : "Desktop Site",
                            icon: tab?.desktopMode == true
                                ? "iphone" : "desktopcomputer") {
                        toggleDesktopMode()
                    }
                    menuRow("Website Settings", icon: "globe") {
                        showSiteSettings = true
                    }
                    menuRow("Download Page", icon: "arrow.down.to.line") {
                        downloadCurrentPage()
                    }
                    if store.settings.autofillCards, !vault.cards.isEmpty {
                        menuRow("Fill Card", icon: "creditcard") {
                            showFillCard = true
                        }
                    }
                    if store.settings.autofillAddresses,
                       !vault.addresses.isEmpty {
                        menuRow("Fill Address",
                                icon: "person.text.rectangle") {
                            showFillAddress = true
                        }
                    }
                }
                menuRow("Userscripts", icon: "curlybraces") {
                    showUserscripts = true
                }
                if hasPage {
                    menuRow("AI", icon: "sparkles") {
                        aiAutoTranslate = false
                        showAI = true
                    }
                }
            }
            Section {
                menuRow("New Tab", icon: "plus") { store.addTab() }
                menuRow("Settings", icon: "gearshape") {
                    showSettings = true
                }
                menuRow("Close Tab", icon: "xmark") {
                    if let id = store.selectedTabID {
                        store.closeTab(id)
                    }
                }
            }
        }
        .listStyle(.plain)
        .listRowSeparator(.hidden)
        .listSectionSeparator(.hidden)
        .scrollContentBackground(.hidden)
        .tint(.primary)
        .frame(width: menuWidth, height: menuHeight(hasPage: hasPage))
        .animation(.easeInOut(duration: 0.2), value: showAddBookmarkTo)
    }

    /// Compact popover size: wide enough for the longest row,
    /// tall enough for the rows present, capped so it stays a
    /// popover card anchored at the bottom bar and the List
    /// scrolls for the rest.
    private var menuWidth: CGFloat {
        let screenWidth = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.bounds.width }
            .first ?? 390
        return min(280, screenWidth - 24)
    }

    private func menuHeight(hasPage: Bool) -> CGFloat {
        let screenHeight = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.bounds.height }
            .first ?? 800
        var rows = 7 // Bookmarks/History/Downloads/Userscripts + last group
        if hasPage {
            rows += 14 // page group (9) + Desktop/Website/Download/AI + 1
            if showAddBookmarkTo { rows += 3 }
            if store.settings.autofillCards, !vault.cards.isEmpty {
                rows += 1
            }
            if store.settings.autofillAddresses, !vault.addresses.isEmpty {
                rows += 1
            }
        }
        return min(screenHeight * 0.72, CGFloat(rows) * 46 + 24)
    }

    private func menuRowLabel(_ title: String, icon: String,
                              indented: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .frame(width: 26)
            Text(LocalizedStringKey(title))
            Spacer()
        }
        .padding(.leading, indented ? 40 : 0)
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
    }

    /// One menu row. Tapping dismisses the popover first, then runs
    /// the action after the dismissal so native sheets/alerts the
    /// action presents are not swallowed by the popover.
    private func menuRow(_ title: String, icon: String,
                         indented: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button {
            showMenu = false
            showAddBookmarkTo = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                action()
            }
        } label: {
            menuRowLabel(title, icon: icon, indented: indented)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 7, leading: 20,
                                  bottom: 7, trailing: 20))
        .listRowBackground(Color.clear)
    }

    /// 页面缩放： native Stepper over Safari's zoom steps, applied
    /// to the current tab's webView.pageZoom. The popover stays
    /// open while stepping; tapping the percentage resets to 100%.
    private var pageZoomRow: some View {
        let zoom = tab?.pageZoom ?? 1
        return HStack(spacing: 14) {
            Image(systemName: "textformat.size")
                .frame(width: 26)
            Text("Page Zoom")
            Spacer()
            Button {
                if let id = store.selectedTabID {
                    store.setPageZoom(1, for: id)
                }
            } label: {
                Text("\(Int((zoom * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            Stepper {
                EmptyView()
            } onIncrement: {
                stepPageZoom(by: 1)
            } onDecrement: {
                stepPageZoom(by: -1)
            }
            .labelsHidden()
            .fixedSize()
        }
        .foregroundStyle(.primary)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 7, leading: 20,
                                  bottom: 7, trailing: 20))
        .listRowBackground(Color.clear)
    }

    private func stepPageZoom(by offset: Int) {
        guard let tab else { return }
        let steps: [Double] = [0.5, 0.75, 0.85, 1, 1.15, 1.25,
                               1.5, 1.75, 2, 2.5, 3]
        let current = steps.indices.min {
            abs(steps[$0] - tab.pageZoom) < abs(steps[$1] - tab.pageZoom)
        } ?? 3
        let next = min(max(current + offset, 0), steps.count - 1)
        store.setPageZoom(steps[next], for: tab.id)
    }

    /// 隐藏干扰项目： inject the tap-to-hide element picker into
    /// the current page (see WebViewConfigurator). Picked selectors
    /// come back through the skylarkHideElement message handler
    /// and are stored per-host by the store.
    private func startHideDistractingItems() {
        store.selectedWebView?.evaluateJavaScript(
            WebViewConfigurator.hideDistractingItemsScript(
                tapText: String(localized: "Tap an item to hide it"),
                hideText: String(localized: "Hide"),
                cancelText: String(localized: "Cancel"),
                doneText: String(localized: "Done")),
            in: nil, in: .page) { _ in }
    }

    // MARK: - Fill card / address

    private var fillCardSheet: some View {
        NavigationStack {
            List(vault.cards) { card in
                Button {
                    showFillCard = false
                    fillCard(card)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "creditcard")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.name.isEmpty
                                 ? String(localized: "Card") : card.name)
                            Text("•••• \(card.last4)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Fill Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showFillCard = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var fillAddressSheet: some View {
        NavigationStack {
            List(vault.addresses) { address in
                Button {
                    showFillAddress = false
                    fillAddress(address)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.text.rectangle")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(address.name.isEmpty
                                 ? String(localized: "Address") : address.name)
                            Text([address.street, address.city]
                                .filter { !$0.isEmpty }
                                .joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("Fill Address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showFillAddress = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func fillCard(_ card: PaymentCard) {
        Task { @MainActor in
            // Card details only leave the vault after Face ID.
            guard await BiometricAuth.authenticate(
                reason: String(localized: "Fill this card on the page"))
            else { return }
            store.selectedWebView?.evaluateJavaScript(
                store.cardFillScript(card), completionHandler: nil)
            store.showToast(String(localized: "Card filled"))
        }
    }

    private func fillAddress(_ address: PostalAddress) {
        store.selectedWebView?.evaluateJavaScript(
            store.addressFillScript(address), completionHandler: nil)
        store.showToast(String(localized: "Address filled"))
    }

    private func permissionKindLabel(_ kind: String) -> String {
        switch kind {
        case "camera": return String(localized: "the camera")
        case "microphone": return String(localized: "the microphone")
        case "cameraAndMicrophone":
            return String(localized: "the camera and microphone")
        case "location", "geolocation":
            return String(localized: "your location")
        case "notifications": return String(localized: "notifications")
        case "autoplay": return String(localized: "autoplay")
        case "persistentStorage":
            return String(localized: "persistent storage")
        case "crossSiteCookies":
            return String(localized: "cross-site cookies")
        case "drm": return String(localized: "DRM-controlled content")
        case "deviceServices":
            return String(localized: "device apps and services")
        case "localNetwork":
            return String(localized: "local network devices")
        default: return kind
        }
    }

    // MARK: - Actions

    private func syncAddress() {
        addressText = tab?.urlString ?? ""
    }

    private func toggleDesktopMode() {
        guard let tab else { return }
        let newValue = !tab.desktopMode
        // Persist as a per-site override so the choice sticks for
        // this site (visible under Exception Websites).
        if let host = URL(string: tab.urlString)?.host {
            store.setDesktopOverride(host: host, desktop: newValue)
        }
        store.updateTab(tab.id) { $0.desktopMode = newValue }
        if let updated = store.tabs.first(where: { $0.id == tab.id }),
           let webView = store.webViews[tab.id] {
            WebViewConfigurator.apply(to: webView, tab: updated, store: store)
            webView.reload()
        }
    }

    private func findInPage(backwards: Bool) {
        guard let webView = store.selectedWebView, !findText.isEmpty else { return }
        let config = WKFindConfiguration()
        config.wraps = true
        config.backwards = backwards
        webView.find(findText, configuration: config) { result in
            Task { @MainActor in
                if !result.matchFound {
                    store.showToast(String(localized: "No matches"))
                }
            }
        }
    }

    private func downloadCurrentPage() {
        guard let webView = store.selectedWebView, let url = webView.url else { return }
        DownloadManager.shared.startFromWebView(webView, url: url)
    }
}

// MARK: - Tab overview (Safari-style grid)

struct TabsView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    /// Safari tab-group segment: private group vs the normal
    /// (Start Page) group. Starts on the selected tab's group.
    @State private var showingPrivate: Bool
    @State private var privateUnlocked = false

    init(store: BrowserStore) {
        self.store = store
        _showingPrivate = State(
            initialValue: store.selectedTab?.isPrivate ?? false)
    }

    private let columns = [GridItem(.flexible(), spacing: 18),
                           GridItem(.flexible(), spacing: 18)]

    private var visibleTabs: [BrowserTab] {
        store.tabs.filter { $0.isPrivate == showingPrivate }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                if visibleTabs.isEmpty {
                    ContentUnavailableView(
                        LocalizedStringKey(showingPrivate
                            ? "Private Browsing" : "Start Page"),
                        systemImage: showingPrivate
                            ? "eyeglasses" : "square.on.square")
                        .padding(.top, 120)
                } else if visibleTabs.count == 1, let tab = visibleTabs.first {
                    // Safari: a lone tab sits horizontally centered
                    // near the top, scaled up from grid size (not
                    // vertically centered).
                    HStack {
                        Spacer(minLength: 0)
                        tabCard(tab)
                            .containerRelativeFrame(.horizontal) { length, _ in
                                length * 0.66
                            }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 28)
                    .padding(.bottom, 84)
                } else {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(visibleTabs) { tab in
                            tabCard(tab)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 84)
                }
            }
            bottomBar
        }
        .background(Color(.systemGroupedBackground))
        .animation(.easeInOut(duration: 0.25), value: visibleTabs.count)
        .onAppear { store.refreshTabSnapshots() }
    }

    /// Safari tab-overview bottom bar: + circle, center capsule
    /// segment (Private Browsing | Start Page), blue check circle.
    private var bottomBar: some View {
        HStack(spacing: 14) {
            Button {
                addTabInCurrentGroup()
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .frame(width: 52, height: 52)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Tab")

            Picker("Tabs", selection: $showingPrivate) {
                Text("Private Browsing").tag(true)
                Text("Start Page").tag(false)
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: 300, minHeight: 48)
            .onChange(of: showingPrivate) { _, isPrivate in
                if isPrivate { unlockPrivateIfNeeded() }
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "checkmark")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.accentColor, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private func unlockPrivateIfNeeded() {
        guard store.settings.faceIDForPrivate, !privateUnlocked else {
            privateUnlocked = true
            return
        }
        Task { @MainActor in
            if await BiometricAuth.authenticate(
                reason: String(localized: "Open a private tab")) {
                privateUnlocked = true
            } else {
                showingPrivate = false
            }
        }
    }

    private func addTabInCurrentGroup() {
        guard showingPrivate else {
            store.addTab()
            dismiss()
            return
        }
        if store.settings.faceIDForPrivate, !privateUnlocked {
            Task { @MainActor in
                if await BiometricAuth.authenticate(
                    reason: String(localized: "Open a private tab")) {
                    privateUnlocked = true
                    store.addTab(private: true)
                    dismiss()
                }
            }
        } else {
            store.addTab(private: true)
            dismiss()
        }
    }

    /// Safari tab card: page preview with the close button at its
    /// top-right, favicon + title centered below.
    private func tabCard(_ tab: BrowserTab) -> some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                preview(tab)
                Button {
                    store.closeTab(tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.black.opacity(0.35), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(8)
                .accessibilityLabel("Close Tab")
            }
            HStack(spacing: 6) {
                favicon(tab)
                Text(tab.title.isEmpty
                     ? (tab.urlString.isEmpty
                        ? String(localized: "New Tab")
                        : (URL(string: tab.urlString)?.host ?? tab.urlString))
                     : tab.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectTab(tab.id)
            dismiss()
        }
        .contextMenu {
            Button {
                store.selectTab(tab.id)
                dismiss()
            } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            if !tab.urlString.isEmpty {
                Button {
                    UIPasteboard.general.string = tab.urlString
                } label: { Label("Copy Link", systemImage: "doc.on.doc") }
            }
            Button(role: .destructive) {
                store.closeTab(tab.id)
            } label: { Label("Close Tab", systemImage: "xmark") }
        }
    }

    /// Cached page snapshot; start-page tabs (and pages not yet
    /// captured) get a placeholder. Aspect matches the snapshot
    /// crop in BrowserStore.captureTabSnapshot (0.95).
    @ViewBuilder
    private func preview(_ tab: BrowserTab) -> some View {
        Group {
            if let snapshot = store.tabSnapshots[tab.id],
               !tab.urlString.isEmpty {
                Image(uiImage: snapshot)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(.secondarySystemGroupedBackground)
                    VStack(spacing: 10) {
                        Image(systemName: tab.urlString.isEmpty
                              ? (tab.isPrivate ? "eyeglasses" : "paperplane")
                              : "globe")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        if tab.urlString.isEmpty {
                            Text("Skylark")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(0.95, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
    }

    @ViewBuilder
    private func favicon(_ tab: BrowserTab) -> some View {
        if let url = faviconURL(tab) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFit()
                } else {
                    Image(systemName: tab.isPrivate ? "eyeglasses" : "globe")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            Image(systemName: tab.isPrivate ? "eyeglasses" : "globe")
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
        }
    }

    private func faviconURL(_ tab: BrowserTab) -> URL? {
        if let declared = tab.faviconURLString,
           let url = URL(string: declared),
           url.scheme == "http" || url.scheme == "https" {
            return url
        }
        guard let page = URL(string: tab.urlString),
              let scheme = page.scheme, let host = page.host else {
            return nil
        }
        return URL(string: "\(scheme)://\(host)/favicon.ico")
    }
}

/// Presents content in a UIKit popover with no arrow tail.
/// SwiftUI's `.popover(arrowEdge: nil)` still renders an arrow on
/// iPhone; `UIPopoverPresentationController` with
/// `permittedArrowDirections = []` truly has none, like Safari's
/// page menu. The representable's view is the anchor (placed in
/// `.background` of the menu button).
private struct ArrowlessPopoverPresenter<Content: View>: UIViewRepresentable {
    @Binding var isPresented: Bool
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ anchor: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(anchor: anchor)
    }

    final class Coordinator: NSObject, UIPopoverPresentationControllerDelegate {
        var parent: ArrowlessPopoverPresenter
        private var hosting: UIHostingController<Content>?
        private var presenting = false

        init(parent: ArrowlessPopoverPresenter) { self.parent = parent }

        func sync(anchor: UIView) {
            if parent.isPresented {
                if let hosting {
                    // Refresh content/size (e.g. submenu expansion).
                    hosting.rootView = parent.content()
                    hosting.preferredContentSize =
                        hosting.sizeThatFits(in: CGSize(width: 1000, height: 1000))
                } else if !presenting {
                    presenting = true
                    DispatchQueue.main.async { [weak self] in
                        self?.present(anchor: anchor)
                    }
                }
            } else if let hosting {
                self.hosting = nil
                hosting.dismiss(animated: true)
            }
        }

        private func present(anchor: UIView) {
            presenting = false
            guard parent.isPresented, hosting == nil,
                  let presenter = anchor.owningViewController else {
                if hosting == nil { parent.isPresented = false }
                return
            }
            let hosting = UIHostingController(rootView: parent.content())
            hosting.view.backgroundColor = .clear
            hosting.modalPresentationStyle = .popover
            hosting.preferredContentSize =
                hosting.sizeThatFits(in: CGSize(width: 1000, height: 1000))
            if let popover = hosting.popoverPresentationController {
                popover.sourceView = anchor
                popover.sourceRect = anchor.bounds
                popover.permittedArrowDirections = []
                popover.delegate = self
            }
            self.hosting = hosting
            presenter.present(hosting, animated: true)
        }

        func adaptivePresentationStyle(
            for controller: UIPresentationController
        ) -> UIModalPresentationStyle { .none }

        func popoverPresentationControllerDidDismissPopover(
            _ popoverPresentationController: UIPopoverPresentationController
        ) {
            hosting = nil
            parent.isPresented = false
        }
    }
}

private extension UIView {
    var owningViewController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let viewController = current as? UIViewController {
                return viewController
            }
            responder = current.next
        }
        return nil
    }
}
