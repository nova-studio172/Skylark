import Foundation
import Security

struct BrowserTab: Identifiable, Equatable {
    let id = UUID()
    var urlString: String = ""
    var title: String = ""
    /// Page-declared favicon (link rel=icon), captured on
    /// navigation finish for the tab overview. Nil falls back to
    /// /favicon.ico on the host.
    var faviconURLString: String? = nil
    var isPrivate: Bool = false
    var desktopMode: Bool = false
    /// Per-tab page zoom (1 = 100%), applied to the tab's
    /// WKWebView.pageZoom from the page menu's zoom stepper.
    var pageZoom: Double = 1
    var progress: Double = 0
    var isLoading: Bool = false
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var lastUsedAt: Date = Date()
}

struct Bookmark: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    /// Folder path such as "Reading/Tech"; nil = root. Optional so
    /// bookmarks persisted before folders existed still decode.
    var folder: String? = nil
    var dateAdded: Date? = nil
    /// Shown on the start page quick dial. Ordinary bookmarks are not.
    var quickDial: Bool? = nil
    var readingList: Bool? = nil
}

struct HistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    var date: Date
    var visitCount: Int? = nil
}

struct DownloadItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var fileName: String
    var filePath: String
    var sourceURL: String
    var date: Date
    var isFinished: Bool = false
    var failed: Bool = false
    // Background-download state. All optional so items persisted by older
    // versions still decode.
    /// "downloading" | "paused" | "finished" | "failed" | "cancelled"
    var state: String?
    /// 0...1, nil when total size is unknown.
    var progress: Double?
    var bytesWritten: Int64?
    var totalBytes: Int64?
    var speedBytesPerSecond: Double?
    var etaSeconds: Double?
    /// URLSession resume data for pause/resume across relaunches.
    var resumeData: Data?
    /// Segmented-download state; nil = single-stream.
    var segments: [DownloadSegment]?
    /// Original request headers (Cookie/User-Agent/Referer) kept so segment
    /// retries and resumes after relaunch can re-issue Range requests.
    var requestHeaders: [String: String]?

    var effectiveState: String {
        if let state { return state }
        if failed { return "failed" }
        return isFinished ? "finished" : "downloading"
    }
}

struct DownloadSegment: Codable, Equatable {
    var index: Int
    var start: Int64
    var end: Int64            // inclusive
    var bytesWritten: Int64 = 0
    /// "pending" | "downloading" | "paused" | "finished" | "failed"
    var state: String = "pending"
    var resumeData: Data?

    var length: Int64 { end - start + 1 }
    var isFinished: Bool { state == "finished" }
}

struct Userscript: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var match: String          // host substring, or "*" for all sites
    var code: String
    var runAtStart: Bool = false
    var enabled: Bool = true
    // Metadata from an installed script's ==UserScript== block.
    // All optional so scripts saved before install support decode.
    var version: String? = nil
    var author: String? = nil
    var scriptDescription: String? = nil
    var iconURL: String? = nil
    /// The *.user.js URL the script was installed from.
    var sourceURL: String? = nil
    /// @match / @include glob patterns; empty/nil = use `match`.
    var matches: [String]? = nil
}

/// A fetched *.user.js waiting for the install sheet's decision.
struct PendingUserscriptInstall: Identifiable, Equatable {
    let id = UUID()
    var script: Userscript
    /// True when installing replaces an existing script (same
    /// source URL or same name) instead of adding a new one.
    var isUpdate: Bool = false
}

/// Parses the ==UserScript== metadata block of a userscript
/// (Greasy Fork / OpenUserJS / raw *.user.js files).
enum UserscriptParser {
    /// Main-frame navigations to these URLs open the install
    /// sheet instead of rendering the script as a page. The query
    /// string is ignored (update checks append ?version=…).
    static func isUserscriptURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return false }
        return url.path.lowercased().hasSuffix(".user.js")
    }

    static func parse(code: String, sourceURL: URL) -> Userscript {
        var fields: [String: [String]] = [:]
        var inBlock = false
        for rawLine in code.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("==UserScript==") { inBlock = true; continue }
            if line.contains("==/UserScript==") { break }
            guard inBlock, line.hasPrefix("//") else { continue }
            let body = line.dropFirst(2)
                .trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@") else { continue }
            let parts = body.dropFirst().split(
                separator: " ", maxSplits: 1,
                omittingEmptySubsequences: true)
            guard let key = parts.first else { continue }
            let value = parts.count > 1
                ? String(parts[1]).trimmingCharacters(in: .whitespaces)
                : ""
            fields[String(key).lowercased(), default: []].append(value)
        }
        // Prefer Simplified Chinese localizations (@name:zh-cn …),
        // then the unlocalized key.
        func localized(_ key: String) -> String? {
            for suffix in [":zh-hans", ":zh-cn", ":zh"] {
                if let value = fields[key + suffix]?.first,
                   !value.isEmpty { return value }
            }
            return fields[key]?.first.flatMap { $0.isEmpty ? nil : $0 }
        }
        let fileName = sourceURL.lastPathComponent
            .replacingOccurrences(of: ".user.js", with: "",
                                  options: [.caseInsensitive, .anchored,
                                            .backwards])
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        let name = localized("name")
            ?? (fileName.isEmpty ? (sourceURL.host ?? "Userscript")
                                 : fileName)
        let matches = (fields["match"] ?? []) + (fields["include"] ?? [])
        let icon = localized("icon") ?? localized("iconurl")
            ?? localized("defaulticon")
        let runAt = (fields["run-at"]?.first ?? "").lowercased()
        return Userscript(
            name: name,
            match: Self.legacyMatch(from: matches),
            code: code,
            runAtStart: runAt == "document-start",
            enabled: true,
            version: localized("version"),
            author: localized("author"),
            scriptDescription: localized("description"),
            iconURL: icon.flatMap { $0.isEmpty ? nil : $0 },
            sourceURL: sourceURL.absoluteString,
            matches: matches.isEmpty ? nil : matches)
    }

    /// Host substring for the legacy `match` field (used when a
    /// script has no @match patterns, and shown in the list).
    private static func legacyMatch(from patterns: [String]) -> String {
        for pattern in patterns {
            // scheme://host/path — keep the host, drop a leading *.
            let afterScheme = pattern.components(separatedBy: "://")
                .last ?? pattern
            let host = afterScheme.components(separatedBy: "/").first ?? ""
            let trimmed = host.hasPrefix("*.") ? String(host.dropFirst(2))
                : host
            if !trimmed.isEmpty, trimmed != "*" { return trimmed }
        }
        return "*"
    }
}

enum SearchEngine: String, CaseIterable, Identifiable {
    case google, bing, duckduckgo, baidu
    var id: String { rawValue }
    var label: String {
        switch self {
        case .google: return "Google"
        case .bing: return "Bing"
        case .duckduckgo: return "DuckDuckGo"
        case .baidu: return "Baidu"
        }
    }
    func suggestionsURL(_ query: String) -> URL? {
        var components: URLComponents?
        switch self {
        case .google:
            components = URLComponents(string: "https://suggestqueries.google.com/complete/search")
            components?.queryItems = [URLQueryItem(name: "client", value: "firefox"),
                                      URLQueryItem(name: "q", value: query)]
        case .bing:
            components = URLComponents(string: "https://api.bing.com/osjson.aspx")
            components?.queryItems = [URLQueryItem(name: "query", value: query)]
        case .duckduckgo:
            components = URLComponents(string: "https://duckduckgo.com/ac/")
            components?.queryItems = [URLQueryItem(name: "q", value: query),
                                      URLQueryItem(name: "type", value: "list")]
        case .baidu:
            components = URLComponents(string: "https://suggestion.baidu.com/su")
            components?.queryItems = [URLQueryItem(name: "wd", value: query),
                                      URLQueryItem(name: "json", value: "1")]
        }
        return components?.url
    }

    func searchURL(_ query: String) -> URL {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch self {
        case .google: return URL(string: "https://www.google.com/search?q=\(q)")!
        case .bing: return URL(string: "https://www.bing.com/search?q=\(q)")!
        case .duckduckgo: return URL(string: "https://duckduckgo.com/?q=\(q)")!
        case .baidu: return URL(string: "https://www.baidu.com/s?wd=\(q)")!
        }
    }
}

enum UAPreset: String, CaseIterable, Identifiable {
    case system, safariIOS, safariMac, chromeDesktop, chromeAndroid, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System Default"
        case .safariIOS: return "Safari (iOS)"
        case .safariMac: return "Safari (macOS)"
        case .chromeDesktop: return "Chrome (Desktop)"
        case .chromeAndroid: return "Chrome (Android)"
        case .custom: return "Custom"
        }
    }
    var userAgent: String? {
        switch self {
        case .system: return nil
        case .safariIOS:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        case .safariMac:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        case .chromeDesktop:
            return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
        case .chromeAndroid:
            return "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"
        case .custom: return nil
        }
    }
}

final class Settings: ObservableObject {
    @Published var searchEngine: SearchEngine { didSet { store("searchEngine", searchEngine.rawValue) } }
    @Published var uaPreset: UAPreset { didSet { store("uaPreset", uaPreset.rawValue) } }
    @Published var customUA: String { didSet { store("customUA", customUA) } }
    @Published var disableWebRTC: Bool { didSet { store("disableWebRTC", disableWebRTC) } }
    @Published var blockAppRedirects: Bool { didSet { store("blockAppRedirects", blockAppRedirects) } }
    @Published var adBlockEnabled: Bool { didSet { store("adBlockEnabled", adBlockEnabled) } }
    @Published var cosmeticFilteringEnabled: Bool { didSet { store("cosmeticFilteringEnabled", cosmeticFilteringEnabled) } }
    @Published var searchSuggestionsEnabled: Bool { didSet { store("searchSuggestionsEnabled", searchSuggestionsEnabled) } }
    @Published var filterUpdateURL: String { didSet { store("filterUpdateURL", filterUpdateURL) } }
    @Published var aiBaseURL: String { didSet { store("aiBaseURL", aiBaseURL) } }
    @Published var aiModel: String { didSet { store("aiModel", aiModel) } }
    @Published var segmentedDownloadsEnabled: Bool { didSet { store("segmentedDownloadsEnabled", segmentedDownloadsEnabled) } }
    @Published var downloadConnections: Int { didSet { store("downloadConnections", downloadConnections) } }
    @Published var privateSearchEngine: SearchEngine { didSet { store("privateSearchEngine", privateSearchEngine.rawValue) } }
    @Published var privateUsesSameEngine: Bool { didSet { store("privateUsesSameEngine", privateUsesSameEngine) } }
    @Published var showRecentSearches: Bool { didSet { store("showRecentSearches", showRecentSearches) } }
    @Published var preloadTopResult: Bool { didSet { store("preloadTopResult", preloadTopResult) } }
    @Published var quickDialOnStart: Bool { didSet { store("quickDialOnStart", quickDialOnStart) } }
    @Published var downloadLocation: String { didSet { store("downloadLocation", downloadLocation) } }
    @Published var closeTabsAfter: String { didSet { store("closeTabsAfter", closeTabsAfter) } }
    @Published var blockPopups: Bool { didSet { store("blockPopups", blockPopups) } }
    @Published var blockSearchAds: Bool { didSet { store("blockSearchAds", blockSearchAds) } }
    @Published var phishingProtection: Bool { didSet { store("phishingProtection", phishingProtection) } }
    @Published var adCategoryEnabled: Bool { didSet { store("adCategoryEnabled", adCategoryEnabled) } }
    @Published var privacyCategoryEnabled: Bool { didSet { store("privacyCategoryEnabled", privacyCategoryEnabled) } }
    @Published var securityCategoryEnabled: Bool { didSet { store("securityCategoryEnabled", securityCategoryEnabled) } }
    @Published var blockTrackers: Bool { didSet { store("blockTrackers", blockTrackers) } }
    @Published var stripTrackingParams: Bool { didSet { store("stripTrackingParams", stripTrackingParams) } }
    @Published var blockFingerprinting: Bool { didSet { store("blockFingerprinting", blockFingerprinting) } }
    @Published var hideSearchQueries: Bool { didSet { store("hideSearchQueries", hideSearchQueries) } }
    @Published var askNotToTrack: Bool { didSet { store("askNotToTrack", askNotToTrack) } }
    @Published var languageFilters: [String] { didSet { store("languageFilters", languageFilters) } }
    @Published var preventCrossSiteTracking: Bool { didSet { store("preventCrossSiteTracking", preventCrossSiteTracking) } }
    @Published var faceIDForPrivate: Bool { didSet { store("faceIDForPrivate", faceIDForPrivate) } }
    @Published var secureDNSMode: String { didSet { store("secureDNSMode", secureDNSMode) } }
    @Published var secureDNSProvider: String { didSet { store("secureDNSProvider", secureDNSProvider) } }
    @Published var doNotTrack: Bool { didSet { store("doNotTrack", doNotTrack) } }
    @Published var autofillCards: Bool { didSet { store("autofillCards", autofillCards) } }
    @Published var autofillAddresses: Bool { didSet { store("autofillAddresses", autofillAddresses) } }
    @Published var savePasswords: Bool { didSet { store("savePasswords", savePasswords) } }
    @Published var alwaysRequestDesktop: Bool { didSet { store("alwaysRequestDesktop", alwaysRequestDesktop) } }

    private let defaults = UserDefaults.standard
    private var loading = true

    init() {
        searchEngine = SearchEngine(rawValue: defaults.string(forKey: "searchEngine") ?? "") ?? .google
        uaPreset = UAPreset(rawValue: defaults.string(forKey: "uaPreset") ?? "") ?? .system
        customUA = defaults.string(forKey: "customUA") ?? ""
        disableWebRTC = defaults.bool(forKey: "disableWebRTC")
        blockAppRedirects = defaults.object(forKey: "blockAppRedirects") as? Bool ?? true
        adBlockEnabled = defaults.object(forKey: "adBlockEnabled") as? Bool ?? true
        cosmeticFilteringEnabled = defaults.object(forKey: "cosmeticFilteringEnabled") as? Bool ?? true
        searchSuggestionsEnabled = defaults.object(forKey: "searchSuggestionsEnabled") as? Bool ?? true
        filterUpdateURL = defaults.string(forKey: "filterUpdateURL")
            ?? "https://filters.adtidy.org/extension/chromium/filters/2.txt"
        aiBaseURL = defaults.string(forKey: "aiBaseURL") ?? "https://api.openai.com/v1"
        aiModel = defaults.string(forKey: "aiModel") ?? "gpt-4o-mini"
        segmentedDownloadsEnabled = defaults.object(forKey: "segmentedDownloadsEnabled") as? Bool ?? true
        downloadConnections = min(16, max(1, defaults.object(forKey: "downloadConnections") as? Int ?? 4))
        privateSearchEngine = SearchEngine(rawValue: defaults.string(forKey: "privateSearchEngine") ?? "") ?? .duckduckgo
        privateUsesSameEngine = defaults.object(forKey: "privateUsesSameEngine") as? Bool ?? true
        showRecentSearches = defaults.object(forKey: "showRecentSearches") as? Bool ?? true
        preloadTopResult = defaults.bool(forKey: "preloadTopResult")
        quickDialOnStart = defaults.object(forKey: "quickDialOnStart") as? Bool ?? true
        downloadLocation = defaults.string(forKey: "downloadLocation") ?? "downloads"
        closeTabsAfter = defaults.string(forKey: "closeTabsAfter") ?? "manual"
        blockPopups = defaults.object(forKey: "blockPopups") as? Bool ?? true
        blockSearchAds = defaults.object(forKey: "blockSearchAds") as? Bool ?? true
        phishingProtection = defaults.object(forKey: "phishingProtection") as? Bool ?? true
        adCategoryEnabled = defaults.object(forKey: "adCategoryEnabled") as? Bool ?? true
        privacyCategoryEnabled = defaults.object(forKey: "privacyCategoryEnabled") as? Bool ?? true
        securityCategoryEnabled = defaults.object(forKey: "securityCategoryEnabled") as? Bool ?? true
        blockTrackers = defaults.object(forKey: "blockTrackers") as? Bool ?? true
        stripTrackingParams = defaults.object(forKey: "stripTrackingParams") as? Bool ?? true
        blockFingerprinting = defaults.bool(forKey: "blockFingerprinting")
        hideSearchQueries = defaults.bool(forKey: "hideSearchQueries")
        askNotToTrack = defaults.bool(forKey: "askNotToTrack")
        languageFilters = defaults.stringArray(forKey: "languageFilters") ?? []
        preventCrossSiteTracking = defaults.object(forKey: "preventCrossSiteTracking") as? Bool ?? true
        faceIDForPrivate = defaults.bool(forKey: "faceIDForPrivate")
        secureDNSMode = defaults.string(forKey: "secureDNSMode") ?? "system"
        secureDNSProvider = defaults.string(forKey: "secureDNSProvider") ?? "https://dns.adguard-dns.com/dns-query"
        doNotTrack = defaults.bool(forKey: "doNotTrack")
        autofillCards = defaults.object(forKey: "autofillCards") as? Bool ?? true
        autofillAddresses = defaults.object(forKey: "autofillAddresses") as? Bool ?? true
        savePasswords = defaults.object(forKey: "savePasswords") as? Bool ?? true
        alwaysRequestDesktop = defaults.bool(forKey: "alwaysRequestDesktop")
        loading = false
    }

    /// Persist one changed key immediately. Every @Published
    /// property above routes its didSet here, so every mutation
    /// path (SwiftUI bindings, apply(), languageFilters append/
    /// removeAll, programmatic sets) saves synchronously — there is
    /// no debounce to lose on quit. The old save() rewrote all 41
    /// keys on every change (every text-field keystroke), which,
    /// combined with the multi-MB filter text then stored in the
    /// same defaults domain, made writes slow and droppable; the
    /// filter text now lives in a file (see AdBlock.filterFileURL).
    private func store<T>(_ key: String, _ value: T) {
        guard !loading else { return }
        defaults.set(value, forKey: key)
    }

    /// Write every key and force the defaults domain to disk.
    /// Called on scene background / app termination (BrowserStore
    /// lifecycle observers) as a belt-and-braces flush.
    func flush() {
        saveAll()
        defaults.synchronize()
    }

    private func saveAll() {
        guard !loading else { return }
        defaults.set(searchEngine.rawValue, forKey: "searchEngine")
        defaults.set(uaPreset.rawValue, forKey: "uaPreset")
        defaults.set(customUA, forKey: "customUA")
        defaults.set(disableWebRTC, forKey: "disableWebRTC")
        defaults.set(blockAppRedirects, forKey: "blockAppRedirects")
        defaults.set(adBlockEnabled, forKey: "adBlockEnabled")
        defaults.set(cosmeticFilteringEnabled, forKey: "cosmeticFilteringEnabled")
        defaults.set(searchSuggestionsEnabled, forKey: "searchSuggestionsEnabled")
        defaults.set(filterUpdateURL, forKey: "filterUpdateURL")
        defaults.set(aiBaseURL, forKey: "aiBaseURL")
        defaults.set(aiModel, forKey: "aiModel")
        defaults.set(segmentedDownloadsEnabled, forKey: "segmentedDownloadsEnabled")
        defaults.set(downloadConnections, forKey: "downloadConnections")
        defaults.set(privateSearchEngine.rawValue, forKey: "privateSearchEngine")
        defaults.set(privateUsesSameEngine, forKey: "privateUsesSameEngine")
        defaults.set(showRecentSearches, forKey: "showRecentSearches")
        defaults.set(preloadTopResult, forKey: "preloadTopResult")
        defaults.set(quickDialOnStart, forKey: "quickDialOnStart")
        defaults.set(downloadLocation, forKey: "downloadLocation")
        defaults.set(closeTabsAfter, forKey: "closeTabsAfter")
        defaults.set(blockPopups, forKey: "blockPopups")
        defaults.set(blockSearchAds, forKey: "blockSearchAds")
        defaults.set(phishingProtection, forKey: "phishingProtection")
        defaults.set(adCategoryEnabled, forKey: "adCategoryEnabled")
        defaults.set(privacyCategoryEnabled, forKey: "privacyCategoryEnabled")
        defaults.set(securityCategoryEnabled, forKey: "securityCategoryEnabled")
        defaults.set(blockTrackers, forKey: "blockTrackers")
        defaults.set(stripTrackingParams, forKey: "stripTrackingParams")
        defaults.set(blockFingerprinting, forKey: "blockFingerprinting")
        defaults.set(hideSearchQueries, forKey: "hideSearchQueries")
        defaults.set(askNotToTrack, forKey: "askNotToTrack")
        defaults.set(languageFilters, forKey: "languageFilters")
        defaults.set(preventCrossSiteTracking, forKey: "preventCrossSiteTracking")
        defaults.set(faceIDForPrivate, forKey: "faceIDForPrivate")
        defaults.set(secureDNSMode, forKey: "secureDNSMode")
        defaults.set(secureDNSProvider, forKey: "secureDNSProvider")
        defaults.set(doNotTrack, forKey: "doNotTrack")
        defaults.set(autofillCards, forKey: "autofillCards")
        defaults.set(autofillAddresses, forKey: "autofillAddresses")
        defaults.set(savePasswords, forKey: "savePasswords")
        defaults.set(alwaysRequestDesktop, forKey: "alwaysRequestDesktop")
    }

    /// Engine for a tab, honoring the private-browsing choice.
    func engine(isPrivate: Bool) -> SearchEngine {
        (isPrivate && !privateUsesSameEngine) ? privateSearchEngine : searchEngine
    }

    /// Backup snapshot of all settings. The AI API key is deliberately
    /// excluded — it lives in the Keychain and never leaves the device
    /// in an export.
    struct Snapshot: Codable, Equatable {
        var searchEngine: String
        var uaPreset: String
        var customUA: String
        var disableWebRTC: Bool
        var blockAppRedirects: Bool
        var adBlockEnabled: Bool
        var cosmeticFilteringEnabled: Bool
        var searchSuggestionsEnabled: Bool?
        var filterUpdateURL: String
        var aiBaseURL: String
        var aiModel: String
        var segmentedDownloadsEnabled: Bool?
        var downloadConnections: Int?
        var privateSearchEngine: String?
        var privateUsesSameEngine: Bool?
        var showRecentSearches: Bool?
        var preloadTopResult: Bool?
        var quickDialOnStart: Bool?
        var downloadLocation: String?
        var closeTabsAfter: String?
        var blockPopups: Bool?
        var blockSearchAds: Bool?
        var phishingProtection: Bool?
        var adCategoryEnabled: Bool?
        var privacyCategoryEnabled: Bool?
        var securityCategoryEnabled: Bool?
        var blockTrackers: Bool?
        var stripTrackingParams: Bool?
        var blockFingerprinting: Bool?
        var hideSearchQueries: Bool?
        var askNotToTrack: Bool?
        var languageFilters: [String]?
        var preventCrossSiteTracking: Bool?
        var faceIDForPrivate: Bool?
        var secureDNSMode: String?
        var secureDNSProvider: String?
        var doNotTrack: Bool?
        var autofillCards: Bool?
        var autofillAddresses: Bool?
        var savePasswords: Bool?
        var alwaysRequestDesktop: Bool?
    }

    var snapshot: Snapshot {
        Snapshot(searchEngine: searchEngine.rawValue,
                 uaPreset: uaPreset.rawValue,
                 customUA: customUA,
                 disableWebRTC: disableWebRTC,
                 blockAppRedirects: blockAppRedirects,
                 adBlockEnabled: adBlockEnabled,
                 cosmeticFilteringEnabled: cosmeticFilteringEnabled,
                 searchSuggestionsEnabled: searchSuggestionsEnabled,
                 filterUpdateURL: filterUpdateURL,
                 aiBaseURL: aiBaseURL,
                 aiModel: aiModel,
                 segmentedDownloadsEnabled: segmentedDownloadsEnabled,
                 downloadConnections: downloadConnections,
                 privateSearchEngine: privateSearchEngine.rawValue,
                 privateUsesSameEngine: privateUsesSameEngine,
                 showRecentSearches: showRecentSearches,
                 preloadTopResult: preloadTopResult,
                 quickDialOnStart: quickDialOnStart,
                 downloadLocation: downloadLocation,
                 closeTabsAfter: closeTabsAfter,
                 blockPopups: blockPopups,
                 blockSearchAds: blockSearchAds,
                 phishingProtection: phishingProtection,
                 adCategoryEnabled: adCategoryEnabled,
                 privacyCategoryEnabled: privacyCategoryEnabled,
                 securityCategoryEnabled: securityCategoryEnabled,
                 blockTrackers: blockTrackers,
                 stripTrackingParams: stripTrackingParams,
                 blockFingerprinting: blockFingerprinting,
                 hideSearchQueries: hideSearchQueries,
                 askNotToTrack: askNotToTrack,
                 languageFilters: languageFilters,
                 preventCrossSiteTracking: preventCrossSiteTracking,
                 faceIDForPrivate: faceIDForPrivate,
                 secureDNSMode: secureDNSMode,
                 secureDNSProvider: secureDNSProvider,
                 doNotTrack: doNotTrack,
                 autofillCards: autofillCards,
                 autofillAddresses: autofillAddresses,
                 savePasswords: savePasswords,
                 alwaysRequestDesktop: alwaysRequestDesktop)
    }

    func apply(_ snapshot: Snapshot) {
        // Batch: suppress per-key stores during the bulk assignment,
        // then write everything once (flush also synchronizes).
        loading = true
        defer {
            loading = false
            flush()
        }
        if let engine = SearchEngine(rawValue: snapshot.searchEngine) { searchEngine = engine }
        if let preset = UAPreset(rawValue: snapshot.uaPreset) { uaPreset = preset }
        customUA = snapshot.customUA
        disableWebRTC = snapshot.disableWebRTC
        blockAppRedirects = snapshot.blockAppRedirects
        adBlockEnabled = snapshot.adBlockEnabled
        cosmeticFilteringEnabled = snapshot.cosmeticFilteringEnabled
        if let value = snapshot.searchSuggestionsEnabled { searchSuggestionsEnabled = value }
        filterUpdateURL = snapshot.filterUpdateURL
        aiBaseURL = snapshot.aiBaseURL
        aiModel = snapshot.aiModel
        if let value = snapshot.segmentedDownloadsEnabled { segmentedDownloadsEnabled = value }
        if let value = snapshot.downloadConnections {
            downloadConnections = min(16, max(1, value))
        }
        if let value = snapshot.privateSearchEngine,
           let engine = SearchEngine(rawValue: value) { privateSearchEngine = engine }
        if let v = snapshot.privateUsesSameEngine { privateUsesSameEngine = v }
        if let v = snapshot.showRecentSearches { showRecentSearches = v }
        if let v = snapshot.preloadTopResult { preloadTopResult = v }
        if let v = snapshot.quickDialOnStart { quickDialOnStart = v }
        if let v = snapshot.downloadLocation { downloadLocation = v }
        if let v = snapshot.closeTabsAfter { closeTabsAfter = v }
        if let v = snapshot.blockPopups { blockPopups = v }
        if let v = snapshot.blockSearchAds { blockSearchAds = v }
        if let v = snapshot.phishingProtection { phishingProtection = v }
        if let v = snapshot.adCategoryEnabled { adCategoryEnabled = v }
        if let v = snapshot.privacyCategoryEnabled { privacyCategoryEnabled = v }
        if let v = snapshot.securityCategoryEnabled { securityCategoryEnabled = v }
        if let v = snapshot.blockTrackers { blockTrackers = v }
        if let v = snapshot.stripTrackingParams { stripTrackingParams = v }
        if let v = snapshot.blockFingerprinting { blockFingerprinting = v }
        if let v = snapshot.hideSearchQueries { hideSearchQueries = v }
        if let v = snapshot.askNotToTrack { askNotToTrack = v }
        if let v = snapshot.languageFilters { languageFilters = v }
        if let v = snapshot.preventCrossSiteTracking { preventCrossSiteTracking = v }
        if let v = snapshot.faceIDForPrivate { faceIDForPrivate = v }
        if let v = snapshot.secureDNSMode { secureDNSMode = v }
        if let v = snapshot.secureDNSProvider { secureDNSProvider = v }
        if let v = snapshot.doNotTrack { doNotTrack = v }
        if let v = snapshot.autofillCards { autofillCards = v }
        if let v = snapshot.autofillAddresses { autofillAddresses = v }
        if let v = snapshot.savePasswords { savePasswords = v }
        if let v = snapshot.alwaysRequestDesktop { alwaysRequestDesktop = v }
    }

    var effectiveUserAgent: String? {
        if uaPreset == .custom {
            let trimmed = customUA.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return uaPreset.userAgent
    }
}

enum Keychain {
    static let service = "com.nova-studio172.skylark"

    static func set(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else { return "" }
        return string
    }
}

extension Keychain {
    static func setData(_ data: Data, for key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !data.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func getData(_ key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
        else { return nil }
        return item as? Data
    }
}
