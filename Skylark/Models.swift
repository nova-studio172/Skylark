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
}

struct Bookmark: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    /// Folder path such as "Reading/Tech"; nil = root. Optional so
    /// bookmarks persisted before folders existed still decode.
    var folder: String? = nil
    var dateAdded: Date? = nil
}

struct HistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    var date: Date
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
                 downloadConnections: downloadConnections)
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
    private static let service = "com.nova-studio172.skylark"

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
