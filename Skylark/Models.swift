import Foundation
import Security

struct BrowserTab: Identifiable, Equatable {
    let id = UUID()
    var urlString: String = ""
    var title: String = ""
    var isPrivate: Bool = false
    var desktopMode: Bool = false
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
    @Published var searchEngine: SearchEngine { didSet { save() } }
    @Published var uaPreset: UAPreset { didSet { save() } }
    @Published var customUA: String { didSet { save() } }
    @Published var disableWebRTC: Bool { didSet { save() } }
    @Published var blockAppRedirects: Bool { didSet { save() } }
    @Published var adBlockEnabled: Bool { didSet { save() } }
    @Published var cosmeticFilteringEnabled: Bool { didSet { save() } }
    @Published var searchSuggestionsEnabled: Bool { didSet { save() } }
    @Published var filterUpdateURL: String { didSet { save() } }
    @Published var aiBaseURL: String { didSet { save() } }
    @Published var aiModel: String { didSet { save() } }
    @Published var segmentedDownloadsEnabled: Bool { didSet { save() } }
    @Published var downloadConnections: Int { didSet { save() } }
    @Published var privateSearchEngine: SearchEngine { didSet { save() } }
    @Published var privateUsesSameEngine: Bool { didSet { save() } }
    @Published var showRecentSearches: Bool { didSet { save() } }
    @Published var preloadTopResult: Bool { didSet { save() } }
    @Published var quickDialOnStart: Bool { didSet { save() } }
    @Published var downloadLocation: String { didSet { save() } }
    @Published var closeTabsAfter: String { didSet { save() } }
    @Published var blockPopups: Bool { didSet { save() } }
    @Published var blockSearchAds: Bool { didSet { save() } }
    @Published var phishingProtection: Bool { didSet { save() } }
    @Published var adCategoryEnabled: Bool { didSet { save() } }
    @Published var privacyCategoryEnabled: Bool { didSet { save() } }
    @Published var securityCategoryEnabled: Bool { didSet { save() } }
    @Published var blockTrackers: Bool { didSet { save() } }
    @Published var stripTrackingParams: Bool { didSet { save() } }
    @Published var blockFingerprinting: Bool { didSet { save() } }
    @Published var hideSearchQueries: Bool { didSet { save() } }
    @Published var askNotToTrack: Bool { didSet { save() } }
    @Published var languageFilters: [String] { didSet { save() } }
    @Published var preventCrossSiteTracking: Bool { didSet { save() } }
    @Published var faceIDForPrivate: Bool { didSet { save() } }
    @Published var secureDNSMode: String { didSet { save() } }
    @Published var secureDNSProvider: String { didSet { save() } }
    @Published var doNotTrack: Bool { didSet { save() } }
    @Published var autofillCards: Bool { didSet { save() } }
    @Published var autofillAddresses: Bool { didSet { save() } }
    @Published var savePasswords: Bool { didSet { save() } }
    @Published var alwaysRequestDesktop: Bool { didSet { save() } }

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

    private func save() {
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
