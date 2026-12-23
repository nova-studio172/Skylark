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
    @State private var showHistory = false
    @State private var showBookmarks = false
    @State private var showDownloads = false
    @State private var showUserscripts = false
    @State private var showAI = false
    @State private var showFind = false
    @State private var findText = ""
    @FocusState private var addressFocused: Bool

    private var tab: BrowserTab? { store.selectedTab }

    struct Suggestion: Identifiable, Equatable {
        enum Kind { case history, bookmark, search }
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
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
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
                            .padding(.bottom, 12)
                    }
                    .transition(.opacity)
                }
            }
            if editingAddress, !suggestions.isEmpty {
                suggestionList
            }
            if showFind {
                findBar
            }
            bottomBar
        }
        .animation(.easeInOut(duration: 0.2), value: store.toast)
        .onChange(of: store.selectedTabID) { _, _ in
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
        .sheet(isPresented: $showMenu) { menuSheet }
        .sheet(isPresented: $showShare) {
            if let url = URL(string: tab?.urlString ?? "") {
                ShareSheet(items: [url])
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .sheet(isPresented: $showHistory) { HistoryView(store: store) }
        .sheet(isPresented: $showBookmarks) { BookmarksView(store: store) }
        .sheet(isPresented: $showDownloads) { DownloadsView(store: store) }
        .sheet(isPresented: $showUserscripts) { UserscriptsView(store: store) }
        .sheet(isPresented: $showAI) { AIPanelView(store: store) }
    }

    // MARK: - Start page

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
            if !store.bookmarks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(store.bookmarks.prefix(12)) { bookmark in
                            Button {
                                store.load(input: bookmark.urlString)
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "globe")
                                        .font(.title3)
                                        .frame(width: 52, height: 52)
                                        .glassTileBackground()
                                    Text(bookmark.title)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .frame(width: 64)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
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
            suggestions = []
            return
        }
        let local = localMatches(for: query)
        suggestions = local
        // Remote suggestions only for search terms, never in private tabs,
        // and only when the user left suggestions on.
        guard store.settings.searchSuggestionsEnabled,
              tab?.isPrivate != true,
              isSearchTerm(query) else { return }
        let engine = store.settings.searchEngine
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
        VStack(spacing: 4) {
            if let tab, tab.isLoading {
                ProgressView(value: tab.progress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 18)
            }
            if editingAddress {
                editingBar
            } else {
                browsingBar
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .padding(.top, 2)
    }

    /// Back | capsule (menu · domain · reload) | tabs. Swipe the capsule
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
                    showMenu = true
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("More"))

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

                if tab?.isLoading == true {
                    Button {
                        store.selectedWebView?.stopLoading()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                } else {
                    Button {
                        store.selectedWebView?.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .disabled(tab?.urlString.isEmpty ?? true)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 48)
            .glassCapsuleBackground()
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
                ZStack {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(lineWidth: 1.8)
                        .frame(width: 24, height: 24)
                    Text("\(store.tabs.count)")
                        .font(.caption2.bold())
                }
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
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .glassCapsuleBackground()

            Button("Cancel") {
                editingAddress = false
                addressFocused = false
                suggestions = []
                syncAddress()
            }
        }
    }

    private func beginEditingAddress() {
        addressText = tab?.urlString ?? ""
        editingAddress = true
        suggestions = []
        DispatchQueue.main.async {
            addressFocused = true
            // Select the whole URL so typing replaces it, like Safari.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
            }
        }
    }

    // MARK: - Menu sheet (all items visible, no scrolling)

    private var menuSheet: some View {
        let items: [MenuItem] = [
            MenuItem(title: "Share", icon: "square.and.arrow.up",
                     enabled: !(tab?.urlString.isEmpty ?? true)) {
                showShare = true
            },
            MenuItem(title: store.isBookmarked(tab?.urlString ?? "")
                        ? "Remove Bookmark" : "Add Bookmark",
                     icon: "bookmark",
                     enabled: !(tab?.urlString.isEmpty ?? true)) {
                store.toggleBookmarkForSelected()
            },
            MenuItem(title: "Bookmarks", icon: "bookmark.fill") { showBookmarks = true },
            MenuItem(title: "History", icon: "clock") { showHistory = true },
            MenuItem(title: "Downloads", icon: "arrow.down.circle") { showDownloads = true },
            MenuItem(title: "Find in Page", icon: "magnifyingglass") { showFind = true },
            MenuItem(title: tab?.desktopMode == true ? "Mobile Site" : "Desktop Site",
                     icon: "desktopcomputer") { toggleDesktopMode() },
            MenuItem(title: "Reload", icon: "arrow.clockwise",
                     enabled: !(tab?.urlString.isEmpty ?? true)) {
                store.selectedWebView?.reload()
            },
            MenuItem(title: "Forward", icon: "chevron.right",
                     enabled: tab?.canGoForward ?? false) {
                store.selectedWebView?.goForward()
            },
            MenuItem(title: "Download Page", icon: "arrow.down.to.line",
                     enabled: !(tab?.urlString.isEmpty ?? true)) {
                downloadCurrentPage()
            },
            MenuItem(title: "Userscripts", icon: "curlybraces") { showUserscripts = true },
            MenuItem(title: "AI", icon: "sparkles") { showAI = true },
            MenuItem(title: "New Tab", icon: "plus") { store.addTab() },
            MenuItem(title: "New Private Tab", icon: "eyeglasses") {
                store.addTab(private: true)
            },
            MenuItem(title: "Settings", icon: "gearshape") { showSettings = true },
            MenuItem(title: "Close Tab", icon: "xmark") {
                if let id = store.selectedTabID { store.closeTab(id) }
            },
        ]
        return VStack(spacing: 14) {
            Capsule()
                .fill(.tertiary)
                .frame(width: 40, height: 5)
                .padding(.top, 8)
            if let tab, !tab.urlString.isEmpty {
                VStack(spacing: 2) {
                    Text(tab.title.isEmpty ? displayDomain : tab.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(displayDomain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal)
            }
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                spacing: 14
            ) {
                ForEach(items) { item in
                    Button {
                        showMenu = false
                        // Let the sheet dismiss before presenting another.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            item.action()
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: item.icon)
                                .font(.title3)
                                .frame(width: 52, height: 52)
                                .glassTileBackground()
                            Text(LocalizedStringKey(item.title))
                                .font(.caption2)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .frame(height: 28, alignment: .top)
                        }
                        .frame(maxWidth: .infinity)
                        .opacity(item.enabled ? 1 : 0.35)
                    }
                    .buttonStyle(.plain)
                    .disabled(!item.enabled)
                }
            }
            .padding(.horizontal, 16)
            Spacer(minLength: 0)
        }
        // Tall fixed detent: the whole grid fits without scrolling.
        .presentationDetents([.height(560)])
        .presentationDragIndicator(.hidden)
    }

    struct MenuItem: Identifiable {
        let title: String
        let icon: String
        var enabled: Bool = true
        let action: () -> Void
        var id: String { title + icon }
    }

    // MARK: - Actions

    private func syncAddress() {
        addressText = tab?.urlString ?? ""
    }

    private func toggleDesktopMode() {
        guard let tab else { return }
        store.updateTab(tab.id) { $0.desktopMode.toggle() }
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

    private let columns = [GridItem(.flexible(), spacing: 14),
                           GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(store.tabs) { tab in
                        tabCard(tab)
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("New Tab") { store.addTab(); dismiss() }
                        Button("New Private Tab") { store.addTab(private: true); dismiss() }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }

    private func tabCard(_ tab: BrowserTab) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: tab.isPrivate ? "eyeglasses" : "globe")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Spacer()
                Button {
                    store.closeTab(tab.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 24)
            Text(tab.title.isEmpty
                 ? (tab.urlString.isEmpty ? String(localized: "New Tab") : tab.urlString)
                 : tab.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            Text(URL(string: tab.urlString)?.host ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(height: 150, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(tab.id == store.selectedTabID ? Color.accentColor : .clear,
                        lineWidth: 2.5)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectedTabID = tab.id
            dismiss()
        }
        .contextMenu {
            Button {
                store.selectedTabID = tab.id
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
}
