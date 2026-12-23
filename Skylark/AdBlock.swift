import Foundation
import WebKit

/// Converts AdGuard/EasyList-style rules into a WKContentRuleList:
/// whole-domain blocks (batched `if-domain`), URL-pattern blocks for
/// path/keyword rules that a domain block cannot express, and an
/// optional third-party block-cookies rule. Cosmetic (`##selector`)
/// and scriptlet (`#%#//scriptlet(...)`, `##+js(...)`) rules are handled
/// separately by AdScripts, since WKContentRuleList cannot express them.
enum AdBlock {
    static let maxRules = 50_000
    static let maxURLPatternRules = 5_000
    /// The default subscription. Updating from this URL fetches the
    /// category lists selected in Settings; a custom URL is fetched as-is.
    static let defaultFilterURL =
        "https://filters.adtidy.org/extension/chromium/filters/2.txt"
    private static func adGuardFilter(_ id: Int) -> String {
        "https://filters.adtidy.org/extension/chromium/filters/\(id).txt"
    }
    private static let updatedAtKey = "cachedFilterUpdatedAt"
    private static let selectionKey = "cachedFilterSelection"
    private static var cachedList: WKContentRuleList?
    private static var cachedSignature: String?
    private static var compileTask: Task<WKContentRuleList?, Never>?
    private static var compileSignature: String?
    private static var cachedRules: ParsedRules?
    private static var cachedRulesSignature: String?
    /// In-memory copy of the effective filter text + its signature,
    /// computed once per version. Guarded by `cacheLock` because
    /// parsing now runs on background queues.
    private static var cachedText: String?
    private static var cachedTextSignature: String?
    private static let cacheLock = NSLock()

    static func bundledFilterText() -> String {
        guard let url = Bundle.main.url(forResource: "filters", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }

    /// Downloaded filter text lives in a file, NOT UserDefaults.
    /// The merged lists are several MB; storing them in defaults put
    /// a multi-MB value in the preferences plist (past CFPreferences'
    /// 4 MB-per-value validity limit), which made every unrelated
    /// defaults write — i.e. every Settings change — rewrite/struggle
    /// through that plist and risk being dropped when the app was
    /// quit before cfprefsd flushed it. That was the root cause of
    /// both "settings don't persist" and much of the settings lag.
    private static var filterFileURL: URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return support.appendingPathComponent("Skylark/filters.txt")
    }

    /// Load effective text (file, else legacy defaults value migrated
    /// to the file, else bundled) into memory. Caller holds cacheLock.
    private static func ensureTextLoadedLocked() {
        guard cachedText == nil else { return }
        var text: String?
        if let url = filterFileURL,
           let stored = try? String(contentsOf: url, encoding: .utf8),
           !stored.isEmpty {
            text = stored
        }
        let defaults = UserDefaults.standard
        if let legacy = defaults.string(forKey: "cachedFilterText") {
            if text == nil, !legacy.isEmpty {
                text = legacy
                writeFilterFile(legacy)
            }
            // Always evict the oversized value from defaults, even
            // when the file copy already exists.
            defaults.removeObject(forKey: "cachedFilterText")
            defaults.synchronize()
        }
        let effective = text ?? bundledFilterText()
        cachedText = effective
        cachedTextSignature = signature(for: effective)
    }

    private static func writeFilterFile(_ text: String) {
        guard let url = filterFileURL else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    private static func setCachedText(_ text: String) {
        cacheLock.lock()
        cachedText = text
        cachedTextSignature = signature(for: text)
        cacheLock.unlock()
    }

    private static func currentTextSignatureLocked() -> String {
        ensureTextLoadedLocked()
        return cachedTextSignature ?? ""
    }

    /// Migrate any legacy defaults-stored filter text to the file and
    /// evict it from defaults. Called at launch (BrowserStore init);
    /// also happens lazily on first `currentFilterText()`.
    static func migrateLegacyFilterCache() {
        cacheLock.lock()
        ensureTextLoadedLocked()
        cacheLock.unlock()
    }

    /// Filter text currently in effect (updated list or bundled subset).
    static func currentFilterText() -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        ensureTextLoadedLocked()
        return cachedText ?? ""
    }

    /// Signature of the current filter text, computed once per version
    /// instead of re-hashing megabytes on every call.
    static func currentTextSignature() -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        ensureTextLoadedLocked()
        return cachedTextSignature ?? ""
    }

    /// Stable (non-randomized) signature so the compiled-list identifier is
    /// the same across launches for the same rules. `String.hashValue` is
    /// seeded per process and must not be used for this.
    static func signature(for text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return "\(text.count)-\(String(hash, radix: 16))"
    }

    /// Cross-site tracking toggle, read from defaults so the compiled
    /// list can be built without a Settings instance at hand. Settings
    /// persists every change there; absent means the default (on).
    static var preventCrossSiteTracking: Bool {
        UserDefaults.standard.object(forKey: "preventCrossSiteTracking") as? Bool ?? true
    }

    /// Per-site cross-site-cookie decisions from Website Settings,
    /// read from defaults like preventCrossSiteTracking. "allow"
    /// hosts are exempt from the third-party block-cookies rule;
    /// "deny" hosts get it even when the global toggle is off.
    /// Global default allow/deny applies to every other site;
    /// "ask" falls back to the preventCrossSiteTracking toggle.
    static var crossSiteCookiePolicy: (blockAll: Bool, exemptHosts: [String],
                                       blockedHosts: [String]) {
        let defaults = UserDefaults.standard
        var exempt: [String] = []
        var blocked: [String] = []
        if let data = defaults.data(forKey: "sitePermissions"),
           let value = try? JSONDecoder().decode(
               [String: [String: String]].self, from: data) {
            for (host, kinds) in value {
                switch kinds["crossSiteCookies"] {
                case "allow": exempt.append(host)
                case "deny": blocked.append(host)
                default: break
                }
            }
        }
        var globalDefault = "ask"
        if let data = defaults.data(forKey: "sitePermissionDefaults"),
           let value = try? JSONDecoder().decode(
               [String: String].self, from: data),
           let stored = value["crossSiteCookies"] {
            globalDefault = stored
        }
        let blockAll: Bool
        switch globalDefault {
        case "allow": blockAll = false
        case "deny": blockAll = true
        default: blockAll = preventCrossSiteTracking
        }
        return (blockAll, exempt.sorted(), blocked.sorted())
    }

    private static func currentSignature(blocking: Bool = true) -> String {
        let policy = crossSiteCookiePolicy
        return currentTextSignature()
            + (policy.blockAll ? "-xsite" : "")
            + (policy.exemptHosts.isEmpty
               ? "" : "-exempt" + policy.exemptHosts.joined(separator: ","))
            + (policy.blockedHosts.isEmpty
               ? "" : "-blocked" + policy.blockedHosts.joined(separator: ","))
            + (blocking ? "" : "-cookiesonly")
    }

    /// url-filter regex matching pages on a host (for top-url rules).
    private static func topURLPattern(host: String) -> String {
        "^https?://([^/]*\\.)?" + regexFragment(host) + "([/:?#]|$)"
    }

    // MARK: - Rule parsing

    struct ParsedRules {
        var domains: [String] = []
        /// WKContentRuleList url-filter regexes from path/keyword rules.
        var urlPatterns: [String] = []
    }

    /// Path fragments that mark a path rule as ad/tracking related.
    /// Path rules without one are skipped rather than guessed at, so
    /// e.g. `||example.com/api` never becomes a block.
    private static let adPathKeywords = [
        "/ad", "ad/", "ads", "advert", "banner", "sponsor", "promo",
        "tracking", "analytics", "beacon", "pixel", "popunder", "popup",
        "pagead", "doubleclick", "prebid", "outbrain", "taboola",
        "adserver", "adservice", "adclick", "adsystem", "smartad",
    ]

    private static func hasAdKeyword(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return adPathKeywords.contains { lowered.contains($0) }
    }

    private static func isValidDomain(_ domain: String) -> Bool {
        domain.contains(".") && !domain.contains(" ")
            && domain.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
            && !domain.hasPrefix(".") && !domain.hasSuffix(".")
            && !domain.hasPrefix("-")
    }

    /// Escape a literal fragment for a WKContentRuleList url-filter
    /// regex, translating filter wildcards: `*` -> `.*`, `^` ->
    /// separator. Other regex metacharacters are escaped.
    private static func regexFragment(_ literal: String) -> String {
        var out = ""
        for ch in literal {
            switch ch {
            case "*": out += ".*"
            case "^": out += "([^a-zA-Z0-9_.%-]|$)"
            case ".", "+", "?", "(", ")", "[", "]", "{", "}", "|", "\\", "$":
                out += "\\" + String(ch)
            default: out.append(ch)
            }
        }
        return out
    }

    /// `||domain/path*` -> anchored url-filter regex for that host+path.
    private static func hostPathPattern(domain: String, rest: String) -> String {
        "^https?://([^/]*\\.)?" + regexFragment(domain) + regexFragment(rest)
    }

    /// Parse network rules into domain blocks + URL-pattern blocks.
    ///
    /// Semantics kept from filter syntax:
    /// - `@@` exceptions remove matching blocks, unless the block is
    ///   `$important`; an `$important` exception wins over everything.
    /// - `$third-party` rules are kept as domain blocks (the restriction
    ///   cannot be expressed per-domain; the domain is ad/tracking
    ///   infrastructure either way). `$first-party`/`~third-party`,
    ///   `$domain=`, `$removeparam`, `$redirect`, `$csp` and similar
    ///   scope-changing options are skipped rather than over-blocking.
    /// - `||domain/path` and `*keyword*` rules become url-filter regex
    ///   rules when the path/pattern carries an ad keyword.
    static func parseRules(_ text: String) -> ParsedRules {
        var domains: [String] = []
        var seenDomains = Set<String>()
        var importantDomains = Set<String>()
        var exceptions = Set<String>()
        var importantExceptions = Set<String>()
        var patterns: [(regex: String, domain: String?)] = []
        var seenPatterns = Set<String>()
        var exceptionPatterns = Set<String>()

        func addPattern(_ regex: String, domain: String?, exception: Bool) {
            if exception {
                exceptionPatterns.insert(regex)
                return
            }
            guard patterns.count < maxURLPatternRules,
                  !seenPatterns.contains(regex) else { return }
            seenPatterns.insert(regex)
            patterns.append((regex, domain))
        }
        func addDomain(_ domain: String, exception: Bool, important: Bool) {
            if exception {
                if important { importantExceptions.insert(domain) }
                else { exceptions.insert(domain) }
                return
            }
            if important { importantDomains.insert(domain) }
            guard !seenDomains.contains(domain) else { return }
            seenDomains.insert(domain)
            domains.append(domain)
        }

        for rawLine in text.split(separator: "\n") {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
            if line.contains("##") || line.contains("#@#") || line.contains("#%#")
                || line.contains("#$#") { continue }
            var isException = false
            if line.hasPrefix("@@") {
                isException = true
                line = String(line.dropFirst(2))
            }
            // Split off $options.
            var important = false
            if let dollar = line.firstIndex(of: "$") {
                let options = String(line[line.index(after: dollar)...]).lowercased()
                line = String(line[..<dollar])
                let optionList = options.split(separator: ",").map(String.init)
                important = optionList.contains("important")
                let skipPrefixes = ["domain=", "removeparam", "redirect", "csp",
                                    "replace", "cookie", "header", "urltransform",
                                    "denyallow", "permissions", "jsonprune"]
                if optionList.contains(where: { opt in
                    opt == "~third-party" || opt == "first-party"
                        || opt == "badfilter" || opt == "document"
                        || opt == "elemhide" || opt == "generichide"
                        || opt == "genericblock" || opt == "specifichide"
                        || skipPrefixes.contains { opt.hasPrefix($0) }
                }) { continue }
            }
            if line.isEmpty { continue }

            // Hosts-file style: "0.0.0.0 ads.example.com"
            let fields = line.split(separator: " ")
            if fields.count == 2, fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1" {
                let domain = String(fields[1]).lowercased()
                if isValidDomain(domain) {
                    addDomain(domain, exception: isException, important: important)
                }
                continue
            }

            if line.hasPrefix("||") || line.hasPrefix("|http") {
                var rest = line.hasPrefix("||")
                    ? String(line.dropFirst(2))
                    : String(line.dropFirst(1))
                if rest.hasPrefix("http://") { rest = String(rest.dropFirst(7)) }
                else if rest.hasPrefix("https://") { rest = String(rest.dropFirst(8)) }
                if rest.hasPrefix("*.") { rest = String(rest.dropFirst(2)) }
                // Host is up to the first path/separator/wildcard/port.
                let hostEnd = rest.firstIndex { "/^*|:".contains($0) } ?? rest.endIndex
                let domain = String(rest[..<hostEnd]).lowercased()
                guard isValidDomain(domain) else { continue }
                var tail = String(rest[hostEnd...])
                if tail.hasPrefix(":") {
                    // Strip :port, keep any path after it.
                    if let slash = tail.firstIndex(of: "/") {
                        tail = String(tail[slash...])
                    } else {
                        tail = ""
                    }
                }
                if tail.isEmpty || tail == "^" || tail == "/" || tail == "^|" {
                    addDomain(domain, exception: isException, important: important)
                } else if hasAdKeyword(tail) || hasAdKeyword(domain) {
                    addPattern(hostPathPattern(domain: domain, rest: tail),
                               domain: domain, exception: isException)
                }
                // Path rules without an ad keyword are skipped.
                continue
            }

            if line.hasPrefix("/") { continue } // /regex/ rules: dialect risk

            if line.contains("*") {
                // Bare pattern like *ads.example.com/banner* — only when
                // it carries an ad keyword and is specific enough that
                // it cannot match half the web.
                let core = line.replacingOccurrences(of: "*", with: "")
                guard core.count >= 6, hasAdKeyword(line) else { continue }
                addPattern(regexFragment(line), domain: nil, exception: isException)
                continue
            }

            // Bare domain line.
            var domain = line.lowercased()
            if let cut = domain.firstIndex(where: { "^/|".contains($0) }) {
                domain = String(domain[..<cut])
            }
            if isValidDomain(domain) {
                addDomain(domain, exception: isException, important: important)
            }
        }

        func matches(_ set: Set<String>, _ domain: String) -> Bool {
            if set.contains(domain) { return true }
            var candidate = domain
            while let dot = candidate.firstIndex(of: ".") {
                candidate = String(candidate[candidate.index(after: dot)...])
                if set.contains(candidate) { return true }
                if !candidate.contains(".") { break }
            }
            return false
        }
        if !exceptions.isEmpty || !importantExceptions.isEmpty {
            domains.removeAll { domain in
                if matches(importantExceptions, domain) { return true }
                return matches(exceptions, domain)
                    && !matches(importantDomains, domain)
            }
        }
        var result = ParsedRules()
        result.domains = domains.count > maxRules
            ? Array(domains.prefix(maxRules)) : domains
        result.urlPatterns = patterns.compactMap { entry in
            if exceptionPatterns.contains(entry.regex) { return nil }
            if let domain = entry.domain,
               matches(importantExceptions, domain)
                || (matches(exceptions, domain)
                    && !matches(importantDomains, domain)) {
                return nil
            }
            return entry.regex
        }
        return result
    }

    /// Domain blocks only (kept for existing callers/diagnostics).
    static func parseDomains(_ text: String) -> [String] {
        parseRules(text).domains
    }

    /// Parsed rules for the current filter text, cached by signature.
    /// Safe to call off the main thread (and callers should: parsing
    /// ~150k lines must not block UI).
    static func currentRules() -> ParsedRules {
        let sig = currentTextSignature()
        cacheLock.lock()
        if let cachedRules, cachedRulesSignature == sig {
            cacheLock.unlock()
            return cachedRules
        }
        cacheLock.unlock()
        let rules = parseRules(currentFilterText())
        cacheLock.lock()
        cachedRules = rules
        cachedRulesSignature = sig
        cacheLock.unlock()
        recordDiagnostics(domainRules: rules.domains.count)
        return rules
    }

    /// Persist last-known rule counts (small ints) so the settings
    /// diagnostics row can render instantly without forcing a parse.
    static func recordDiagnostics(domainRules: Int? = nil,
                                  cosmetic: Int? = nil,
                                  scriptlet: Int? = nil) {
        let defaults = UserDefaults.standard
        if let domainRules { defaults.set(domainRules, forKey: "diagDomainRules") }
        if let cosmetic { defaults.set(cosmetic, forKey: "diagCosmeticRules") }
        if let scriptlet { defaults.set(scriptlet, forKey: "diagScriptletRules") }
    }

    static func ruleListJSON(domains: [String],
                             urlPatterns: [String] = [],
                             preventCrossSiteTracking: Bool = false) -> String {
        var rules: [[String: Any]] = []
        let policy = crossSiteCookiePolicy
        if policy.blockAll {
            // Block cookies on every third-party load (Safari-style
            // cross-site tracking prevention at the rule-list level),
            // exempting sites the user allowed in Website Settings.
            var trigger: [String: Any] = [
                "url-filter": ".*",
                "load-type": ["third-party"],
            ]
            if !policy.exemptHosts.isEmpty {
                trigger["unless-top-url"] =
                    policy.exemptHosts.map { topURLPattern(host: $0) }
            }
            rules.append([
                "trigger": trigger,
                "action": ["type": "block-cookies"],
            ])
        } else if !policy.blockedHosts.isEmpty {
            // Global allow/ask with tracking prevention off: block
            // third-party cookies only on sites set to deny.
            rules.append([
                "trigger": [
                    "url-filter": ".*",
                    "load-type": ["third-party"],
                    "if-top-url": policy.blockedHosts.map {
                        topURLPattern(host: $0)
                    },
                ],
                "action": ["type": "block-cookies"],
            ])
        }
        // Batch domains into shared rules: 50k single-domain rules compile
        // slowly and can fail; if-domain is an OR list, so batches of 250
        // keep the same semantics in ~200 rules.
        let batchSize = 250
        var index = 0
        while index < domains.count {
            let batch = Array(domains[index..<min(index + batchSize, domains.count)])
            rules.append([
                "trigger": [
                    "url-filter": ".*",
                    "if-domain": batch.map { "*\($0)" },
                ],
                "action": ["type": "block"],
            ])
            index += batchSize
        }
        for pattern in urlPatterns.prefix(maxURLPatternRules) {
            rules.append([
                "trigger": [
                    "url-filter": pattern,
                    "url-filter-is-case-sensitive": false,
                ],
                "action": ["type": "block"],
            ])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    /// The already-compiled list for the current rules, if available.
    /// Lets web views attach rules synchronously before first navigation.
    @MainActor
    static func readyRuleList(blocking: Bool = true) -> WKContentRuleList? {
        cachedSignature == currentSignature(blocking: blocking) ? cachedList : nil
    }

    /// Compiled rule list for the current filter text. Concurrent callers
    /// share one compile; failures are logged and not cached, so a later
    /// call retries instead of serving nil forever.
    /// - Parameter blocking: false builds a cookies-only list (just the
    ///   cross-site block-cookies rule) for when content blocking is off
    ///   but preventCrossSiteTracking is on.
    @MainActor
    static func compiledRuleList(blocking: Bool = true) async -> WKContentRuleList? {
        let sig = currentSignature(blocking: blocking)
        if let cachedList, cachedSignature == sig { return cachedList }
        if let compileTask, compileSignature == sig { return await compileTask.value }
        let policy = crossSiteCookiePolicy
        let crossSite = policy.blockAll || !policy.blockedHosts.isEmpty
        let task = Task { @MainActor () -> WKContentRuleList? in
            // Versioned identifier: recompiling under one fixed identifier
            // can hand back the previous rules; a signature-scoped name
            // always matches the current text.
            let identifier = "skylark-adblock-\(sig)"
            // WKContentRuleListStore persists compiled lists on disk;
            // look up before compiling so relaunches with unchanged
            // rules skip the (expensive) compile entirely.
            let existing: WKContentRuleList? =
                await withCheckedContinuation { continuation in
                    WKContentRuleListStore.default().lookUpContentRuleList(
                        forIdentifier: identifier) { list, _ in
                        continuation.resume(returning: list)
                    }
                }
            if let existing {
                cachedList = existing
                cachedSignature = sig
                if blocking {
                    UserDefaults.standard.set(
                        identifier, forKey: "compiledRuleListIdentifier")
                }
                return existing
            }
            // Parsing ~150k lines and JSON-serializing 50k domains ran
            // on the main actor here, freezing browsing/settings on
            // first load and after every filter/settings change.
            let built: (json: String, domains: Int, patterns: Int)? =
                await Task.detached(priority: .utility) {
                    let parsed = blocking ? currentRules() : ParsedRules()
                    guard !parsed.domains.isEmpty
                            || !parsed.urlPatterns.isEmpty
                            || crossSite else { return nil }
                    return (ruleListJSON(domains: parsed.domains,
                                         urlPatterns: parsed.urlPatterns,
                                         preventCrossSiteTracking: crossSite),
                            parsed.domains.count, parsed.urlPatterns.count)
                }.value
            guard let built else { return nil }
            let (list, error): (WKContentRuleList?, Error?) =
                await withCheckedContinuation { continuation in
                    WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: identifier,
                        encodedContentRuleList: built.json
                    ) { list, error in
                        continuation.resume(returning: (list, error))
                    }
                }
            if let list {
                NSLog("[Skylark] Content rule list compiled: %d domain rules, %d URL patterns",
                      built.domains, built.patterns)
                cachedList = list
                cachedSignature = sig
                // Drop the previous version's persisted compiled list
                // so the store does not accumulate one per update.
                let defaults = UserDefaults.standard
                if blocking, let previous = defaults.string(
                    forKey: "compiledRuleListIdentifier"),
                   previous != identifier {
                    WKContentRuleListStore.default()
                        .removeContentRuleList(forIdentifier: previous) { _ in }
                }
                if blocking {
                    defaults.set(identifier,
                                 forKey: "compiledRuleListIdentifier")
                }
            } else {
                NSLog("[Skylark] Content rule list compile failed (%d domains, %d patterns): %@",
                      built.domains, built.patterns,
                      String(describing: error))
            }
            return list
        }
        compileTask = task
        compileSignature = sig
        let result = await task.value
        if compileSignature == sig {
            compileTask = nil
            compileSignature = nil
        }
        return result
    }

    /// Warm the compiled list at launch so the first page is covered,
    /// and parse network+cosmetic rules off the main thread.
    @MainActor
    static func prewarm() {
        Task.detached(priority: .utility) { _ = currentRules() }
        AdScripts.prewarm()
        Task { @MainActor in _ = await compiledRuleList() }
    }

    // MARK: - Filter subscriptions

    /// Subscription URLs for the current Settings toggles, in merge
    /// (priority) order: mobile/base first so their rules win the caps,
    /// EasyList last so it only fills what is left.
    @MainActor
    static func filterURLs(settings: Settings) -> [String] {
        var urls: [String] = []
        if settings.adCategoryEnabled {
            urls.append(adGuardFilter(11)) // mobile ads
            urls.append(adGuardFilter(2))  // base
        }
        if settings.privacyCategoryEnabled {
            urls.append(adGuardFilter(3))  // tracking protection
            urls.append(adGuardFilter(17)) // URL tracking parameters
        }
        if settings.blockSearchAds {
            urls.append(adGuardFilter(14)) // annoyances / search ads
        }
        if settings.securityCategoryEnabled && settings.phishingProtection {
            urls.append("https://malware-filter.gitlab.io/malware-filter/urlhaus-filter-online.txt")
        }
        let languageLists: [String: [String]] = [
            "zh": [adGuardFilter(224),
                   "https://easylist-downloads.adblockplus.org/easylistchina.txt"],
            "ja": [adGuardFilter(7)],
            "de": [adGuardFilter(6)],
            "fr": [adGuardFilter(16)],
            "es": [adGuardFilter(9)],
            "ru": [adGuardFilter(1)],
            "ko": [adGuardFilter(203)],
        ]
        for code in settings.languageFilters {
            let normalized = code.lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .first.map(String.init) ?? code.lowercased()
            urls.append(contentsOf: languageLists[normalized] ?? [])
        }
        let custom = settings.filterUpdateURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty, custom != defaultFilterURL {
            urls.append(custom)
        }
        if settings.adCategoryEnabled {
            urls.append("https://easylist.to/easylist/easylist.txt")
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0).inserted }
    }

    private static func fetchText(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Skylark", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Invalid filter URL")])
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "Skylark", code: 4,
                          userInfo: [NSLocalizedDescriptionKey:
                                        String(localized: "Filter update failed") + " (HTTP \(http.statusCode))"])
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "Skylark", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Filter list is not valid text")])
        }
        return text
    }

    /// Fetch the given lists in parallel (merge order preserved), cache
    /// merged with the bundled subset so curated rules survive, and
    /// return the domain-rule count. A list that fails to download is
    /// logged and skipped; the update only fails when every list fails.
    @MainActor
    private static func install(urls: [String], selection: String) async throws -> Int {
        var texts: [String] = []
        if !urls.isEmpty {
            let fetched: [(Int, Result<String, Error>)] =
                await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                    for (index, candidate) in urls.enumerated() {
                        group.addTask {
                            do { return (index, .success(try await fetchText(candidate))) }
                            catch { return (index, .failure(error)) }
                        }
                    }
                    var collected: [(Int, Result<String, Error>)] = []
                    for await result in group { collected.append(result) }
                    return collected.sorted { $0.0 < $1.0 }
                }
            var firstError: Error?
            for (index, result) in fetched {
                switch result {
                case .success(let text): texts.append(text)
                case .failure(let error):
                    if firstError == nil { firstError = error }
                    NSLog("[Skylark] Filter list failed, skipped: %@ (%@)",
                          urls[index], String(describing: error))
                }
            }
            if texts.isEmpty, let firstError { throw firstError }
        }
        let merged = ([bundledFilterText()] + texts).joined(separator: "\n")
        // Validate off the main actor; install() is @MainActor and
        // parsing the merged lists froze the UI during updates.
        let parsed = await Task.detached(priority: .utility) {
            parseRules(merged)
        }.value
        guard !parsed.domains.isEmpty || !parsed.urlPatterns.isEmpty else {
            throw NSError(domain: "Skylark", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "No usable rules in filter list")])
        }
        // File storage, never UserDefaults (see filterFileURL).
        writeFilterFile(merged)
        setCachedText(merged)
        UserDefaults.standard.removeObject(forKey: "cachedFilterText")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: updatedAtKey)
        UserDefaults.standard.set(selection, forKey: selectionKey)
        cachedList = nil
        cachedSignature = nil
        cacheLock.lock()
        cachedRules = parsed
        cachedRulesSignature = currentTextSignatureLocked()
        cacheLock.unlock()
        recordDiagnostics(domainRules: parsed.domains.count)
        AdScripts.invalidateCache()
        AdScripts.prewarm()
        _ = await compiledRuleList()
        return parsed.domains.count
    }

    /// Fetch every category list enabled in Settings and install the
    /// merged result. Returns the domain-rule count.
    @MainActor
    static func updateFilters(settings: Settings) async throws -> Int {
        let urls = filterURLs(settings: settings)
        return try await install(urls: urls, selection: urls.joined(separator: "\n"))
    }

    /// Legacy entry point: the default URL delegates to the Settings
    /// category selection; a custom URL is fetched alone.
    @MainActor
    static func updateFilters(from urlString: String) async throws -> Int {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == defaultFilterURL {
            return try await updateFilters(settings: Settings())
        }
        return try await install(urls: [trimmed], selection: "custom:" + trimmed)
    }

    /// Auto-update on launch when rules were never updated, are stale
    /// (> 3 days), or the Settings category selection changed since the
    /// last fetch. Returns true when new rules were installed.
    @MainActor
    static func updateIfStale(settings: Settings) async -> Bool {
        let last = UserDefaults.standard.double(forKey: updatedAtKey)
        let age = Date().timeIntervalSince1970 - last
        let selection = filterURLs(settings: settings).joined(separator: "\n")
        let storedSelection = UserDefaults.standard.string(forKey: selectionKey)
        guard last == 0 || age > 3 * 24 * 60 * 60
                || storedSelection != selection else { return false }
        do {
            _ = try await install(urls: filterURLs(settings: settings),
                                  selection: selection)
            return true
        } catch {
            NSLog("[Skylark] Filter auto-update failed: %@", String(describing: error))
            return false
        }
    }

    @MainActor
    static func updateIfStale(from urlString: String) async -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == defaultFilterURL {
            return await updateIfStale(settings: Settings())
        }
        let last = UserDefaults.standard.double(forKey: updatedAtKey)
        let age = Date().timeIntervalSince1970 - last
        guard last == 0 || age > 3 * 24 * 60 * 60 else { return false }
        do {
            _ = try await updateFilters(from: trimmed)
            return true
        } catch {
            NSLog("[Skylark] Filter auto-update failed: %@", String(describing: error))
            return false
        }
    }

    /// Rule counts + last update time for the settings diagnostics UI.
    static func diagnostics() -> (domainRules: Int, cosmeticRules: Int,
                                   scriptletRules: Int, updatedAt: Date?) {
        // Never parse synchronously here: this is called from
        // Settings onAppear, and a cold parse of the merged lists
        // froze the settings UI. Warm caches win; otherwise return
        // last-known counts and kick off a background parse (prewarm
        // at launch normally makes this moot).
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: updatedAtKey)
        let updatedAt = last > 0 ? Date(timeIntervalSince1970: last) : nil
        cacheLock.lock()
        let warmDomains = (cachedRulesSignature == currentTextSignatureLocked())
            ? cachedRules?.domains.count : nil
        cacheLock.unlock()
        if let warmDomains, let counts = AdScripts.cachedCounts() {
            return (warmDomains, counts.cosmetic, counts.scriptlet, updatedAt)
        }
        Task.detached(priority: .utility) {
            _ = currentRules()
            _ = AdScripts.parsed()
        }
        return (defaults.integer(forKey: "diagDomainRules"),
                defaults.integer(forKey: "diagCosmeticRules"),
                defaults.integer(forKey: "diagScriptletRules"),
                updatedAt)
    }

    static func resetToBundled() {
        UserDefaults.standard.removeObject(forKey: "cachedFilterText")
        UserDefaults.standard.removeObject(forKey: updatedAtKey)
        UserDefaults.standard.removeObject(forKey: selectionKey)
        if let url = filterFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        setCachedText(bundledFilterText())
        cachedList = nil
        cachedSignature = nil
        cacheLock.lock()
        cachedRules = nil
        cachedRulesSignature = nil
        cacheLock.unlock()
        AdScripts.invalidateCache()
    }
}
